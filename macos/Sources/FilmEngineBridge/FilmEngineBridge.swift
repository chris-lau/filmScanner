import CFilmEngine
import CoreGraphics
import Foundation

public enum FilmType: UInt32, CaseIterable, Identifiable, Sendable {
    case c41ColorNegative = 0
    case blackAndWhiteNegative = 1
    case e6Positive = 2

    public var id: UInt32 { rawValue }

    public var displayName: String {
        switch self {
        case .c41ColorNegative: return "C-41 Color Negative"
        case .blackAndWhiteNegative: return "B&W Negative"
        case .e6Positive: return "E-6 Slide (Positive)"
        }
    }
}

public enum FilmStockPreset: UInt32, CaseIterable, Identifiable, Sendable {
    case generic = 0
    case kodakGold200 = 1
    case kodakUltraMax400 = 2
    case kodakEktar100 = 3
    case kodakPortra400 = 4
    case fujiSuperia400 = 5
    case ilfordHP5Plus = 6

    public var id: UInt32 { rawValue }

    public var displayName: String {
        switch self {
        case .generic: return "Generic / Custom"
        case .kodakGold200: return "Kodak Gold 200"
        case .kodakUltraMax400: return "Kodak UltraMax 400"
        case .kodakEktar100: return "Kodak Ektar 100"
        case .kodakPortra400: return "Kodak Portra 400"
        case .fujiSuperia400: return "Fuji Superia X-TRA 400"
        case .ilfordHP5Plus: return "Ilford HP5 Plus 400"
        }
    }

    public var exportToken: String {
        switch self {
        case .generic: return "Film"
        case .kodakGold200: return "Gold200"
        case .kodakUltraMax400: return "UltraMax400"
        case .kodakEktar100: return "Ektar100"
        case .kodakPortra400: return "Portra400"
        case .fujiSuperia400: return "Superia400"
        case .ilfordHP5Plus: return "HP5Plus"
        }
    }

    public var recommendedFilmType: FilmType {
        switch self {
        case .ilfordHP5Plus: return .blackAndWhiteNegative
        default: return .c41ColorNegative
        }
    }
}

public enum OutputColorSpace: UInt32, CaseIterable, Identifiable, Sendable {
    case sRGB = 0
    case displayP3 = 1
    case adobeRGB = 2

    public var id: UInt32 { rawValue }

    public var displayName: String {
        switch self {
        case .sRGB: return "sRGB IEC61966-2.1"
        case .displayP3: return "Display P3"
        case .adobeRGB: return "Adobe RGB (1998)"
        }
    }

    public var cgColorSpace: CGColorSpace {
        switch self {
        case .sRGB:
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        case .displayP3:
            return CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        case .adobeRGB:
            return CGColorSpace(name: CGColorSpace.adobeRGB1998) ?? CGColorSpaceCreateDeviceRGB()
        }
    }
}

public enum TiffCompression: UInt32, CaseIterable, Identifiable, Sendable {
    case uncompressed = 0
    case lzw = 1

    public var id: UInt32 { rawValue }

    public var displayName: String {
        switch self {
        case .uncompressed: return "Uncompressed"
        case .lzw: return "LZW (Lossless)"
        }
    }
}

public struct FilmBaseSample: Equatable, Sendable {
    public var r: Float
    public var g: Float
    public var b: Float

    public init(r: Float, g: Float, b: Float) {
        self.r = r
        self.g = g
        self.b = b
    }

    init(_ c: FilmBaseSampleC) {
        self.r = c.r
        self.g = c.g
        self.b = c.b
    }

    var cValue: FilmBaseSampleC {
        FilmBaseSampleC(r: r, g: g, b: b)
    }
}

public struct ChannelLevels: Equatable, Sendable {
    public var blackPoint: Float = 0.0
    public var whitePoint: Float = 1.0
    public var gamma: Float = 1.0

    public init(blackPoint: Float = 0.0, whitePoint: Float = 1.0, gamma: Float = 1.0) {
        self.blackPoint = blackPoint
        self.whitePoint = whitePoint
        self.gamma = gamma
    }

    var cValue: ChannelLevelsC {
        ChannelLevelsC(black_point: blackPoint, white_point: whitePoint, gamma: gamma)
    }
}

public struct PerChannelLevels: Equatable, Sendable {
    public var master = ChannelLevels()
    public var red = ChannelLevels()
    public var green = ChannelLevels()
    public var blue = ChannelLevels()

    public init(
        master: ChannelLevels = ChannelLevels(),
        red: ChannelLevels = ChannelLevels(),
        green: ChannelLevels = ChannelLevels(),
        blue: ChannelLevels = ChannelLevels()
    ) {
        self.master = master
        self.red = red
        self.green = green
        self.blue = blue
    }

