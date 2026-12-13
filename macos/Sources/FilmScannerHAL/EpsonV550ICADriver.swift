import CoreGraphics
import Foundation
import ImageCaptureCore
import ImageIO
import UniformTypeIdentifiers

/// Layer 1 driver for the Epson Perfection V550 using macOS `ImageCaptureCore`.
///
/// Enforces the identical 16-bit linear raw output contract as `Plustek7200SANEDriver`:
/// 1. Opens the Epson V550 `ICScannerDevice` and selects the Transparency Unit (`positiveTransparency`
///    or `negativeTransparency` with raw 16-bit RGB; falls back to flatbed if TPU is absent).
/// 2. Configures `bitDepth = .depth16Bits`, `pixelDataType = .RGB`, `transferMode = .fileBased`
///    (uncompressed TIFF) to prevent 8-bit truncation or JPEG compression.
/// 3. Runs the **Linearity Enforcement Gate** (`TRCLinearizer`): inspects the delivered TIFF's
///    `CGColorSpace`/ICC profile and, if Epson's ICA driver baked in a Gamma 1.8 / 2.2 / sRGB TRC,
///    applies the exact 65,536-entry inverse LUT inside this driver before emitting `RawScanBuffer`.
public final class EpsonV550ICADriver: NSObject, ScannerDriver, @unchecked Sendable {
    public let kind: ScannerDriverKind = .epsonV550ICA

    public let capabilities = ScannerCapabilities(
        driverKind: .epsonV550ICA,
        supportedDPIs: [300, 600, 1200, 2400, 3200, 4800, 6400],
        maxOpticalDPI: 6400,
        supportsTransparencyUnit: true,
        maxAreaMM: .film120Strip
    )

    private var browser: ICDeviceBrowser?
    private var discoveredDevices: [String: ICScannerDevice] = [:]
    private let stateLock = NSLock()

    // Active scan continuation state
    private var activeDevice: ICScannerDevice?
    private var scanContinuation: CheckedContinuation<RawScanBuffer, Error>?
    private var activeParameters: ScanParameters?
    private var activeScannedAreaMM: ScanRegionMM?
    private var activeIsPreInverted: Bool = false
    private var progressHandler: (@Sendable (Double) -> Void)?
    private var tempDownloadDir: URL?

    public override init() {
        super.init()
    }

    public func discoverDevices() async -> [DiscoveredScanner] {
        await MainActor.run {
            if self.browser == nil {
                let b = ICDeviceBrowser()
                b.delegate = self
                b.browsedDeviceTypeMask = ICDeviceTypeMask(
                    rawValue: ICDeviceTypeMask.scanner.rawValue | ICDeviceLocationTypeMask.local.rawValue
                )!
                b.start()
                self.browser = b
            }
        }

        // Brief discovery window for ImageCaptureCore USB enumeration
        try? await Task.sleep(nanoseconds: 250_000_000)

        let snapshot = stateLock.withLock { discoveredDevices }

        var results: [DiscoveredScanner] = []
        for (id, dev) in snapshot {
            let name = dev.name ?? "Epson Scanner"
            results.append(
                DiscoveredScanner(
                    id: id,
                    name: name,
                    driverKind: .epsonV550ICA,
                    isAvailable: true,
                    statusDetail: "Ready via macOS Image Capture"
                )
            )
        }

        if results.isEmpty {
            results.append(
                DiscoveredScanner(
                    id: "ica:epson-v550-disconnected",
                    name: "Epson Perfection V550",
                    driverKind: .epsonV550ICA,
                    isAvailable: false,
                    statusDetail: "No Epson Perfection V550 detected in macOS Image Capture"
                )
            )
        }
        return results
    }

