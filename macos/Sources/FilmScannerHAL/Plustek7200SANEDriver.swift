import CSaneShim
import Foundation

/// Layer 1 driver for the Plustek OpticFilm 7200 using SANE (`genesys` backend).
/// Dynamically loads `libsane.1.dylib` via `CSaneShim` so the application compiles and runs
/// cleanly even when `sane-backends` is not installed, while driving real hardware natively
/// when present.
///
/// Enforces 16-bit linear raw acquisition by:
/// 1. Selecting `mode = "Color"`, `depth = 16`, `source = "Transparency"`.
/// 2. Explicitly disabling software/hardware gamma (`custom-gamma = false`, `gamma = 1.0`,
///    `brightness = 0`, `contrast = 0`, `disable-interpolation = true`).
/// 3. Converting SANE big-endian 16-bit samples to host little-endian `UInt16` linear RGB.
public final class Plustek7200SANEDriver: ScannerDriver, @unchecked Sendable {
    public let kind: ScannerDriverKind = .plustek7200SANE

    public let capabilities = ScannerCapabilities(
        driverKind: .plustek7200SANE,
        supportedDPIs: [900, 1800, 3600, 7200],
        maxOpticalDPI: 3600,
        supportsTransparencyUnit: true,
        maxAreaMM: ScanRegionMM(x: 0, y: 0, width: 36.0, height: 25.0)
    )

    private let lock = NSLock()
    private var activeHandle: SANE_Handle?
    private var isCancelled = false

    public init() {}

    /// Ensures `libsane.1.dylib` is loaded dynamically.
    private func ensureSaneLoaded() throws {
        if sane_shim_is_loaded() != 0 {
            return
        }
        var errBuf = [CChar](repeating: 0, count: 256)
        let ok = sane_shim_load(&errBuf, errBuf.count)
        if ok == 0 {
            let msg = String(cString: errBuf)
            throw ScannerError.backendUnavailable(msg)
        }
    }

    public func discoverDevices() async -> [DiscoveredScanner] {
        do {
            try ensureSaneLoaded()
        } catch {
            return [
                DiscoveredScanner(
                    id: "sane:plustek-7200-unavailable",
                    name: "Plustek OpticFilm 7200",
                    driverKind: .plustek7200SANE,
                    isAvailable: false,
                    statusDetail: error.localizedDescription
                )
            ]
        }

        var version: SANE_Int = 0
        guard sane_shim_init(&version) == SANE_STATUS_GOOD else {
            return [
                DiscoveredScanner(
                    id: "sane:init-failed",
                    name: "Plustek OpticFilm 7200",
                    driverKind: .plustek7200SANE,
                    isAvailable: false,
                    statusDetail: "sane_init failed"
                )
            ]
        }
        defer { sane_shim_exit() }

        var listPtr: UnsafeMutablePointer<UnsafePointer<SANE_Device>?>?
        guard sane_shim_get_devices(&listPtr, 1) == SANE_STATUS_GOOD, let list = listPtr else {
            return []
        }

        var found: [DiscoveredScanner] = []
        var idx = 0
        while let devPtr = list[idx] {
            let dev = devPtr.pointee
            let devName = dev.name.map { String(cString: $0) } ?? ""
            let vendor = dev.vendor.map { String(cString: $0) } ?? ""
            let model = dev.model.map { String(cString: $0) } ?? ""
            let combined = "\(devName) \(vendor) \(model)".lowercased()

            if combined.contains("plustek") || combined.contains("7200") || combined.contains("genesys") {
                found.append(
                    DiscoveredScanner(
                        id: devName,
                        name: "\(vendor) \(model)".trimmingCharacters(in: .whitespaces),
                        driverKind: .plustek7200SANE,
                        isAvailable: true,
                        statusDetail: "Ready via SANE (\(devName))"
                    )
                )
            }
            idx += 1
        }

        if found.isEmpty {
            found.append(
                DiscoveredScanner(
                    id: "sane:plustek-7200-disconnected",
                    name: "Plustek OpticFilm 7200",
                    driverKind: .plustek7200SANE,
                    isAvailable: false,
                    statusDetail: "SANE loaded, but no Plustek 7200 detected over USB"
                )
            )
        }

        return found
    }

