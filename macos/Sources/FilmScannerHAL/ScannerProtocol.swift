import Foundation

/// Identifies which hardware (or virtual) driver produced a `RawScanBuffer`.
public enum ScannerDriverKind: String, Sendable, CaseIterable, Codable {
    case plustek7200SANE = "Plustek OpticFilm 7200 (SANE)"
    case epsonV550ICA = "Epson Perfection V550 (Image Capture)"
    case virtualStrip = "Virtual 120 Film Strip"
}

/// Audit record proving how the HAL driver enforced the 16-bit linear raw contract.
public enum LinearizationAudit: Sendable, Equatable {
    /// Hardware delivered native 16-bit linear sensor data with gamma/tone curves disabled.
    case nativeLinearHardware(details: String)
    /// Driver detected a non-linear ICC/TRC profile baked in by the OS driver and applied an exact inverse LUT.
    case invertedDriverTRC(detectedProfile: String, gammaOrStandard: String)
    /// Synthetic or pre-linearized 16-bit linear test data.
    case syntheticLinear(details: String)

    public var summary: String {
        switch self {
        case .nativeLinearHardware(let d):
            return "Native 16-bit Linear (\(d))"
        case .invertedDriverTRC(let profile, let trc):
            return "Linearized (inverted \(trc) from \(profile))"
        case .syntheticLinear(let d):
            return "Synthetic 16-bit Linear (\(d))"
        }
    }
}

/// Canonical 16-bit linear raw buffer emitted by every HAL driver.
/// All drivers MUST emit identical little-endian interleaved RGB UInt16 linear light data
/// with no gamma curves or tone mapping applied.
public struct RawScanBuffer: Sendable {
    public let width: Int
    public let height: Int
    public let dpi: Double
    /// Interleaved [R, G, B, R, G, B, ...] in 0...65535 linear light.
    public let pixels: [UInt16]
    public let scannerName: String
    public let driverKind: ScannerDriverKind
    public let timestamp: Date
    public let linearizationAudit: LinearizationAudit
    /// Physical scan area in millimeters that this buffer covers (used to map crop boxes to high-res regions).
    public let scannedAreaMM: ScanRegionMM
    /// True when the scanner's hardware negative mode already inverted the orange mask into
    /// unclipped linear positive light (e.g. Epson V550 `.negativeTransparency`).
    public let isPreInverted: Bool

    public init(
        width: Int,
        height: Int,
        dpi: Double,
        pixels: [UInt16],
        scannerName: String,
        driverKind: ScannerDriverKind,
        timestamp: Date = Date(),
        linearizationAudit: LinearizationAudit,
        scannedAreaMM: ScanRegionMM? = nil,
        isPreInverted: Bool = false
    ) throws {
        guard width > 0, height > 0 else {
            throw ScannerError.invalidBuffer("Width and height must be positive")
        }
        guard pixels.count == width * height * 3 else {
            throw ScannerError.invalidBuffer(
                "Expected \(width * height * 3) UInt16 samples, got \(pixels.count)"
            )
        }
        self.width = width
        self.height = height
        self.dpi = dpi
        self.pixels = pixels
        self.scannerName = scannerName
        self.driverKind = driverKind
        self.timestamp = timestamp
        self.linearizationAudit = linearizationAudit
        let mmPerInch = 25.4
        self.scannedAreaMM = scannedAreaMM ?? ScanRegionMM(
            x: 0,
            y: 0,
            width: Double(width) / max(dpi, 1.0) * mmPerInch,
            height: Double(height) / max(dpi, 1.0) * mmPerInch
        )
        self.isPreInverted = isPreInverted
    }
}

/// Physical scan region in millimeters (origin at top-left of scan bed / holder).
public struct ScanRegionMM: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Standard 35mm single-frame holder area (36x24mm + rebate margin).
    public static let film35mm = ScanRegionMM(x: 0, y: 0, width: 38.0, height: 26.0)
    /// Standard 120 medium format strip holder area (62x195mm on Epson V550 TPU).
    public static let film120Strip = ScanRegionMM(x: 0, y: 0, width: 62.0, height: 195.0)
}

public struct ScanParameters: Sendable {
    public var dpi: Int
    public var region: ScanRegionMM?
    public var useTransparencyUnit: Bool
    /// True for negative film (C-41 / B&W), false for positive slide film (E-6).
    public var isNegativeFilm: Bool
    /// True for monochrome / B&W negative film.
    public var isMonochromeFilm: Bool

    public init(
        dpi: Int = 3200,
        region: ScanRegionMM? = nil,
        useTransparencyUnit: Bool = true,
        isNegativeFilm: Bool = true,
        isMonochromeFilm: Bool = false
    ) {
        self.dpi = dpi
        self.region = region
        self.useTransparencyUnit = useTransparencyUnit
        self.isNegativeFilm = isNegativeFilm
        self.isMonochromeFilm = isMonochromeFilm
    }
}

public struct ScannerCapabilities: Sendable {
    public let driverKind: ScannerDriverKind
    public let supportedDPIs: [Int]
    public let maxOpticalDPI: Int
    public let supportsTransparencyUnit: Bool
    public let maxAreaMM: ScanRegionMM

    public init(
        driverKind: ScannerDriverKind,
        supportedDPIs: [Int],
        maxOpticalDPI: Int,
        supportsTransparencyUnit: Bool,
        maxAreaMM: ScanRegionMM
    ) {
        self.driverKind = driverKind
        self.supportedDPIs = supportedDPIs
        self.maxOpticalDPI = maxOpticalDPI
        self.supportsTransparencyUnit = supportsTransparencyUnit
        self.maxAreaMM = maxAreaMM
    }
}

public struct DiscoveredScanner: Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let driverKind: ScannerDriverKind
    public let isAvailable: Bool
    public let statusDetail: String

    public init(
        id: String,
        name: String,
        driverKind: ScannerDriverKind,
        isAvailable: Bool,
        statusDetail: String
    ) {
        self.id = id
        self.name = name
        self.driverKind = driverKind
        self.isAvailable = isAvailable
        self.statusDetail = statusDetail
    }
}

public enum ScannerError: Error, LocalizedError, Sendable {
    case backendUnavailable(String)
    case deviceNotFound(String)
    case configurationFailed(String)
    case scanFailed(String)
    case cancelled
    case invalidBuffer(String)

    public var errorDescription: String? {
        switch self {
        case .backendUnavailable(let m): return "Scanner backend unavailable: \(m)"
        case .deviceNotFound(let m): return "Scanner not found: \(m)"
        case .configurationFailed(let m): return "Scanner configuration failed: \(m)"
        case .scanFailed(let m): return "Scan failed: \(m)"
        case .cancelled: return "Scan cancelled"
        case .invalidBuffer(let m): return "Invalid scan buffer: \(m)"
        }
    }
}

/// Layer 1 Hardware Abstraction Layer protocol implemented by every scanner driver.
public protocol ScannerDriver: Sendable {
    var kind: ScannerDriverKind { get }
    var capabilities: ScannerCapabilities { get }

    func discoverDevices() async -> [DiscoveredScanner]
    func scan(
        deviceID: String,
        parameters: ScanParameters,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> RawScanBuffer
    func cancel() async
}