    public func scan(
        deviceID: String,
        parameters: ScanParameters,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> RawScanBuffer {
        let device = stateLock.withLock { discoveredDevices[deviceID] }

        guard let scanner = device else {
            throw ScannerError.deviceNotFound(
                "Epson Perfection V550 ('\(deviceID)') is not connected via macOS Image Capture."
            )
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilmScanner_ICA_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        return try await withCheckedThrowingContinuation { continuation in
            Task { @MainActor in
                self.stateLock.withLock {
                    self.activeDevice = scanner
                    self.scanContinuation = continuation
                    self.activeParameters = parameters
                    self.progressHandler = progress
                    self.tempDownloadDir = tmpDir
                }

                scanner.delegate = self
                scanner.transferMode = .fileBased
                scanner.downloadsDirectory = tmpDir
                scanner.documentName = "epson_raw_16bit"
                scanner.documentUTI = UTType.tiff.identifier

                if scanner.hasOpenSession {
                    self.configureAndStartScan(scanner: scanner, parameters: parameters)
                } else {
                    scanner.requestOpenSession()
                }
            }
        }
    }

    public func cancel() async {
        await MainActor.run {
            let (dev, cont) = self.stateLock.withLock { () -> (ICScannerDevice?, CheckedContinuation<RawScanBuffer, Error>?) in
                let d = self.activeDevice
                let c = self.scanContinuation
                self.scanContinuation = nil
                self.activeDevice = nil
                return (d, c)
            }

            dev?.cancelScan()
            cont?.resume(throwing: ScannerError.cancelled)
        }
    }

    /// Converts a scanned `CGImage` delivered by ImageCaptureCore into a guaranteed 16-bit linear
    /// `RawScanBuffer`, applying `TRCLinearizer` if the ICA driver baked in a transfer curve.
    public static func extractLinearRawBuffer(
        from cgImage: CGImage,
        dpi: Double,
        scannerName: String,
        scannedAreaMM: ScanRegionMM? = nil,
        isPreInverted: Bool = false
    ) throws -> RawScanBuffer {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            throw ScannerError.invalidBuffer("ImageCaptureCore returned empty CGImage")
        }

        let (profileName, detectedCurve) = TRCLinearizer.detectTransferCurve(colorSpace: cgImage.colorSpace)
        fputs("[EpsonV550] colorSpace='\(profileName)' detectedCurve=\(detectedCurve.label)\n", stderr)

        // When ImageCaptureCore attaches an ICC profile (including Epson's Custom ICC),
        // convert directly to linear sRGB via CoreGraphics/ColorSync so per-channel TRCs,
        // chromaticity matrices, and white-point adaptation are all inverted accurately.
        let linearSRGB = (cgImage.colorSpace != nil) ? CGColorSpace(name: CGColorSpace.linearSRGB) : nil
        let targetSpace = linearSRGB ?? (cgImage.colorSpace ?? CGColorSpaceCreateDeviceRGB())
        let convertedByColorSync = (linearSRGB != nil)

        var rgba16 = [UInt16](repeating: 0, count: width * height * 4)
        let bytesPerRow = width * 4 * MemoryLayout<UInt16>.size
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        )

        let drawn = rgba16.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 16,
                bytesPerRow: bytesPerRow,
                space: targetSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }

        guard drawn else {
            throw ScannerError.scanFailed("Failed to extract 16-bit pixels from ImageCaptureCore output")
        }