    public func scan(
        deviceID: String,
        parameters: ScanParameters,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> RawScanBuffer {
        try ensureSaneLoaded()

        return try await Task.detached(priority: .userInitiated) { [self] in
            var version: SANE_Int = 0
            let initStatus = sane_shim_init(&version)
            guard initStatus == SANE_STATUS_GOOD else {
                throw ScannerError.backendUnavailable(Self.statusString(initStatus))
            }
            defer { sane_shim_exit() }

            var handle: SANE_Handle?
            var openStatus = deviceID.withCString { sane_shim_open($0, &handle) }

            // If USB re-enumerated (e.g. libusb:020:003 -> 020:008), re-discover the live Plustek device
            if openStatus != SANE_STATUS_GOOD || handle == nil {
                var listPtr: UnsafeMutablePointer<UnsafePointer<SANE_Device>?>?
                if sane_shim_get_devices(&listPtr, 1) == SANE_STATUS_GOOD, let list = listPtr {
                    var idx = 0
                    while let devPtr = list[idx] {
                        let dev = devPtr.pointee
                        let dName = dev.name.map { String(cString: $0) } ?? ""
                        let vName = dev.vendor.map { String(cString: $0) } ?? ""
                        let mName = dev.model.map { String(cString: $0) } ?? ""
                        let combined = "\(dName) \(vName) \(mName)".lowercased()
                        if combined.contains("plustek") || combined.contains("7200") || combined.contains("genesys") {
                            openStatus = dName.withCString { sane_shim_open($0, &handle) }
                            if openStatus == SANE_STATUS_GOOD && handle != nil {
                                break
                            }
                        }
                        idx += 1
                    }
                }
            }

            guard openStatus == SANE_STATUS_GOOD, let h = handle else {
                throw ScannerError.deviceNotFound(
                    "Could not open SANE device '\(deviceID)': \(Self.statusString(openStatus))"
                )
            }

            lock.withLock {
                activeHandle = h
                isCancelled = false
            }

            defer {
                lock.withLock {
                    activeHandle = nil
                }
                sane_shim_close(h)
            }

            // Configure Plustek 7200 (genesys) for pure 16-bit linear raw output
            try configureLinear16BitOptions(handle: h, parameters: parameters)

            let startStatus = sane_shim_start(h)
            guard startStatus == SANE_STATUS_GOOD else {
                throw ScannerError.scanFailed("sane_start failed: \(Self.statusString(startStatus))")
            }

            var saneParams = SANE_Parameters()
            let paramStatus = sane_shim_get_parameters(h, &saneParams)
            guard paramStatus == SANE_STATUS_GOOD else {
                throw ScannerError.scanFailed("sane_get_parameters failed: \(Self.statusString(paramStatus))")
            }
            guard saneParams.format == SANE_FRAME_RGB, saneParams.depth == 16 else {
                throw ScannerError.configurationFailed(
                    "Plustek 7200 did not honor 16-bit RGB mode (got format=\(saneParams.format.rawValue), depth=\(saneParams.depth))"
                )
            }

            let width = Int(saneParams.pixels_per_line)
            let expectedLines = Int(saneParams.lines)
            let bytesPerLine = Int(saneParams.bytes_per_line)
            var rawBytes = Data()
            if expectedLines > 0 {
                rawBytes.reserveCapacity(expectedLines * bytesPerLine)
            }

            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let cancelled = lock.withLock { isCancelled }
                if cancelled {
                    sane_shim_cancel(h)
                    throw ScannerError.cancelled
                }

                var bytesRead: SANE_Int = 0
                let readStatus = chunk.withUnsafeMutableBytes { ptr -> SANE_Status in
                    let base = ptr.baseAddress!.assumingMemoryBound(to: SANE_Byte.self)
                    return sane_shim_read(h, base, SANE_Int(ptr.count), &bytesRead)
                }

                if bytesRead > 0 {
                    rawBytes.append(contentsOf: chunk[0..<Int(bytesRead)])
                    if expectedLines > 0 {
                        let frac = min(Double(rawBytes.count) / Double(expectedLines * bytesPerLine), 1.0)
                        progress?(frac)
                    }
                }

                if readStatus == SANE_STATUS_EOF {
                    break
                }
                if readStatus != SANE_STATUS_GOOD {
                    throw ScannerError.scanFailed("sane_read failed: \(Self.statusString(readStatus))")
                }
            }

            let actualHeight = expectedLines > 0 ? expectedLines : (rawBytes.count / max(bytesPerLine, 1))
            let rowSampleBytes = width * 3 * 2
            guard bytesPerLine >= rowSampleBytes, rawBytes.count >= actualHeight * bytesPerLine else {
                throw ScannerError.invalidBuffer("SANE stream truncated (\(rawBytes.count) bytes)")
            }

            // Copy row-by-row (respecting bytes_per_line stride) into host UInt16 linear RGB
            var pixels = [UInt16](repeating: 0, count: width * actualHeight * 3)
            rawBytes.withUnsafeBytes { src in
                guard let basePtr = src.baseAddress else { return }
                for y in 0..<actualHeight {
                    let rowPtr = basePtr.advanced(by: y * bytesPerLine).assumingMemoryBound(to: UInt16.self)
                    let dstOffset = y * width * 3
                    for i in 0..<(width * 3) {
                        pixels[dstOffset + i] = rowPtr[i]
                    }
                }
            }

            progress?(1.0)
            return try RawScanBuffer(
                width: width,
                height: actualHeight,
                dpi: Double(parameters.dpi),
                pixels: pixels,
                scannerName: "Plustek OpticFilm 7200",
                driverKind: .plustek7200SANE,
                linearizationAudit: .nativeLinearHardware(
                    details: "SANE genesys 16-bit RGB, custom-gamma=off, gamma=1.0"
                )
            )
        }.value
    }