    var cValue: PerChannelLevelsC {
        PerChannelLevelsC(
            master: master.cValue,
            red: red.cValue,
            green: green.cValue,
            blue: blue.cValue
        )
    }
}

public struct AdjustmentParams: Equatable, Sendable {
    public var exposureEV: Float = 0.0
    public var contrast: Float = 1.0
    public var warmth: Float = 0.0
    public var tint: Float = 0.0
    public var levels = PerChannelLevels()
    public var filmBaseOverride: FilmBaseSample? = nil
    public var autoDustEnabled: Bool = false
    public var autoDustSensitivity: Float = 0.5
    public var chromaDenoise: Float = 0.0
    public var lumaDenoise: Float = 0.0

    public init() {}

    init(_ c: AdjustmentsC) {
        self.exposureEV = c.exposure_ev
        self.contrast = c.contrast
        self.warmth = c.warmth
        self.tint = c.tint
        self.levels = PerChannelLevels(
            master: ChannelLevels(blackPoint: c.levels.master.black_point, whitePoint: c.levels.master.white_point, gamma: c.levels.master.gamma),
            red: ChannelLevels(blackPoint: c.levels.red.black_point, whitePoint: c.levels.red.white_point, gamma: c.levels.red.gamma),
            green: ChannelLevels(blackPoint: c.levels.green.black_point, whitePoint: c.levels.green.white_point, gamma: c.levels.green.gamma),
            blue: ChannelLevels(blackPoint: c.levels.blue.black_point, whitePoint: c.levels.blue.white_point, gamma: c.levels.blue.gamma)
        )
        self.filmBaseOverride = c.has_film_base_override != 0 ? FilmBaseSample(c.film_base_override) : nil
        self.autoDustEnabled = c.auto_dust_enabled != 0
        self.autoDustSensitivity = c.auto_dust_sensitivity
        self.chromaDenoise = c.chroma_denoise
        self.lumaDenoise = c.luma_denoise
    }

    var cValue: AdjustmentsC {
        AdjustmentsC(
            exposure_ev: exposureEV,
            contrast: contrast,
            warmth: warmth,
            tint: tint,
            levels: levels.cValue,
            has_film_base_override: filmBaseOverride != nil ? 1 : 0,
            film_base_override: (filmBaseOverride ?? FilmBaseSample(r: 0.8, g: 0.38, b: 0.18)).cValue,
            auto_dust_enabled: autoDustEnabled ? 1 : 0,
            auto_dust_sensitivity: autoDustSensitivity,
            chroma_denoise: chromaDenoise,
            luma_denoise: lumaDenoise
        )
    }
}

public struct SpotHealOp: Equatable, Sendable, Identifiable {
    public let id = UUID()
    public var x: Float
    public var y: Float
    public var radius: Float

    public init(x: Float, y: Float, radius: Float) {
        self.x = x
        self.y = y
        self.radius = radius
    }

    var cValue: SpotHealOpC {
        SpotHealOpC(x: x, y: y, radius: radius)
    }
}

public struct HistogramData: Sendable {
    public let red: [UInt32]
    public let green: [UInt32]
    public let blue: [UInt32]
    public let luma: [UInt32]

    public static let empty = HistogramData(
        red: [UInt32](repeating: 0, count: 256),
        green: [UInt32](repeating: 0, count: 256),
        blue: [UInt32](repeating: 0, count: 256),
        luma: [UInt32](repeating: 0, count: 256)
    )
}

public struct RenderedPreview: @unchecked Sendable {
    public let cgImage: CGImage
    public let width: Int
    public let height: Int
    public let histogram: HistogramData
}

public struct ExportedFrameInfo: Sendable, Identifiable {
    public let id = UUID()
    public let path: String
    public let width: Int
    public let height: Int

    public init(path: String, width: Int, height: Int) {
        self.path = path
        self.width = width
        self.height = height
    }
}

public struct ExportRequest: Sendable {
    public var outputDirectory: String
    public var namingTemplate: String
    public var colorSpace: OutputColorSpace
    public var compression: TiffCompression
    public var roll: String
    public var stock: String
    public var scanner: String
    public var date: String