        // Strip padding alpha -> interleaved 16-bit RGB in parallel across CPU cores
        let pixelCount = width * height
        var rgb16 = [UInt16](repeating: 0, count: pixelCount * 3)
        let chunkSize = 32768
        let chunkCount = (pixelCount + chunkSize - 1) / chunkSize
        rgba16.withUnsafeBufferPointer { srcBuf in
            rgb16.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                DispatchQueue.concurrentPerform(iterations: chunkCount) { chunkIdx in
                    let start = chunkIdx * chunkSize
                    let end = min(start + chunkSize, pixelCount)
                    for i in start..<end {
                        let s = i * 4
                        let d = i * 3
                        dst[d] = src[s]
                        dst[d + 1] = src[s + 1]
                        dst[d + 2] = src[s + 2]
                    }
                }
            }
        }

        // Enforce strict linear light contract when ColorSync did not already convert to linearSRGB
        if !convertedByColorSync {
            TRCLinearizer.linearizeInPlace(&rgb16, curve: detectedCurve)
        }

        let audit: LinearizationAudit
        if detectedCurve == .linear {
            audit = .nativeLinearHardware(details: "ImageCaptureCore 16-bit linear (\(profileName))")
        } else {
            audit = .invertedDriverTRC(
                detectedProfile: profileName,
                gammaOrStandard: detectedCurve.label
            )
        }

        return try RawScanBuffer(
            width: width,
            height: height,
            dpi: dpi,
            pixels: rgb16,
            scannerName: scannerName,
            driverKind: .epsonV550ICA,
            linearizationAudit: audit,
            scannedAreaMM: scannedAreaMM,
            isPreInverted: isPreInverted
        )
    }

    @MainActor
    private func configureAndStartScan(
        scanner: ICScannerDevice,
        parameters: ScanParameters,
        attempt: Int = 0
    ) {
        let desiredTPU: ICScannerFunctionalUnitType = parameters.isNegativeFilm
            ? .negativeTransparency
            : .positiveTransparency
        let hasDesiredTPU = scanner.availableFunctionalUnitTypes.contains(
            NSNumber(value: desiredTPU.rawValue)
        )
        let hasPosTPU = scanner.availableFunctionalUnitTypes.contains(
            NSNumber(value: ICScannerFunctionalUnitType.positiveTransparency.rawValue)
        )
        if parameters.useTransparencyUnit && !hasDesiredTPU && attempt < 15 {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard self.stateLock.withLock({ self.scanContinuation != nil }) else { return }
                self.configureAndStartScan(scanner: scanner, parameters: parameters, attempt: attempt + 1)
            }
            return
        }

        let unitType: ICScannerFunctionalUnitType
        if parameters.useTransparencyUnit && hasDesiredTPU {
            // Negative transparency configures Epson's hardware lamp/CCD blue exposure for the
            // C-41 orange mask (preventing 8-bit blue clipping to 0), emitting an unclipped
            // pre-inverted linear positive; E-6 slides use positive transparency.
            unitType = desiredTPU
        } else if parameters.useTransparencyUnit && hasPosTPU {
            unitType = .positiveTransparency
        } else {
            unitType = .flatbed
        }

        if scanner.selectedFunctionalUnit.type != unitType {
            scanner.requestSelect(unitType)
            return
        }

        let unit = scanner.selectedFunctionalUnit
        unit.measurementUnit = .inches
        if (unit.physicalSize.width <= 0 || unit.physicalSize.height <= 0) && attempt < 15 {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard self.stateLock.withLock({ self.scanContinuation != nil }) else { return }
                self.configureAndStartScan(scanner: scanner, parameters: parameters, attempt: attempt + 1)
            }
            return
        }

        startScanOnSelectedUnit(scanner: scanner, parameters: parameters)
    }

    @MainActor
    private func startScanOnSelectedUnit(scanner: ICScannerDevice, parameters: ScanParameters) {
        let unit = scanner.selectedFunctionalUnit
        unit.measurementUnit = .inches
        unit.pixelDataType = .RGB
        if unit.supportedBitDepths.contains(Int(ICScannerBitDepth.depth16Bits.rawValue)) {
            unit.bitDepth = .depth16Bits
        } else {
            unit.bitDepth = .depth8Bits
        }
        unit.resolution = parameters.dpi
        stateLock.withLock {
            self.activeIsPreInverted = (unit.type == .negativeTransparency)
        }
        fputs("[EpsonV550] unit=\(unit.type.rawValue) bitDepth=\(unit.bitDepth.rawValue) supportedBitDepths=\(Array(unit.supportedBitDepths))\n", stderr)

        let mmPerInch = 25.4
        let physW = unit.physicalSize.width
        let physH = unit.physicalSize.height

        if let region = parameters.region {
            let rx = max(0, min(physW - 0.05, region.x / mmPerInch))
            let rw = max(0.05, min(physW - rx, region.width / mmPerInch))
            let rh = max(0.05, min(physH, region.height / mmPerInch))
            // ImageCaptureCore's scanArea with ICEXIFOrientation1 uses top-left origin
            // (y=0 at top of the scanner bed), matching ScanRegionMM.
            let ry = max(0, min(physH - rh, region.y / mmPerInch))
            let reqRect = NSRect(x: rx, y: ry, width: rw, height: rh)
            unit.scanArea = reqRect
            stateLock.withLock {
                self.activeScannedAreaMM = region
            }
            fputs(
                "[EpsonV550] phys=\(String(format: "%.2fx%.2f", physW, physH))in dpi=\(unit.resolution) reqRect=\(reqRect) actualScanArea=\(unit.scanArea)\n",
                stderr
            )
        } else {
            unit.scanArea = NSRect(origin: .zero, size: unit.physicalSize)
            stateLock.withLock {
                self.activeScannedAreaMM = ScanRegionMM(
                    x: 0,
                    y: 0,
                    width: physW * mmPerInch,
                    height: physH * mmPerInch
                )
            }
            fputs(
                "[EpsonV550] prescan phys=\(String(format: "%.2fx%.2f", physW, physH))in dpi=\(unit.resolution) actualScanArea=\(unit.scanArea)\n",
                stderr
            )
        }

        scanner.requestScan()
    }

    private func finishScan(with result: Result<RawScanBuffer, Error>) {
        stateLock.lock()
        let cont = scanContinuation
        let dir = tempDownloadDir
        scanContinuation = nil
        activeDevice = nil
        activeParameters = nil
        progressHandler = nil
        tempDownloadDir = nil
        stateLock.unlock()

        if let dir {
            try? FileManager.default.removeItem(at: dir)
        }
        switch result {
        case .success(let buf): cont?.resume(returning: buf)
        case .failure(let err): cont?.resume(throwing: err)
        }
    }
}

