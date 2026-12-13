import Foundation

/// Aggregates all Layer 1 HAL scanner drivers behind a single discovery and acquisition facade.
public final class ScannerRegistry: Sendable {
    public let plustekDriver: Plustek7200SANEDriver
    public let epsonDriver: EpsonV550ICADriver
    public let virtualDriver: VirtualFilmScannerDriver

    public init() {
        self.plustekDriver = Plustek7200SANEDriver()
        self.epsonDriver = EpsonV550ICADriver()
        self.virtualDriver = VirtualFilmScannerDriver()
    }

    public func driver(for kind: ScannerDriverKind) -> any ScannerDriver {
        switch kind {
        case .plustek7200SANE: return plustekDriver
        case .epsonV550ICA: return epsonDriver
        case .virtualStrip: return virtualDriver
        }
    }

    public func discoverAll() async -> [DiscoveredScanner] {
        async let v = virtualDriver.discoverDevices()
        async let p = plustekDriver.discoverDevices()
        async let e = epsonDriver.discoverDevices()
        let (vd, pd, ed) = await (v, p, e)
        return vd + pd + ed
    }

    public func scan(
        scanner: DiscoveredScanner,
        parameters: ScanParameters,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> RawScanBuffer {
        let drv = driver(for: scanner.driverKind)
        return try await drv.scan(deviceID: scanner.id, parameters: parameters, progress: progress)
    }

    public func cancelAll() async {
        await plustekDriver.cancel()
        await epsonDriver.cancel()
        await virtualDriver.cancel()
    }
}