    public init(
        outputDirectory: String,
        namingTemplate: String = "{roll}_{frame:02}_{stock}",
        colorSpace: OutputColorSpace = .displayP3,
        compression: TiffCompression = .lzw,
        roll: String = "Roll001",
        stock: String = "Portra400",
        scanner: String = "EpsonV550",
        date: String = ""
    ) {
        self.outputDirectory = outputDirectory
        self.namingTemplate = namingTemplate
        self.colorSpace = colorSpace
        self.compression = compression
        self.roll = roll
        self.stock = stock
        self.scanner = scanner
        if date.isEmpty {
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd"
            self.date = df.string(from: Date())
        } else {
            self.date = date
        }
    }
}

public enum EngineBridgeError: Error, LocalizedError {
    case sessionCreationFailed
    case operationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .sessionCreationFailed: return "Processing engine failed to initialize session"
        case .operationFailed(let msg): return "Processing engine error: \(msg)"
        }
    }
}

/// Safe Swift wrapper around the Layer 2 Rust processing engine (`film_engine_ffi`).
/// All heavy image math stays strictly isolated inside Rust.
public final class FilmEngineSession: @unchecked Sendable {
    private let handle: OpaquePointer
    private let lock = NSLock()

    public init(
        pixels: [UInt16],
        width: Int,
        height: Int,
        dpi: Double,
        scannerName: String
    ) throws {
        let ptr: OpaquePointer? = pixels.withUnsafeBufferPointer { buf in
            scannerName.withCString { nameCStr in
                engine_session_create(
                    buf.baseAddress,
                    buf.count,
                    UInt32(width),
                    UInt32(height),
                    dpi,
                    nameCStr
                )
            }
        }
        guard let valid = ptr else {
            throw EngineBridgeError.sessionCreationFailed
        }
        self.handle = valid
    }

    deinit {
        engine_session_destroy(handle)
    }

    public func setFilmType(_ filmType: FilmType) {
        lock.lock()
        defer { lock.unlock() }
        engine_session_set_film_type(handle, filmType.rawValue)
    }

    public func setPreInverted(_ preInverted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        engine_session_set_pre_inverted(handle, preInverted ? 1 : 0)
    }

    public func setStockPreset(_ preset: FilmStockPreset) {
        lock.lock()
        defer { lock.unlock() }
        engine_session_set_stock_preset(handle, preset.rawValue)
    }

    public func getStripFilmBase() -> FilmBaseSample {
        lock.lock()
        defer { lock.unlock() }
        return FilmBaseSample(engine_session_get_strip_film_base(handle))
    }

    public func setStripFilmBase(_ sample: FilmBaseSample) {
        lock.lock()
        defer { lock.unlock() }
        engine_session_set_strip_film_base(handle, sample.cValue)
    }

    @discardableResult
    public func sampleEyedropper(normX: Float, normY: Float, targetCropID: UInt32? = nil) throws -> FilmBaseSample {
        lock.lock()
        defer { lock.unlock() }
        var out = FilmBaseSampleC(r: 0, g: 0, b: 0)
        let rc = engine_session_sample_eyedropper(handle, normX, normY, targetCropID ?? 0, &out)
        guard rc == 0 else {
            throw EngineBridgeError.operationFailed("sample_eyedropper failed (\(rc))")
        }
        return FilmBaseSample(out)
    }

    public struct DetectedCrop: Sendable {
        public let id: UInt32
        public let x: Float
        public let y: Float
        public let width: Float
        public let height: Float
    }

    public func detectFrameCrops(alongToAcrossRatio: Float = 0.0) throws -> [DetectedCrop] {
        lock.lock()
        defer { lock.unlock() }
        let maxCrops = 32
        var buf = [DetectedCropC](
            repeating: DetectedCropC(id: 0, x: 0, y: 0, width: 0, height: 0),
            count: maxCrops
        )
        let rc = buf.withUnsafeMutableBufferPointer { ptr in
            engine_session_detect_frames(handle, alongToAcrossRatio, ptr.baseAddress, UInt32(maxCrops))
        }
        guard rc >= 0 else {
            throw EngineBridgeError.operationFailed("detect_frames failed (\(rc))")
        }
        return buf.prefix(Int(rc)).map {
            DetectedCrop(id: $0.id, x: $0.x, y: $0.y, width: $0.width, height: $0.height)
        }
    }