extension EpsonV550ICADriver: ICDeviceBrowserDelegate {
    public func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let scanner = device as? ICScannerDevice else { return }
        let name = (scanner.name ?? "").lowercased()
        // Accept Epson V550 / Perfection scanners (or any ICA scanner exposing transparency)
        if name.contains("epson") || name.contains("v550") || name.contains("perfection") {
            let id = scanner.uuidString ?? scanner.name ?? UUID().uuidString
            stateLock.lock()
            discoveredDevices[id] = scanner
            stateLock.unlock()
        }
    }

    public func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        let id = device.uuidString ?? device.name ?? ""
        stateLock.lock()
        discoveredDevices.removeValue(forKey: id)
        stateLock.unlock()
    }
}

extension EpsonV550ICADriver: ICScannerDeviceDelegate {
    public func didRemove(_ device: ICDevice) {
        finishScan(with: .failure(ScannerError.deviceNotFound("Epson V550 disconnected during scan")))
    }

    public func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        if let error {
            finishScan(with: .failure(ScannerError.scanFailed(error.localizedDescription)))
            return
        }
        stateLock.lock()
        let params = activeParameters
        stateLock.unlock()
        if let scanner = device as? ICScannerDevice, let params {
            Task { @MainActor in
                self.configureAndStartScan(scanner: scanner, parameters: params)
            }
        }
    }

    public func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {}

    public func scannerDevice(
        _ scanner: ICScannerDevice,
        didSelect functionalUnit: ICScannerFunctionalUnit,
        error: (any Error)?
    ) {
        if let error {
            finishScan(with: .failure(ScannerError.configurationFailed(error.localizedDescription)))
            return
        }
        stateLock.lock()
        let params = activeParameters
        stateLock.unlock()
        if let params {
            Task { @MainActor in
                let expected: ICScannerFunctionalUnitType = params.isNegativeFilm
                    ? .negativeTransparency
                    : .positiveTransparency
                if params.useTransparencyUnit && functionalUnit.type != expected {
                    return
                }
                self.configureAndStartScan(scanner: scanner, parameters: params)
            }
        }
    }

    public func scannerDevice(_ scanner: ICScannerDevice, didScanTo url: URL) {
        stateLock.lock()
        let dpi = Double(activeParameters?.dpi ?? 3200)
        let region = activeScannedAreaMM ?? activeParameters?.region
        let isPreInv = activeIsPreInverted
        let name = scanner.name ?? "Epson Perfection V550"
        let prog = progressHandler
        stateLock.unlock()

        prog?(0.95)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else {
            finishScan(with: .failure(ScannerError.scanFailed("Unable to decode TIFF returned by ImageCaptureCore")))
            return
        }
        fputs("[EpsonV550] didScanTo \(cgImage.width)x\(cgImage.height)px bpc=\(cgImage.bitsPerComponent) preInverted=\(isPreInv) dpi=\(dpi)\n", stderr)

        do {
            let buffer = try Self.extractLinearRawBuffer(
                from: cgImage,
                dpi: dpi,
                scannerName: name,
                scannedAreaMM: region,
                isPreInverted: isPreInv
            )
            prog?(1.0)
            finishScan(with: .success(buffer))
        } catch {
            finishScan(with: .failure(error))
        }
    }

    public func scannerDevice(_ scanner: ICScannerDevice, didCompleteScanWithError error: (any Error)?) {
        if let error {
            finishScan(with: .failure(ScannerError.scanFailed(error.localizedDescription)))
        }
    }
}
