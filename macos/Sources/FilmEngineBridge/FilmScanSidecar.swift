import Foundation

/// Serializable physical scan region (in mm) stored in a `.filmscan.json` sidecar.
public struct SidecarRegionMM: Codable, Equatable, Sendable {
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
}

/// Serializable crop box + per-frame adjustments + spot heals stored in a `.filmscan.json` sidecar.
public struct SidecarCrop: Codable, Equatable, Sendable {
    public var label: String
    public var x: Float
    public var y: Float
    public var width: Float
    public var height: Float
    public var rotationQuarterTurns: UInt8
    public var straightenDegrees: Float
    public var flipHorizontal: Bool
    public var adjustments: AdjustmentParams
    public var spotHeals: [SpotHealOp]

    public init(
        label: String,
        x: Float,
        y: Float,
        width: Float,
        height: Float,
        rotationQuarterTurns: UInt8 = 0,
        straightenDegrees: Float = 0.0,
        flipHorizontal: Bool = false,
        adjustments: AdjustmentParams = AdjustmentParams(),
        spotHeals: [SpotHealOp] = []
    ) {
        self.label = label
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.rotationQuarterTurns = rotationQuarterTurns
        self.straightenDegrees = straightenDegrees
        self.flipHorizontal = flipHorizontal
        self.adjustments = adjustments
        self.spotHeals = spotHeals
    }

    private enum CodingKeys: String, CodingKey {
        case label, x, y, width, height
        case rotationQuarterTurns, straightenDegrees, flipHorizontal
        case adjustments, spotHeals
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.label = try c.decodeIfPresent(String.self, forKey: .label) ?? "Frame 01"
        self.x = try c.decodeIfPresent(Float.self, forKey: .x) ?? 0.0
        self.y = try c.decodeIfPresent(Float.self, forKey: .y) ?? 0.0
        self.width = try c.decodeIfPresent(Float.self, forKey: .width) ?? 1.0
        self.height = try c.decodeIfPresent(Float.self, forKey: .height) ?? 1.0
        self.rotationQuarterTurns = try c.decodeIfPresent(UInt8.self, forKey: .rotationQuarterTurns) ?? 0
        self.straightenDegrees = try c.decodeIfPresent(Float.self, forKey: .straightenDegrees) ?? 0.0
        self.flipHorizontal = try c.decodeIfPresent(Bool.self, forKey: .flipHorizontal) ?? false
        self.adjustments = try c.decodeIfPresent(AdjustmentParams.self, forKey: .adjustments) ?? AdjustmentParams()
        self.spotHeals = try c.decodeIfPresent([SpotHealOp].self, forKey: .spotHeals) ?? []
    }
}

/// Versioned non-destructive adjustment sidecar paired with a 16-bit linear `.raw.tif` archive.
/// Every field decodes with safe defaults so older sidecar files remain loadable as new adjustment
/// controls are added in future versions of FilmScanner.
public struct FilmScanSidecar: Codable, Equatable, Sendable {
    public static let currentSchemaVersion: Int = 1
    public static let sidecarSuffix: String = ".filmscan.json"
    public static let rawTiffSuffix: String = ".raw.tif"

    public var schemaVersion: Int
    public var rawFilename: String
    public var scannerName: String
    public var dpi: Double
    public var isPreInverted: Bool
    public var scannedAreaMM: SidecarRegionMM?
    public var filmType: FilmType
    public var stockPreset: FilmStockPreset
    public var stripFilmBase: FilmBaseSample
    public var crops: [SidecarCrop]
    public var exportRoll: String
    public var exportStock: String
    public var namingTemplate: String
    public var updatedAt: Date