    public func addCrop(x: Float, y: Float, width: Float, height: Float, label: String) -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        return label.withCString { cstr in
            engine_session_add_crop(handle, x, y, width, height, cstr)
        }
    }

    @discardableResult
    public func removeCrop(id: UInt32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return engine_session_remove_crop(handle, id) != 0
    }

    public func updateCropGeometry(
        id: UInt32,
        x: Float,
        y: Float,
        width: Float,
        height: Float,
        quarterTurns: UInt8,
        straightenDegrees: Float,
        flipHorizontal: Bool = false
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        let rc = engine_session_update_crop_geometry(
            handle, id, x, y, width, height, quarterTurns, straightenDegrees, flipHorizontal ? 1 : 0
        )
        guard rc == 0 else {
            throw EngineBridgeError.operationFailed("update_crop_geometry failed (\(rc))")
        }
    }

    public func sampleWhiteBalance(cropID: UInt32, normX: Float, normY: Float) throws -> AdjustmentParams {
        lock.lock()
        defer { lock.unlock() }
        var out = AdjustmentParams().cValue
        let rc = engine_session_sample_white_balance(handle, cropID, normX, normY, &out)
        guard rc == 0 else {
            throw EngineBridgeError.operationFailed("sample_white_balance failed (\(rc))")
        }
        return AdjustmentParams(out)
    }

    public func updateCropAdjustments(id: UInt32, adjustments: AdjustmentParams) throws {
        lock.lock()
        defer { lock.unlock() }
        let rc = engine_session_update_crop_adjustments(handle, id, adjustments.cValue)
        guard rc == 0 else {
            throw EngineBridgeError.operationFailed("update_crop_adjustments failed (\(rc))")
        }
    }

    @discardableResult
    public func autoCalibrateCrop(id: UInt32) throws -> AdjustmentParams {
        lock.lock()
        defer { lock.unlock() }
        var out = AdjustmentParams().cValue
        let rc = engine_session_auto_calibrate_crop(handle, id, &out)
        guard rc == 0 else {
            throw EngineBridgeError.operationFailed("auto_calibrate_crop failed (\(rc))")
        }
        return AdjustmentParams(out)
    }

    @discardableResult
    public func addSpotHeal(cropID: UInt32, op: SpotHealOp) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        let rc = engine_session_add_spot_heal(handle, cropID, op.cValue)
        guard rc >= 0 else {
            throw EngineBridgeError.operationFailed("add_spot_heal failed (\(rc))")
        }
        return Int(rc)
    }

    @discardableResult
    public func popSpotHeal(cropID: UInt32) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        let rc = engine_session_pop_spot_heal(handle, cropID)
        guard rc >= 0 else {
            throw EngineBridgeError.operationFailed("pop_spot_heal failed (\(rc))")
        }
        return Int(rc)
    }

    public func clearSpotHeals(cropID: UInt32) throws {
        lock.lock()
        defer { lock.unlock() }
        let rc = engine_session_clear_spot_heals(handle, cropID)
        guard rc == 0 else {
            throw EngineBridgeError.operationFailed("clear_spot_heals failed (\(rc))")
        }
    }

    public func renderStripPreview(
        adjustments: AdjustmentParams? = nil,
        colorSpace: OutputColorSpace = .displayP3
    ) throws -> RenderedPreview {
        lock.lock()
        defer { lock.unlock() }
        var preview = PreviewBufferC()
        let rc: Int32
        if var adjC = adjustments?.cValue {
            rc = engine_session_render_strip_preview(handle, &adjC, colorSpace.rawValue, &preview)
        } else {
            rc = engine_session_render_strip_preview(handle, nil, colorSpace.rawValue, &preview)
        }
        defer { engine_free_preview(&preview) }
        guard rc == 0 else {
            throw EngineBridgeError.operationFailed("render_strip_preview failed (\(rc))")
        }
        return try Self.makeRenderedPreview(from: preview, colorSpace: colorSpace)
    }

    public func renderCropPreview(
        cropID: UInt32,
        colorSpace: OutputColorSpace = .displayP3
    ) throws -> RenderedPreview {
        lock.lock()
        defer { lock.unlock() }
        var preview = PreviewBufferC()
        let rc = engine_session_render_crop_preview(handle, cropID, colorSpace.rawValue, &preview)
        defer { engine_free_preview(&preview) }
        guard rc == 0 else {
            throw EngineBridgeError.operationFailed("render_crop_preview failed (\(rc))")
        }
        return try Self.makeRenderedPreview(from: preview, colorSpace: colorSpace)
    }

    public func batchExport(request: ExportRequest) throws -> [ExportedFrameInfo] {
        lock.lock()
        defer { lock.unlock() }
        var res = ExportResultC()
        let rc = request.outputDirectory.withCString { dirC in
            request.namingTemplate.withCString { tmplC in
                request.roll.withCString { rollC in
                    request.stock.withCString { stockC in
                        request.scanner.withCString { scanC in
                            request.date.withCString { dateC in
                                engine_session_batch_export(
                                    handle,
                                    dirC,
                                    tmplC,
                                    request.colorSpace.rawValue,
                                    request.compression.rawValue,
                                    rollC,
                                    stockC,
                                    scanC,
                                    dateC,
                                    &res
                                )
                            }
                        }
                    }
                }
            }
        }
        defer { engine_free_export_result(&res) }
        guard rc == 0 else {
            throw EngineBridgeError.operationFailed("batch_export failed (\(rc))")
        }

        var items: [ExportedFrameInfo] = []
        let count = Int(res.count)
        for i in 0..<count {
            let pathStr = res.paths[i].map { String(cString: $0) } ?? ""
            items.append(
                ExportedFrameInfo(
                    path: pathStr,
                    width: Int(res.widths[i]),
                    height: Int(res.heights[i])
                )
            )
        }
        return items
    }

    /// Saves the immutable, un-inverted 16-bit linear raw sensor buffer as a lossless 16-bit TIFF
    /// (without an embedded ICC profile) for non-destructive archival and future re-export.
    public func saveRawTIFF(
        to url: URL,
        compression: TiffCompression = .lzw
    ) throws {
        let rc = url.path.withCString { pathC in
            engine_session_save_raw_tiff(handle, pathC, compression.rawValue)
        }
        guard rc == 0 else {
            throw EngineBridgeError.operationFailed("save_raw_tiff failed (\(rc))")
        }
    }

    public struct DecodedRawTIFF: Sendable {
        public let pixels: [UInt16]
        public let width: Int
        public let height: Int
        public let dpi: Double
    }

    /// Decodes a 16-bit RGB TIFF directly via the Rust engine without CoreGraphics color conversion,
    /// preserving bit-exact 16-bit linear samples and exact DPI tags.
    public static func decodeRawTIFF(at url: URL) throws -> DecodedRawTIFF {
        let data = try Data(contentsOf: url)
        var outPtr: UnsafeMutablePointer<UInt16>? = nil
        var outCount: Int = 0
        var outWidth: UInt32 = 0
        var outHeight: UInt32 = 0
        var outDpi: Double = 3200.0

        let rc: Int32 = data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else {
                return -1
            }
            return engine_decode_tiff_16bit(
                base,
                data.count,
                &outPtr,
                &outCount,
                &outWidth,
                &outHeight,
                &outDpi
            )
        }
        guard rc == 0, let ptr = outPtr, outCount > 0 else {
            throw EngineBridgeError.operationFailed("decode_tiff_16bit failed (\(rc))")
        }
        defer { engine_free_u16_buffer(ptr, outCount) }
        let pixels = Array(UnsafeBufferPointer(start: ptr, count: outCount))
        return DecodedRawTIFF(
            pixels: pixels,
            width: Int(outWidth),
            height: Int(outHeight),
            dpi: outDpi
        )
    }

    public static func previewFilename(
        template: String,
        frameNumber: Int,
        roll: String,
        stock: String,
        scanner: String,
        date: String
    ) -> String {
        let ptr: UnsafeMutablePointer<CChar>? = template.withCString { tmplC in
            roll.withCString { rollC in
                stock.withCString { stockC in
                    scanner.withCString { scanC in
                        date.withCString { dateC in
                            engine_preview_filename(tmplC, UInt32(frameNumber), rollC, stockC, scanC, dateC)
                        }
                    }
                }
            }
        }
        guard let p = ptr else { return "frame.tif" }
        defer { engine_free_string(p) }
        return String(cString: p)
    }

    private static func makeRenderedPreview(
        from buf: PreviewBufferC,
        colorSpace: OutputColorSpace
    ) throws -> RenderedPreview {
        guard let ptr = buf.rgba_ptr, buf.rgba_len > 0 else {
            throw EngineBridgeError.operationFailed("Empty preview RGBA buffer")
        }
        let width = Int(buf.width)
        let height = Int(buf.height)
        let data = Data(bytes: ptr, count: buf.rgba_len)

        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace.cgColorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              )
        else {
            throw EngineBridgeError.operationFailed("Failed to wrap preview buffer as CGImage")
        }

        let histR = withUnsafeBytes(of: buf.hist_r) { Array($0.bindMemory(to: UInt32.self)) }
        let histG = withUnsafeBytes(of: buf.hist_g) { Array($0.bindMemory(to: UInt32.self)) }
        let histB = withUnsafeBytes(of: buf.hist_b) { Array($0.bindMemory(to: UInt32.self)) }
        let histL = withUnsafeBytes(of: buf.hist_luma) { Array($0.bindMemory(to: UInt32.self)) }

        return RenderedPreview(
            cgImage: cgImage,
            width: width,
            height: height,
            histogram: HistogramData(red: histR, green: histG, blue: histB, luma: histL)
        )
    }
}