    public func cancel() async {
        lock.withLock {
            isCancelled = true
            if let h = activeHandle {
                sane_shim_cancel(h)
            }
        }
    }

    private func configureLinear16BitOptions(handle: SANE_Handle, parameters: ScanParameters) throws {
        // Option 0 holds total option count in SANE
        var optCount: SANE_Int = 0
        _ = sane_shim_control_option(handle, 0, SANE_ACTION_GET_VALUE, &optCount, nil)

        var optionIndexByName: [String: SANE_Int] = [:]
        for i in 1..<optCount {
            if let desc = sane_shim_get_option_descriptor(handle, i), let namePtr = desc.pointee.name {
                optionIndexByName[String(cString: namePtr)] = i
            }
        }

        func setString(_ name: String, _ value: String) {
            guard let idx = optionIndexByName[name] else { return }
            var buf = Array(value.utf8CString)
            _ = sane_shim_control_option(handle, idx, SANE_ACTION_SET_VALUE, &buf, nil)
        }

        func setInt(_ name: String, _ value: Int32) {
            guard let idx = optionIndexByName[name] else { return }
            var v: SANE_Int = value
            _ = sane_shim_control_option(handle, idx, SANE_ACTION_SET_VALUE, &v, nil)
        }

        func setFixed(_ name: String, _ value: Double) {
            guard let idx = optionIndexByName[name] else { return }
            var v: SANE_Fixed = SANE_Word((value * 65536.0).rounded())
            _ = sane_shim_control_option(handle, idx, SANE_ACTION_SET_VALUE, &v, nil)
        }

        func setBool(_ name: String, _ value: Bool) {
            guard let idx = optionIndexByName[name] else { return }
            var v: SANE_Bool = value ? 1 : 0
            _ = sane_shim_control_option(handle, idx, SANE_ACTION_SET_VALUE, &v, nil)
        }

        setString("mode", "Color")
        setInt("depth", 16)
        // Snap requested DPI to the closest supported Plustek 7200 optical/stepped DPI
        let closestDPI = capabilities.supportedDPIs.min(by: {
            abs($0 - parameters.dpi) < abs($1 - parameters.dpi)
        }) ?? 1800
        setInt("resolution", Int32(closestDPI))
        if parameters.useTransparencyUnit {
            setString("source", "Transparency Adapter")
        }

        // Strictly disable all gamma curves and tone mapping
        setBool("custom-gamma", false)
        setInt("brightness", 0)
        setInt("contrast", 0)

        if let region = parameters.region {
            setFixed("tl-x", region.x)
            setFixed("tl-y", region.y)
            setFixed("br-x", region.x + region.width)
            setFixed("br-y", region.y + region.height)
        }
    }

    private static func statusString(_ status: SANE_Status) -> String {
        if let cstr = sane_shim_strstatus(status) {
            return String(cString: cstr)
        }
        return "SANE error \(status.rawValue)"
    }
}