    public init(
        schemaVersion: Int = FilmScanSidecar.currentSchemaVersion,
        rawFilename: String,
        scannerName: String,
        dpi: Double,
        isPreInverted: Bool,
        scannedAreaMM: SidecarRegionMM? = nil,
        filmType: FilmType,
        stockPreset: FilmStockPreset,
        stripFilmBase: FilmBaseSample,
        crops: [SidecarCrop],
        exportRoll: String = "Roll001",
        exportStock: String = "Portra400",
        namingTemplate: String = "{roll}_{frame:02}_{stock}",
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.rawFilename = rawFilename
        self.scannerName = scannerName
        self.dpi = dpi
        self.isPreInverted = isPreInverted
        self.scannedAreaMM = scannedAreaMM
        self.filmType = filmType
        self.stockPreset = stockPreset
        self.stripFilmBase = stripFilmBase
        self.crops = crops
        self.exportRoll = exportRoll
        self.exportStock = exportStock
        self.namingTemplate = namingTemplate
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, rawFilename, scannerName, dpi, isPreInverted, scannedAreaMM
        case filmType, stockPreset, stripFilmBase, crops
        case exportRoll, exportStock, namingTemplate, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.rawFilename = try c.decodeIfPresent(String.self, forKey: .rawFilename) ?? ""
        self.scannerName = try c.decodeIfPresent(String.self, forKey: .scannerName) ?? "Archived Scan"
        self.dpi = try c.decodeIfPresent(Double.self, forKey: .dpi) ?? 3200.0
        self.isPreInverted = try c.decodeIfPresent(Bool.self, forKey: .isPreInverted) ?? false
        self.scannedAreaMM = try c.decodeIfPresent(SidecarRegionMM.self, forKey: .scannedAreaMM)
        self.filmType = try c.decodeIfPresent(FilmType.self, forKey: .filmType) ?? .c41ColorNegative
        self.stockPreset = try c.decodeIfPresent(FilmStockPreset.self, forKey: .stockPreset) ?? .generic
        self.stripFilmBase = try c.decodeIfPresent(FilmBaseSample.self, forKey: .stripFilmBase)
            ?? FilmBaseSample(r: 0.79, g: 0.37, b: 0.17)
        self.crops = try c.decodeIfPresent([SidecarCrop].self, forKey: .crops) ?? []
        self.exportRoll = try c.decodeIfPresent(String.self, forKey: .exportRoll) ?? "Roll001"
        self.exportStock = try c.decodeIfPresent(String.self, forKey: .exportStock) ?? "Portra400"
        self.namingTemplate = try c.decodeIfPresent(String.self, forKey: .namingTemplate) ?? "{roll}_{frame:02}_{stock}"
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    /// Strips `.filmscan.json`, `.raw.tif`, `.raw.tiff`, `.tif`, or `.tiff` to obtain the shared base stem.
    public static func baseStem(for url: URL) -> String {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        for suffix in [sidecarSuffix, ".raw.tiff", rawTiffSuffix, ".tiff", ".tif", ".json"] {
            if lower.hasSuffix(suffix) {
                return String(name.dropLast(suffix.count))
            }
        }
        return url.deletingPathExtension().lastPathComponent
    }

    /// Computes the sibling `.filmscan.json` URL for a given raw TIFF URL.
    public static func sidecarURL(forRawTIFF rawURL: URL) -> URL {
        let dir = rawURL.deletingLastPathComponent()
        let stem = baseStem(for: rawURL)
        return dir.appendingPathComponent(stem + sidecarSuffix)
    }

    /// Computes the sibling `.raw.tif` URL for a given `.filmscan.json` URL (or uses `rawFilename` if present).
    public static func rawTIFFURL(forSidecar sidecarURL: URL, rawFilename: String? = nil) -> URL {
        let dir = sidecarURL.deletingLastPathComponent()
        if let rawName = rawFilename, !rawName.isEmpty {
            return dir.appendingPathComponent(rawName)
        }
        let stem = baseStem(for: sidecarURL)
        return dir.appendingPathComponent(stem + rawTiffSuffix)
    }

    /// Writes the sidecar as pretty-printed, sorted-key JSON with ISO-8601 timestamps.
    public func write(to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }

    /// Loads a sidecar from disk using ISO-8601 date decoding and forward-compatible defaults.
    public static func load(from url: URL) throws -> FilmScanSidecar {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(FilmScanSidecar.self, from: data)
    }
}

// MARK: - Forward-Compatible Codable Conformances for Bridge Types

extension FilmType: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            switch str {
            case "c41ColorNegative": self = .c41ColorNegative
            case "blackAndWhiteNegative": self = .blackAndWhiteNegative
            case "e6Positive": self = .e6Positive
            default: self = .c41ColorNegative
            }
        } else if let raw = try? container.decode(UInt32.self), let val = FilmType(rawValue: raw) {
            self = val
        } else {
            self = .c41ColorNegative
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .c41ColorNegative: try container.encode("c41ColorNegative")
        case .blackAndWhiteNegative: try container.encode("blackAndWhiteNegative")
        case .e6Positive: try container.encode("e6Positive")
        }
    }
}

extension FilmStockPreset: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            switch str {
            case "generic": self = .generic
            case "kodakGold200": self = .kodakGold200
            case "kodakUltraMax400": self = .kodakUltraMax400
            case "kodakEktar100": self = .kodakEktar100
            case "kodakPortra400": self = .kodakPortra400
            case "fujiSuperia400": self = .fujiSuperia400
            case "ilfordHP5Plus": self = .ilfordHP5Plus
            default: self = .generic
            }
        } else if let raw = try? container.decode(UInt32.self), let val = FilmStockPreset(rawValue: raw) {
            self = val
        } else {
            self = .generic
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .generic: try container.encode("generic")
        case .kodakGold200: try container.encode("kodakGold200")
        case .kodakUltraMax400: try container.encode("kodakUltraMax400")
        case .kodakEktar100: try container.encode("kodakEktar100")
        case .kodakPortra400: try container.encode("kodakPortra400")
        case .fujiSuperia400: try container.encode("fujiSuperia400")
        case .ilfordHP5Plus: try container.encode("ilfordHP5Plus")
        }
    }
}

extension FilmBaseSample: Codable {
    private enum CodingKeys: String, CodingKey { case r, g, b }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let r = try c.decodeIfPresent(Float.self, forKey: .r) ?? 0.79
        let g = try c.decodeIfPresent(Float.self, forKey: .g) ?? 0.37
        let b = try c.decodeIfPresent(Float.self, forKey: .b) ?? 0.17
        self.init(r: r, g: g, b: b)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(r, forKey: .r)
        try c.encode(g, forKey: .g)
        try c.encode(b, forKey: .b)
    }
}

extension ChannelLevels: Codable {
    private enum CodingKeys: String, CodingKey { case blackPoint, whitePoint, gamma }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let bp = try c.decodeIfPresent(Float.self, forKey: .blackPoint) ?? 0.0
        let wp = try c.decodeIfPresent(Float.self, forKey: .whitePoint) ?? 1.0
        let g = try c.decodeIfPresent(Float.self, forKey: .gamma) ?? 1.0
        self.init(blackPoint: bp, whitePoint: wp, gamma: g)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(blackPoint, forKey: .blackPoint)
        try c.encode(whitePoint, forKey: .whitePoint)
        try c.encode(gamma, forKey: .gamma)
    }
}

extension PerChannelLevels: Codable {
    private enum CodingKeys: String, CodingKey { case master, red, green, blue }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let master = try c.decodeIfPresent(ChannelLevels.self, forKey: .master) ?? ChannelLevels()
        let red = try c.decodeIfPresent(ChannelLevels.self, forKey: .red) ?? ChannelLevels()
        let green = try c.decodeIfPresent(ChannelLevels.self, forKey: .green) ?? ChannelLevels()
        let blue = try c.decodeIfPresent(ChannelLevels.self, forKey: .blue) ?? ChannelLevels()
        self.init(master: master, red: red, green: green, blue: blue)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(master, forKey: .master)
        try c.encode(red, forKey: .red)
        try c.encode(green, forKey: .green)
        try c.encode(blue, forKey: .blue)
    }
}

extension AdjustmentParams: Codable {
    private enum CodingKeys: String, CodingKey {
        case exposureEV, contrast, warmth, tint, levels
        case filmBaseOverride, autoDustEnabled, autoDustSensitivity
        case chromaDenoise, lumaDenoise
    }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.exposureEV = try c.decodeIfPresent(Float.self, forKey: .exposureEV) ?? 0.0
        self.contrast = try c.decodeIfPresent(Float.self, forKey: .contrast) ?? 1.0
        self.warmth = try c.decodeIfPresent(Float.self, forKey: .warmth) ?? 0.0
        self.tint = try c.decodeIfPresent(Float.self, forKey: .tint) ?? 0.0
        self.levels = try c.decodeIfPresent(PerChannelLevels.self, forKey: .levels) ?? PerChannelLevels()
        self.filmBaseOverride = try c.decodeIfPresent(FilmBaseSample.self, forKey: .filmBaseOverride)
        self.autoDustEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoDustEnabled) ?? false
        self.autoDustSensitivity = try c.decodeIfPresent(Float.self, forKey: .autoDustSensitivity) ?? 0.5
        self.chromaDenoise = try c.decodeIfPresent(Float.self, forKey: .chromaDenoise) ?? 0.0
        self.lumaDenoise = try c.decodeIfPresent(Float.self, forKey: .lumaDenoise) ?? 0.0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(exposureEV, forKey: .exposureEV)
        try c.encode(contrast, forKey: .contrast)
        try c.encode(warmth, forKey: .warmth)
        try c.encode(tint, forKey: .tint)
        try c.encode(levels, forKey: .levels)
        try c.encodeIfPresent(filmBaseOverride, forKey: .filmBaseOverride)
        try c.encode(autoDustEnabled, forKey: .autoDustEnabled)
        try c.encode(autoDustSensitivity, forKey: .autoDustSensitivity)
        try c.encode(chromaDenoise, forKey: .chromaDenoise)
        try c.encode(lumaDenoise, forKey: .lumaDenoise)
    }
}

extension SpotHealOp: Codable {
    private enum CodingKeys: String, CodingKey { case x, y, radius }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let x = try c.decodeIfPresent(Float.self, forKey: .x) ?? 0.5
        let y = try c.decodeIfPresent(Float.self, forKey: .y) ?? 0.5
        let radius = try c.decodeIfPresent(Float.self, forKey: .radius) ?? 0.015
        self.init(x: x, y: y, radius: radius)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(x, forKey: .x)
        try c.encode(y, forKey: .y)
        try c.encode(radius, forKey: .radius)
    }
}
