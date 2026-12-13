import AppKit
import CoreGraphics
import FilmEngineBridge
import FilmScannerHAL
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Thin Layer 3 ViewModel: manages UI state and dispatches all scanning to Layer 1 (`FilmScannerHAL`)
/// and all image processing / TIFF export to Layer 2 (`FilmEngineSession`).
/// Performs zero image math.
@MainActor
public final class ScannerViewModel: ObservableObject {
    private let registry = ScannerRegistry()
    private var engineSession: FilmEngineSession?
    private var highResCropSessions: [UInt32: (session: FilmEngineSession, cropID: UInt32)] = [:]
    private var highResCropMeta: [UInt32: HighResCropMeta] = [:]
    private let renderQueue = DispatchQueue(label: "com.filmscanner.render", qos: .userInteractive)
    private var renderGeneration: UInt64 = 0
    private var lastScannedAreaMM: ScanRegionMM?
    private var currentRawDPI: Double = 3200.0
    private var currentRawScannerName: String = "Scanner"
    private var currentIsPreInverted: Bool = false
    private var activeRawTIFFURL: URL? = nil

    private struct HighResCropMeta {
        var dpi: Double
        var scannerName: String
        var isPreInverted: Bool
        var areaMM: ScanRegionMM
        var rawTIFFURL: URL?
        var sidecarURL: URL?
    }

    // Optional demo overlay caption (nil in normal interactive use)
    @Published public var demoCaption: String? = nil
    @Published public var isPrescanLoaded: Bool = false
    @Published public var showSidebar: Bool = true
    @Published public var showInspector: Bool = true
    @Published public var highResCropIDs: Set<UInt32> = []
    @Published public var showBeforeComparison: Bool = false {
        didSet { scheduleRender() }
    }
    @Published public var showClippingOverlay: Bool = false {
        didSet { scheduleRender() }
    }
    @Published public var statusIsError: Bool = false

    // Layer 1 state
    @Published public var scanners: [DiscoveredScanner] = []
    @Published public var selectedScannerID: String = "" {
        didSet {
            let validDPIs = availableDPIOptions.map(\.dpi)
            if oldValue != selectedScannerID || !validDPIs.contains(scanDPI) {
                switch selectedScanner?.driverKind {
                case .plustek7200SANE: scanDPI = 3600
                case .epsonV550ICA: scanDPI = 2400
                case .virtualStrip, nil: scanDPI = 2400
                }
            }
        }
    }
    @Published public var scanDPI: Int = 2400

    public var selectedScanner: DiscoveredScanner? {
        scanners.first(where: { $0.id == selectedScannerID })
    }

    public var isSingleFrameScanner: Bool {
        selectedScanner?.driverKind == .plustek7200SANE
    }

    public var availableDPIOptions: [(dpi: Int, label: String)] {
        switch selectedScanner?.driverKind {
        case .plustek7200SANE:
            return [
                (3600, "3600 DPI (Optical)"),
            ]
        case .epsonV550ICA:
            return [
                (600, "600 DPI (Prescan)"),
                (2400, "2400 DPI (Optical)"),
            ]
        case .virtualStrip, nil:
            return [
                (600, "600 DPI (Prescan)"),
                (2400, "2400 DPI (Optical)"),
            ]
        }
    }
    @Published public var isScanning: Bool = false
    @Published public var scanProgress: Double = 0.0
    @Published public var linearityAuditText: String = "No scan loaded"
    @Published public var rawResolutionText: String = "—"

    // Layer 2 session state (mirrored for UI bindings)
    @Published public var filmType: FilmType = .c41ColorNegative {
        didSet {
            if filmType == .e6Positive && activeTool == .eyedropper {
                activeTool = .crop
            }
            engineSession?.setFilmType(filmType)
            for (_, hr) in highResCropSessions {
                hr.session.setFilmType(filmType)
            }
            scheduleRender()
        }
    }
    @Published public var stockPreset: FilmStockPreset = .kodakPortra400 {
        didSet {
            engineSession?.setStockPreset(stockPreset)
            for (_, hr) in highResCropSessions {
                hr.session.setStockPreset(stockPreset)
            }
            if stockPreset != .generic {
                exportStock = stockPreset.exportToken
                if stockPreset == .ilfordHP5Plus && filmType != .blackAndWhiteNegative {
                    filmType = .blackAndWhiteNegative
                } else if stockPreset != .ilfordHP5Plus && filmType == .blackAndWhiteNegative {
                    filmType = .c41ColorNegative
                }
            }
            scheduleRender()
        }
    }
    @Published public var stripFilmBase = FilmBaseSample(r: 0.79, g: 0.37, b: 0.17)
    @Published public var crops: [CropBoxModel] = []
    @Published public var selectedCropID: UInt32? = nil {
        didSet {
            lastAutoSummary = nil
            scheduleRender()
        }
    }

    // Canvas interaction state
    @Published public var activeTool: CanvasTool = .crop
    @Published public var viewMode: CanvasViewMode = .fullStrip {
        didSet { scheduleRender() }
    }
    @Published public var aspectPreset: AspectRatioPreset = .free
    @Published public var healBrushRadius: Float = 0.018
    @Published public var inspectorTab: InspectorTab = .adjust
    @Published public var levelsChannel: LevelsChannelTab = .master
    @Published public var previewColorSpace: OutputColorSpace = .displayP3 {
        didSet { scheduleRender() }
    }

    // Rendered display output from Layer 2
    @Published public var previewImage: CGImage?
    @Published public var clippingOverlayImage: CGImage?
    @Published public var histogram: HistogramData = .empty
    @Published public var lastAutoSummary: String? = nil

    // Batch export state
    @Published public var exportDirectory: String = {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        return (pictures ?? FileManager.default.homeDirectoryForCurrentUser)
            .appendingPathComponent("FilmScannerExports").path
    }()
    @Published public var namingTemplate: String = "{roll}_{frame:02}_{stock}"
    @Published public var exportRoll: String = "Roll001"
    @Published public var exportStock: String = "Portra400"
    @Published public var exportColorSpace: OutputColorSpace = .displayP3
    @Published public var exportCompression: TiffCompression = .lzw
    @Published public var exportFormat: ExportFormat = .tiff16
    @Published public var autoSaveRawArchive: Bool = true
    @Published public var activeArchiveURL: URL? = nil
    @Published public var isExporting: Bool = false
    @Published public var statusMessage: String = "Ready — select a scanner or run a Virtual 120 Strip scan."
    @Published public var lastExportedFiles: [ExportedFrameInfo] = []

    public init(autoDiscover: Bool = true) {
        if autoDiscover {
            Task {
                await refreshScanners()
            }
        }
    }

    public var selectedCropIndex: Int? {
        guard let id = selectedCropID else { return nil }
        return crops.firstIndex(where: { $0.id == id })
    }

    public var currentAdjustments: AdjustmentParams {
        get {
            if let idx = selectedCropIndex {
                return crops[idx].adjustments
            }
            return AdjustmentParams()
        }
        set {
            guard let idx = selectedCropIndex else { return }
            if showBeforeComparison {
                showBeforeComparison = false
            }
            lastAutoSummary = nil
            crops[idx].adjustments = newValue
            let cropID = crops[idx].id
            try? engineSession?.updateCropAdjustments(id: cropID, adjustments: newValue)
            if let hr = highResCropSessions[cropID] {
                try? hr.session.updateCropAdjustments(id: hr.cropID, adjustments: newValue)
            }
            scheduleRender()
        }
    }

    public func setStatus(_ message: String, isError: Bool = false) {
        statusMessage = message
        statusIsError = isError
    }

    public func highResDPI(for cropID: UInt32) -> Int? {
        guard let meta = highResCropMeta[cropID] else { return nil }
        return Int(meta.dpi.rounded())
    }

    public func selectAdjacentCrop(delta: Int) {
        guard !crops.isEmpty else { return }
        if let idx = selectedCropIndex {
            let next = (idx + delta + crops.count) % crops.count
            selectedCropID = crops[next].id
        } else {
            selectedCropID = crops.first?.id
        }
    }

    public func toggleViewMode() {
        guard selectedCropID != nil else { return }
        viewMode = (viewMode == .fullStrip) ? .focusedFrame : .fullStrip
    }

    public func removeSelectedCrop() {
        guard let id = selectedCropID else { return }
        removeCropBox(id: id)
    }

    public func resetCurrentLevelsChannel() {
        var a = currentAdjustments
        switch levelsChannel {
        case .master: a.levels.master = ChannelLevels()
        case .red: a.levels.red = ChannelLevels()
        case .green: a.levels.green = ChannelLevels()
        case .blue: a.levels.blue = ChannelLevels()
        }
        currentAdjustments = a
    }

    public func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func revealExportDirectory() {
        let url = URL(fileURLWithPath: exportDirectory)
        NSWorkspace.shared.open(url)
    }

    @discardableResult
    public func openDroppedURLs(_ urls: [URL]) -> Bool {
        guard let url = urls.first(where: {
            let ext = $0.pathExtension.lowercased()
            return ext == "tif" || ext == "tiff" || ext == "json"
        }) else {
            return false
        }
        do {
            try openArchiveOrTIFF(at: url)
            return true
        } catch {
            setStatus("Failed to open file: \(error.localizedDescription)", isError: true)
            return false
        }
    }

    public var previewExportFilename: String {
        let scannerShort = scanners.first(where: { $0.id == selectedScannerID })?.name ?? "Scanner"
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return FilmEngineSession.previewFilename(
            template: namingTemplate,
            frameNumber: 1,
            roll: exportRoll,
            stock: exportStock,
            scanner: scannerShort,
            date: df.string(from: Date())
        )
    }

    // MARK: - Layer 1: Scanner Discovery & Acquisition

    public func refreshScanners() async {
        scanners = await registry.discoverAll()
        if let physical = scanners.first(where: { $0.isAvailable && $0.driverKind != .virtualStrip }) {
            if selectedScannerID.isEmpty || !scanners.contains(where: { $0.id == selectedScannerID && $0.isAvailable }) {
                selectedScannerID = physical.id
            }
        } else if !scanners.contains(where: { $0.id == selectedScannerID }) {
            selectedScannerID = ""
        }
    }

    public func performPrescan() async {
        await performScan(dpiOverride: 600, markAsPrescan: true)
    }

    public func performScan(dpiOverride: Int? = nil, markAsPrescan: Bool = false) async {
        guard let scanner = scanners.first(where: { $0.id == selectedScannerID }) else { return }
        let targetDPI = dpiOverride ?? scanDPI
        isScanning = true
        scanProgress = 0.0
        statusMessage = markAsPrescan
            ? "Prescanning full strip at \(targetDPI) DPI via \(scanner.driverKind.rawValue)..."
            : "Scanning via \(scanner.driverKind.rawValue)..."

        do {
            let params = ScanParameters(
                dpi: targetDPI,
                region: nil,
                useTransparencyUnit: true,
                isNegativeFilm: filmType != .e6Positive,
                isMonochromeFilm: filmType == .blackAndWhiteNegative
            )
            let rawBuffer = try await registry.scan(scanner: scanner, parameters: params) { [weak self] p in
                Task { @MainActor in
                    self?.scanProgress = p
                }
            }

            try ingestRawBuffer(
                rawBuffer,
                autoSeed120Crops: scanner.driverKind == .virtualStrip,
                stayOnStrip: markAsPrescan
            )
            isPrescanLoaded = markAsPrescan

            setStatus(markAsPrescan
                ? "Prescan ready (\(rawBuffer.width)×\(rawBuffer.height)) — detected \(crops.count) frame(s). Adjust boxes or click Scan Crop."
                : "Acquired \(rawBuffer.width)×\(rawBuffer.height) 16-bit linear raw buffer.")
        } catch {
            setStatus("Scan error: \(error.localizedDescription)", isError: true)
        }
        isScanning = false
    }

    /// Scans only the selected crop box's physical region at `scanDPI`, preserving the
    /// prescan strip, all other detected frames, and the user's adjustments / spot-heals.
    public func scanSelectedCropHighRes() async {
        guard let scanner = scanners.first(where: { $0.id == selectedScannerID }),
              let idx = selectedCropIndex,
              let area = lastScannedAreaMM
        else { return }

        let crop = crops[idx]
        let savedBase = stripFilmBase
        let savedAdj = crop.adjustments
        let savedHeals = crop.spotHeals
        let region = ScanRegionMM(
            x: area.x + Double(crop.x) * area.width,
            y: area.y + Double(crop.y) * area.height,
            width: Double(crop.width) * area.width,
            height: Double(crop.height) * area.height
        )

        isScanning = true
        scanProgress = 0.0
        statusMessage = "Scanning \(crop.label) region at \(scanDPI) DPI..."

        do {
            let params = ScanParameters(
                dpi: scanDPI,
                region: region,
                useTransparencyUnit: true,
                isNegativeFilm: filmType != .e6Positive,
                isMonochromeFilm: filmType == .blackAndWhiteNegative
            )
            let rawBuffer = try await registry.scan(scanner: scanner, parameters: params) { [weak self] p in
                Task { @MainActor in
                    self?.scanProgress = p
                }
            }
            let frameSession = try FilmEngineSession(
                pixels: rawBuffer.pixels,
                width: rawBuffer.width,
                height: rawBuffer.height,
                dpi: rawBuffer.dpi,
                scannerName: rawBuffer.scannerName
            )
            frameSession.setFilmType(filmType)
            frameSession.setPreInverted(rawBuffer.isPreInverted)
            frameSession.setStockPreset(stockPreset)
            frameSession.setStripFilmBase(savedBase)
            let hrCropID = frameSession.addCrop(x: 0.0, y: 0.0, width: 1.0, height: 1.0, label: crop.label)
            try? frameSession.updateCropAdjustments(id: hrCropID, adjustments: savedAdj)
            for op in savedHeals {
                _ = try? frameSession.addSpotHeal(cropID: hrCropID, op: op)
            }
            highResCropSessions[crop.id] = (frameSession, hrCropID)
            highResCropIDs.insert(crop.id)
            highResCropMeta[crop.id] = HighResCropMeta(
                dpi: rawBuffer.dpi,
                scannerName: rawBuffer.scannerName,
                isPreInverted: rawBuffer.isPreInverted,
                areaMM: rawBuffer.scannedAreaMM,
                rawTIFFURL: nil,
                sidecarURL: nil
            )
            rawResolutionText = "\(rawBuffer.width)×\(rawBuffer.height) @ \(Int(rawBuffer.dpi)) DPI (16-bit linear)"
            viewMode = .focusedFrame
            scheduleRender()
            setStatus("Scanned \(crop.label) at \(scanDPI) DPI (\(rawBuffer.width)×\(rawBuffer.height)). Other frames preserved.")
        } catch {
            setStatus("Crop scan error: \(error.localizedDescription)", isError: true)
        }
        isScanning = false
    }

    /// Scans each crop box's physical region at `scanDPI` one by one and exports each as a 16-bit TIFF,
    /// skipping empty margins/gaps on the strip.
    public func batchScanAndExportAllCrops() async {
        guard let scanner = scanners.first(where: { $0.id == selectedScannerID }),
              let area = lastScannedAreaMM,
              !crops.isEmpty
        else { return }

        isScanning = true
        isExporting = true
        scanProgress = 0.0
        var exported: [ExportedFrameInfo] = []
        let total = crops.count
        let savedBase = stripFilmBase
        let savedFilmType = filmType
        let savedPreset = stockPreset
        let scannerName = scanner.name

        do {
            for (i, crop) in crops.enumerated() {
                statusMessage = "Scanning & exporting frame \(i + 1)/\(total) at \(scanDPI) DPI..."
                let region = ScanRegionMM(
                    x: area.x + Double(crop.x) * area.width,
                    y: area.y + Double(crop.y) * area.height,
                    width: Double(crop.width) * area.width,
                    height: Double(crop.height) * area.height
                )
                let params = ScanParameters(
                    dpi: scanDPI,
                    region: region,
                    useTransparencyUnit: true,
                    isNegativeFilm: savedFilmType != .e6Positive,
                    isMonochromeFilm: savedFilmType == .blackAndWhiteNegative
                )
                let rawBuffer = try await registry.scan(scanner: scanner, parameters: params) { [weak self] p in
                    Task { @MainActor in
                        self?.scanProgress = (Double(i) + p) / Double(total)
                    }
                }
                let frameSession = try FilmEngineSession(
                    pixels: rawBuffer.pixels,
                    width: rawBuffer.width,
                    height: rawBuffer.height,
                    dpi: rawBuffer.dpi,
                    scannerName: rawBuffer.scannerName
                )
                frameSession.setFilmType(savedFilmType)
                frameSession.setPreInverted(rawBuffer.isPreInverted)
                frameSession.setStockPreset(savedPreset)
                frameSession.setStripFilmBase(savedBase)
                let cid = frameSession.addCrop(x: 0.0, y: 0.0, width: 1.0, height: 1.0, label: crop.label)
                try frameSession.updateCropAdjustments(id: cid, adjustments: crop.adjustments)
                for op in crop.spotHeals {
                    _ = try frameSession.addSpotHeal(cropID: cid, op: op)
                }
                let frameTmpl = namingTemplate
                    .replacingOccurrences(of: "{frame:04}", with: String(format: "%04d", i + 1))
                    .replacingOccurrences(of: "{frame:03}", with: String(format: "%03d", i + 1))
                    .replacingOccurrences(of: "{frame:02}", with: String(format: "%02d", i + 1))
                    .replacingOccurrences(of: "{frame}", with: "\(i + 1)")
                let req = ExportRequest(
                    outputDirectory: exportDirectory,
                    namingTemplate: frameTmpl,
                    colorSpace: exportColorSpace,
                    compression: exportCompression,
                    roll: exportRoll,
                    stock: exportStock,
                    scanner: scannerName
                )
                let res = try frameSession.batchExport(request: req)
                exported.append(contentsOf: Self.finalizeExportFiles(res, format: exportFormat))

                if autoSaveRawArchive, let firstExport = res.first {
                    let rawDir = URL(fileURLWithPath: exportDirectory)
                        .appendingPathComponent("Raw", isDirectory: true)
                    let stem = FilmScanSidecar.baseStem(for: URL(fileURLWithPath: firstExport.path))
                    let rawURL = rawDir.appendingPathComponent(stem + FilmScanSidecar.rawTiffSuffix)
                    let sidecarURL = rawDir.appendingPathComponent(stem + FilmScanSidecar.sidecarSuffix)
                    try frameSession.saveRawTIFF(to: rawURL, compression: .lzw)
                    let sidecarCrop = SidecarCrop(
                        label: crop.label,
                        x: 0.0,
                        y: 0.0,
                        width: 1.0,
                        height: 1.0,
                        rotationQuarterTurns: crop.rotationQuarterTurns,
                        straightenDegrees: crop.straightenDegrees,
                        flipHorizontal: crop.flipHorizontal,
                        adjustments: crop.adjustments,
                        spotHeals: crop.spotHeals
                    )
                    let sidecar = FilmScanSidecar(
                        rawFilename: rawURL.lastPathComponent,
                        scannerName: rawBuffer.scannerName,
                        dpi: rawBuffer.dpi,
                        isPreInverted: rawBuffer.isPreInverted,
                        scannedAreaMM: SidecarRegionMM(
                            x: rawBuffer.scannedAreaMM.x,
                            y: rawBuffer.scannedAreaMM.y,
                            width: rawBuffer.scannedAreaMM.width,
                            height: rawBuffer.scannedAreaMM.height
                        ),
                        filmType: savedFilmType,
                        stockPreset: savedPreset,
                        stripFilmBase: savedBase,
                        crops: [sidecarCrop],
                        exportRoll: exportRoll,
                        exportStock: exportStock,
                        namingTemplate: namingTemplate
                    )
                    try sidecar.write(to: sidecarURL)
                }
            }
            lastExportedFiles = exported
            setStatus("Scanned & exported \(exported.count) \(exportFormat.rawValue) file(s) to \(exportDirectory)")
        } catch {
            setStatus("Batch crop scan failed: \(error.localizedDescription)", isError: true)
        }

        isScanning = false
        isExporting = false
    }

    public func cancelScan() {
        Task {
            await registry.cancelAll()
            isScanning = false
            statusMessage = "Scan cancelled."
        }
    }

    public func openLocalTIFF() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.tiff, .json]
        panel.allowsMultipleSelection = false
        panel.message = "Choose a 16-bit raw film scan (.raw.tif / .tif) or saved adjustments (.filmscan.json)"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try openArchiveOrTIFF(at: url)
            } catch {
                setStatus("Failed to open file: \(error.localizedDescription)", isError: true)
            }
        }
    }

    /// Opens either a `.filmscan.json` sidecar or a 16-bit TIFF (auto-loading any sibling `.filmscan.json`
    /// so all non-destructive adjustments, crops, and `isPreInverted` state are restored).
    public func openArchiveOrTIFF(at url: URL) throws {
        let isJSON = url.pathExtension.lowercased() == "json"
        let sidecarURL: URL
        let rawURL: URL
        let loadedSidecar: FilmScanSidecar?

        if isJSON {
            let sidecar = try FilmScanSidecar.load(from: url)
            sidecarURL = url
            rawURL = FilmScanSidecar.rawTIFFURL(forSidecar: url, rawFilename: sidecar.rawFilename)
            guard FileManager.default.fileExists(atPath: rawURL.path) else {
                throw ScannerError.scanFailed("Missing paired raw TIFF: \(rawURL.lastPathComponent)")
            }
            loadedSidecar = sidecar
        } else {
            rawURL = url
            let candidateSidecar = FilmScanSidecar.sidecarURL(forRawTIFF: url)
            sidecarURL = candidateSidecar
            if FileManager.default.fileExists(atPath: candidateSidecar.path) {
                loadedSidecar = try FilmScanSidecar.load(from: candidateSidecar)
            } else {
                loadedSidecar = nil
            }
        }

        let rawBuffer: RawScanBuffer
        if let decoded = try? FilmEngineSession.decodeRawTIFF(at: rawURL) {
            let dpi = (loadedSidecar?.dpi ?? 0) > 0 ? loadedSidecar!.dpi : decoded.dpi
            let scannerName = loadedSidecar?.scannerName ?? rawURL.lastPathComponent
            let area = loadedSidecar?.scannedAreaMM.map {
                ScanRegionMM(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            }
            rawBuffer = try RawScanBuffer(
                width: decoded.width,
                height: decoded.height,
                dpi: dpi,
                pixels: decoded.pixels,
                scannerName: scannerName,
                driverKind: .virtualStrip,
                linearizationAudit: .nativeLinearHardware(details: "Archived 16-bit Linear TIFF"),
                scannedAreaMM: area,
                isPreInverted: loadedSidecar?.isPreInverted ?? false
            )
        } else {
            let fallback = try registry.virtualDriver.loadTIFFFile(at: rawURL)
            if let sc = loadedSidecar {
                rawBuffer = try RawScanBuffer(
                    width: fallback.width,
                    height: fallback.height,
                    dpi: sc.dpi > 0 ? sc.dpi : fallback.dpi,
                    pixels: fallback.pixels,
                    scannerName: sc.scannerName,
                    driverKind: fallback.driverKind,
                    linearizationAudit: fallback.linearizationAudit,
                    scannedAreaMM: sc.scannedAreaMM.map {
                        ScanRegionMM(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
                    } ?? fallback.scannedAreaMM,
                    isPreInverted: sc.isPreInverted
                )
            } else {
                rawBuffer = fallback
            }
        }

        if let sc = loadedSidecar {
            try ingestRawBufferWithSidecar(rawBuffer, sidecar: sc, rawURL: rawURL, sidecarURL: sidecarURL)
            setStatus("Restored \(rawURL.lastPathComponent) + \(sidecarURL.lastPathComponent) (\(sc.crops.count) frame(s))")
        } else {
            try ingestRawBuffer(rawBuffer, autoSeed120Crops: false)
            if rawURL.lastPathComponent.lowercased().hasSuffix(FilmScanSidecar.rawTiffSuffix) {
                activeRawTIFFURL = rawURL
                activeArchiveURL = sidecarURL
            }
            setStatus("Loaded \(rawURL.lastPathComponent) (\(rawBuffer.width)×\(rawBuffer.height))")
        }
    }

    private func ingestRawBufferWithSidecar(
        _ buffer: RawScanBuffer,
        sidecar: FilmScanSidecar,
        rawURL: URL,
        sidecarURL: URL
    ) throws {
        let session = try FilmEngineSession(
            pixels: buffer.pixels,
            width: buffer.width,
            height: buffer.height,
            dpi: buffer.dpi,
            scannerName: buffer.scannerName
        )
        // Set stockPreset before filmType & exportStock so stockPreset.didSet doesn't clobber saved values.
        self.highResCropSessions.removeAll()
        self.highResCropIDs.removeAll()
        self.highResCropMeta.removeAll()
        self.showBeforeComparison = false
        self.engineSession = session
        self.stockPreset = sidecar.stockPreset
        self.filmType = sidecar.filmType
        self.exportRoll = sidecar.exportRoll
        self.exportStock = sidecar.exportStock
        self.namingTemplate = sidecar.namingTemplate

        session.setFilmType(sidecar.filmType)
        session.setPreInverted(buffer.isPreInverted)
        session.setStockPreset(sidecar.stockPreset)
        session.setStripFilmBase(sidecar.stripFilmBase)

        self.lastScannedAreaMM = buffer.scannedAreaMM
        self.currentRawDPI = buffer.dpi
        self.currentRawScannerName = buffer.scannerName
        self.currentIsPreInverted = buffer.isPreInverted
        self.stripFilmBase = sidecar.stripFilmBase
        self.linearityAuditText = buffer.linearizationAudit.summary
        self.rawResolutionText = "\(buffer.width)×\(buffer.height) @ \(Int(buffer.dpi)) DPI (16-bit linear)"
        self.isPrescanLoaded = false
        self.activeRawTIFFURL = rawURL
        self.activeArchiveURL = sidecarURL

        var restoredCrops: [CropBoxModel] = []
        let sidecarCrops = sidecar.crops.isEmpty
            ? [SidecarCrop(label: "Frame 01", x: 0.0, y: 0.0, width: 1.0, height: 1.0)]
            : sidecar.crops

        for sc in sidecarCrops {
            let cid = session.addCrop(x: sc.x, y: sc.y, width: sc.width, height: sc.height, label: sc.label)
            try? session.updateCropGeometry(
                id: cid,
                x: sc.x,
                y: sc.y,
                width: sc.width,
                height: sc.height,
                quarterTurns: sc.rotationQuarterTurns,
                straightenDegrees: sc.straightenDegrees,
                flipHorizontal: sc.flipHorizontal
            )
            try? session.updateCropAdjustments(id: cid, adjustments: sc.adjustments)
            var healCount = 0
            for op in sc.spotHeals {
                if let cnt = try? session.addSpotHeal(cropID: cid, op: op) {
                    healCount = cnt
                }
            }
            var model = CropBoxModel(
                id: cid,
                label: sc.label,
                x: sc.x,
                y: sc.y,
                width: sc.width,
                height: sc.height
            )
            model.rotationQuarterTurns = sc.rotationQuarterTurns
            model.straightenDegrees = sc.straightenDegrees
            model.flipHorizontal = sc.flipHorizontal
            model.adjustments = sc.adjustments
            model.spotHealCount = healCount
            model.spotHeals = sc.spotHeals
            restoredCrops.append(model)
        }

        self.crops = restoredCrops
        self.selectedCropID = restoredCrops.first?.id
        self.viewMode = restoredCrops.count == 1 ? .focusedFrame : .fullStrip
        scheduleRender()
    }

    private func ingestRawBuffer(
        _ buffer: RawScanBuffer,
        autoSeed120Crops: Bool,
        skipAutoCalibrate: Bool = false,
        stayOnStrip: Bool = false
    ) throws {
        let session = try FilmEngineSession(
            pixels: buffer.pixels,
            width: buffer.width,
            height: buffer.height,
            dpi: buffer.dpi,
            scannerName: buffer.scannerName
        )
        session.setFilmType(filmType)
        session.setPreInverted(buffer.isPreInverted)
        session.setStockPreset(stockPreset)
        self.highResCropSessions.removeAll()
        self.highResCropIDs.removeAll()
        self.highResCropMeta.removeAll()
        self.showBeforeComparison = false
        self.engineSession = session
        self.lastScannedAreaMM = buffer.scannedAreaMM
        self.currentRawDPI = buffer.dpi
        self.currentRawScannerName = buffer.scannerName
        self.currentIsPreInverted = buffer.isPreInverted
        self.activeRawTIFFURL = nil
        self.activeArchiveURL = nil
        self.stripFilmBase = session.getStripFilmBase()
        fputs(
            String(format: "[Engine] stripFilmBase=(%.3f, %.3f, %.3f) linearity='%@'\n",
                   stripFilmBase.r, stripFilmBase.g, stripFilmBase.b, buffer.linearizationAudit.summary),
            stderr
        )
        self.linearityAuditText = buffer.linearizationAudit.summary
        self.rawResolutionText = "\(buffer.width)×\(buffer.height) @ \(Int(buffer.dpi)) DPI (16-bit linear)"
        self.crops = []
        self.selectedCropID = nil

        if stayOnStrip {
            detectFrames()
            viewMode = .fullStrip
        } else if autoSeed120Crops {
            // Seed 3 6x6 crop boxes aligned to the synthetic 120 strip
            let marginY: Float = 0.11
            let frameH: Float = 1.0 - 2.0 * marginY
            let frameW: Float = frameH * Float(buffer.height) / Float(buffer.width)
            let gapX: Float = (1.0 - 3.0 * frameW) / 4.0
            for i in 0..<3 {
                let fx = gapX * Float(i + 1) + frameW * Float(i)
                addCropBox(x: fx, y: marginY, width: frameW, height: frameH, label: String(format: "Frame %02d", i + 1))
            }
            selectedCropID = crops.first?.id
        } else {
            addCropBox(x: 0.06, y: 0.06, width: 0.88, height: 0.88, label: "Frame 01")
            selectedCropID = crops.first?.id
            if !skipAutoCalibrate {
                autoCalibrateSelectedCrop()
            }
            viewMode = .focusedFrame
        }
        scheduleRender()
    }

    public func detectFrames() {
        guard let session = engineSession else { return }
        guard let detected = try? session.detectFrameCrops(alongToAcrossRatio: aspectPreset.alongToAcrossRatio) else { return }
        highResCropSessions.removeAll()
        highResCropIDs.removeAll()
        highResCropMeta.removeAll()
        var models: [CropBoxModel] = []
        for (i, d) in detected.enumerated() {
            var model = CropBoxModel(
                id: d.id,
                label: String(format: "Frame %02d", i + 1),
                x: d.x,
                y: d.y,
                width: d.width,
                height: d.height
            )
            if let calibrated = try? session.autoCalibrateCrop(id: d.id) {
                model.adjustments = calibrated
            }
            models.append(model)
        }
        crops = models
        selectedCropID = crops.first?.id
        statusMessage = "Detected \(crops.count) frame(s)."
        scheduleRender()
    }

    // MARK: - Layer 2 Dispatch: Crops, Eyedropper, Spot-Heal

    public func addCropBox(x: Float, y: Float, width: Float, height: Float, label: String = "") {
        guard let session = engineSession else { return }
        let finalLabel = label.isEmpty ? String(format: "Frame %02d", crops.count + 1) : label
        let id = session.addCrop(x: x, y: y, width: width, height: height, label: finalLabel)
        let model = CropBoxModel(id: id, label: finalLabel, x: x, y: y, width: width, height: height)
        crops.append(model)
        selectedCropID = id
        scheduleRender()
    }

    public func removeCropBox(id: UInt32) {
        engineSession?.removeCrop(id: id)
        highResCropSessions.removeValue(forKey: id)
        highResCropIDs.remove(id)
        highResCropMeta.removeValue(forKey: id)
        crops.removeAll(where: { $0.id == id })
        if selectedCropID == id {
            selectedCropID = crops.first?.id
        }
        scheduleRender()
    }

    public func updateCropGeometry(id: UInt32, x: Float, y: Float, width: Float, height: Float) {
        guard let idx = crops.firstIndex(where: { $0.id == id }) else { return }
        crops[idx].x = max(0, min(0.98, x))
        crops[idx].y = max(0, min(0.98, y))
        crops[idx].width = max(0.02, min(1.0 - crops[idx].x, width))
        crops[idx].height = max(0.02, min(1.0 - crops[idx].y, height))
        try? engineSession?.updateCropGeometry(
            id: id,
            x: crops[idx].x,
            y: crops[idx].y,
            width: crops[idx].width,
            height: crops[idx].height,
            quarterTurns: crops[idx].rotationQuarterTurns,
            straightenDegrees: crops[idx].straightenDegrees,
            flipHorizontal: crops[idx].flipHorizontal
        )
        if viewMode == .focusedFrame {
            scheduleRender()
        }
    }

    public func rotateSelectedCrop(clockwise: Bool) {
        guard let idx = selectedCropIndex else { return }
        let cur = Int(crops[idx].rotationQuarterTurns)
        let next = UInt8((cur + (clockwise ? 1 : 3)) % 4)
        crops[idx].rotationQuarterTurns = next
        let c = crops[idx]
        try? engineSession?.updateCropGeometry(
            id: c.id,
            x: c.x,
            y: c.y,
            width: c.width,
            height: c.height,
            quarterTurns: c.rotationQuarterTurns,
            straightenDegrees: c.straightenDegrees,
            flipHorizontal: c.flipHorizontal
        )
        if let hr = highResCropSessions[c.id] {
            try? hr.session.updateCropGeometry(
                id: hr.cropID,
                x: 0.0,
                y: 0.0,
                width: 1.0,
                height: 1.0,
                quarterTurns: c.rotationQuarterTurns,
                straightenDegrees: c.straightenDegrees,
                flipHorizontal: c.flipHorizontal
            )
        }
        scheduleRender()
    }

    public func toggleFlipHorizontalSelectedCrop() {
        guard let idx = selectedCropIndex else { return }
        crops[idx].flipHorizontal.toggle()
        let c = crops[idx]
        try? engineSession?.updateCropGeometry(
            id: c.id,
            x: c.x,
            y: c.y,
            width: c.width,
            height: c.height,
            quarterTurns: c.rotationQuarterTurns,
            straightenDegrees: c.straightenDegrees,
            flipHorizontal: c.flipHorizontal
        )
        if let hr = highResCropSessions[c.id] {
            try? hr.session.updateCropGeometry(
                id: hr.cropID,
                x: 0.0,
                y: 0.0,
                width: 1.0,
                height: 1.0,
                quarterTurns: c.rotationQuarterTurns,
                straightenDegrees: c.straightenDegrees,
                flipHorizontal: c.flipHorizontal
            )
        }
        scheduleRender()
    }

    public func applyAdjustmentsToAllCrops() {
        guard let idx = selectedCropIndex, let session = engineSession else { return }
        let sourceAdj = crops[idx].adjustments
        for i in crops.indices {
            crops[i].adjustments = sourceAdj
            let cid = crops[i].id
            try? session.updateCropAdjustments(id: cid, adjustments: sourceAdj)
            if let hr = highResCropSessions[cid] {
                try? hr.session.updateCropAdjustments(id: hr.cropID, adjustments: sourceAdj)
            }
        }
        statusMessage = "Applied adjustments to all \(crops.count) frame(s)."
        scheduleRender()
    }

    public func sampleWhiteBalanceAt(normCropX: Float, normCropY: Float) {
        guard let idx = selectedCropIndex, let session = engineSession else { return }
        let cropID = crops[idx].id
        do {
            let updated = try session.sampleWhiteBalance(cropID: cropID, normX: normCropX, normY: normCropY)
            crops[idx].adjustments = updated
            if let hr = highResCropSessions[cropID] {
                try? hr.session.updateCropAdjustments(id: hr.cropID, adjustments: updated)
            }
            setStatus(String(
                format: "White balance neutralized (Warmth %+.2f, Tint %+.2f)",
                updated.warmth, updated.tint
            ))
            scheduleRender()
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }

    public func sampleFilmBaseAt(normX: Float, normY: Float, overrideSelectedCropOnly: Bool = false) {
        guard let session = engineSession else { return }
        let targetID: UInt32? = overrideSelectedCropOnly ? selectedCropID : nil
        do {
            let sample = try session.sampleEyedropper(normX: normX, normY: normY, targetCropID: targetID)
            if overrideSelectedCropOnly, let idx = selectedCropIndex {
                crops[idx].adjustments.filmBaseOverride = sample
                let cropID = crops[idx].id
                if let hr = highResCropSessions[cropID] {
                    try? hr.session.updateCropAdjustments(id: hr.cropID, adjustments: crops[idx].adjustments)
                }
                setStatus(String(format: "Frame base override: R=%.3f G=%.3f B=%.3f", sample.r, sample.g, sample.b))
            } else {
                stripFilmBase = sample
                for (_, hr) in highResCropSessions {
                    hr.session.setStripFilmBase(sample)
                }
                setStatus(String(format: "Strip film base sampled: R=%.3f G=%.3f B=%.3f", sample.r, sample.g, sample.b))
            }
            scheduleRender()
        } catch {
            setStatus(error.localizedDescription, isError: true)
        }
    }

    public func applySpotHealAt(normCropX: Float, normCropY: Float) {
        guard let idx = selectedCropIndex, let session = engineSession else { return }
        let cropID = crops[idx].id
        let op = SpotHealOp(x: normCropX, y: normCropY, radius: healBrushRadius)
        do {
            let count = try session.addSpotHeal(cropID: cropID, op: op)
            if let hr = highResCropSessions[cropID] {
                _ = try? hr.session.addSpotHeal(cropID: hr.cropID, op: op)
            }
            crops[idx].spotHealCount = count
            crops[idx].spotHeals.append(op)
            scheduleRender()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    public func undoSpotHeal() {
        guard let idx = selectedCropIndex, let session = engineSession else { return }
        let cropID = crops[idx].id
        if let count = try? session.popSpotHeal(cropID: cropID) {
            if let hr = highResCropSessions[cropID] {
                _ = try? hr.session.popSpotHeal(cropID: hr.cropID)
            }
            crops[idx].spotHealCount = count
            if !crops[idx].spotHeals.isEmpty {
                crops[idx].spotHeals.removeLast()
            }
            scheduleRender()
        }
    }

    public func clearSpotHeals() {
        guard let idx = selectedCropIndex, let session = engineSession else { return }
        let cropID = crops[idx].id
        try? session.clearSpotHeals(cropID: cropID)
        if let hr = highResCropSessions[cropID] {
            try? hr.session.clearSpotHeals(cropID: hr.cropID)
        }
        crops[idx].spotHealCount = 0
        crops[idx].spotHeals.removeAll()
        scheduleRender()
    }

    public func resetCurrentAdjustments() {
        currentAdjustments = AdjustmentParams()
        lastAutoSummary = nil
    }

    private func formatAutoSummary(_ adj: AdjustmentParams) -> String {
        let gr = adj.levels.red.gamma
        let gg = adj.levels.green.gamma
        let gb = adj.levels.blue.gamma
        let gammaPart = (abs(gr - gg) < 0.02 && abs(gg - gb) < 0.02)
            ? String(format: "γ %.2f", gg)
            : String(format: "γ %.2f/%.2f/%.2f", gr, gg, gb)
        return String(
            format: "Auto: EV %+.2f  |  R %.2f–%.2f  G %.2f–%.2f  B %.2f–%.2f (%@)",
            adj.exposureEV,
            adj.levels.red.blackPoint, adj.levels.red.whitePoint,
            adj.levels.green.blackPoint, adj.levels.green.whitePoint,
            adj.levels.blue.blackPoint, adj.levels.blue.whitePoint,
            gammaPart
        )
    }

    public func autoCalibrateSelectedCrop() {
        guard let idx = selectedCropIndex, let session = engineSession else { return }
        let cropID = crops[idx].id
        if let calibrated = try? session.autoCalibrateCrop(id: cropID) {
            crops[idx].adjustments = calibrated
            if let hr = highResCropSessions[cropID] {
                try? hr.session.updateCropAdjustments(id: hr.cropID, adjustments: calibrated)
            }
            let summary = formatAutoSummary(calibrated)
            lastAutoSummary = summary
            statusMessage = summary
            scheduleRender()
        }
    }

    // MARK: - Rendering (Delegated to Layer 2 Rust Proxy)

    nonisolated private static func executeRender(
        session: FilmEngineSession,
        mode: CanvasViewMode,
        cropID: UInt32?,
        hrTarget: (session: FilmEngineSession, cropID: UInt32)?,
        stripAdj: AdjustmentParams?,
        colorSpace: OutputColorSpace,
        showBefore: Bool
    ) -> (image: CGImage, histogram: HistogramData)? {
        let effectiveStripAdj = showBefore ? AdjustmentParams() : stripAdj

        if mode == .focusedFrame, let cid = cropID {
            let targetSession = hrTarget?.session ?? session
            let targetCID = hrTarget?.cropID ?? cid
            if showBefore, let saved = stripAdj {
                try? targetSession.updateCropAdjustments(id: targetCID, adjustments: AdjustmentParams())
                defer {
                    try? targetSession.updateCropAdjustments(id: targetCID, adjustments: saved)
                }
                if let r = try? targetSession.renderCropPreview(cropID: targetCID, colorSpace: colorSpace) {
                    return (r.cgImage, r.histogram)
                }
                return nil
            }
            if let r = try? targetSession.renderCropPreview(cropID: targetCID, colorSpace: colorSpace) {
                return (r.cgImage, r.histogram)
            }
            return nil
        }

        guard let stripRendered = try? session.renderStripPreview(adjustments: effectiveStripAdj, colorSpace: colorSpace) else {
            return nil
        }
        var hist = stripRendered.histogram
        if let cid = cropID {
            let targetSession = hrTarget?.session ?? session
            let targetCID = hrTarget?.cropID ?? cid
            if showBefore, let saved = stripAdj {
                try? targetSession.updateCropAdjustments(id: targetCID, adjustments: AdjustmentParams())
                defer {
                    try? targetSession.updateCropAdjustments(id: targetCID, adjustments: saved)
                }
                if let r = try? targetSession.renderCropPreview(cropID: targetCID, colorSpace: colorSpace) {
                    hist = r.histogram
                }
            } else if let r = try? targetSession.renderCropPreview(cropID: targetCID, colorSpace: colorSpace) {
                hist = r.histogram
            }
        }
        return (stripRendered.cgImage, hist)
    }

    nonisolated private static func buildClippingOverlay(from cgImage: CGImage) -> CGImage? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0,
              let srcCFData = cgImage.dataProvider?.data,
              let srcPtr = CFDataGetBytePtr(srcCFData)
        else { return nil }

        let bytesPerRow = cgImage.bytesPerRow
        let srcLen = CFDataGetLength(srcCFData)
        guard bytesPerRow >= width * 4, srcLen >= bytesPerRow * height else { return nil }

        var out = Data(count: width * height * 4)
        out.withUnsafeMutableBytes { dstBuf in
            guard let dstPtr = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            for y in 0..<height {
                let rowSrc = srcPtr.advanced(by: y * bytesPerRow)
                let rowDst = dstPtr.advanced(by: y * width * 4)
                for x in 0..<width {
                    let sIdx = x * 4
                    let r = rowSrc[sIdx]
                    let g = rowSrc[sIdx + 1]
                    let b = rowSrc[sIdx + 2]
                    if r >= 254 && g >= 254 && b >= 254 {
                        // Blown highlight -> red (premultiplied RGBA)
                        rowDst[sIdx] = 215
                        rowDst[sIdx + 1] = 38
                        rowDst[sIdx + 2] = 38
                        rowDst[sIdx + 3] = 215
                    } else if r <= 1 && g <= 1 && b <= 1 {
                        // Crushed shadow -> cyan-blue (premultiplied RGBA)
                        rowDst[sIdx] = 0
                        rowDst[sIdx + 1] = 148
                        rowDst[sIdx + 2] = 215
                        rowDst[sIdx + 3] = 215
                    }
                }
            }
        }

        guard let provider = CGDataProvider(data: out as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    public func scheduleRender() {
        guard let session = engineSession else { return }
        renderGeneration &+= 1
        let targetGen = renderGeneration
        let mode = viewMode
        let cropID = selectedCropID
        let space = previewColorSpace
        let stripAdj = selectedCropIndex.map { crops[$0].adjustments }
        let hrTarget = cropID.flatMap { highResCropSessions[$0] }
        let before = showBeforeComparison
        let clipping = showClippingOverlay

        renderQueue.async { [weak self] in
            if let rendered = Self.executeRender(
                session: session,
                mode: mode,
                cropID: cropID,
                hrTarget: hrTarget,
                stripAdj: stripAdj,
                colorSpace: space,
                showBefore: before
            ) {
                let overlay = clipping ? Self.buildClippingOverlay(from: rendered.image) : nil
                Task { @MainActor [weak self] in
                    guard let self, self.renderGeneration == targetGen else { return }
                    self.previewImage = rendered.image
                    self.clippingOverlayImage = overlay
                    self.histogram = rendered.histogram
                }
            }
        }
    }

    /// Synchronously awaits a fresh Layer 2 render (used by DemoRecorder).
    public func renderNow() async {
        guard let session = engineSession else { return }
        renderGeneration &+= 1
        let targetGen = renderGeneration
        let mode = viewMode
        let cropID = selectedCropID
        let space = previewColorSpace
        let stripAdj = selectedCropIndex.map { crops[$0].adjustments }
        let hrTarget = cropID.flatMap { highResCropSessions[$0] }
        let before = showBeforeComparison

        let rendered: (image: CGImage, histogram: HistogramData)? = await withCheckedContinuation { cont in
            renderQueue.async {
                let result = Self.executeRender(
                    session: session,
                    mode: mode,
                    cropID: cropID,
                    hrTarget: hrTarget,
                    stripAdj: stripAdj,
                    colorSpace: space,
                    showBefore: before
                )
                cont.resume(returning: result)
            }
        }
        if let rendered, self.renderGeneration == targetGen {
            self.previewImage = rendered.image
            self.histogram = rendered.histogram
        }
    }

    // MARK: - Batch 16-bit TIFF Export (Delegated to Layer 2 Rust Full-Res Pipeline)

    public func chooseExportDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            exportDirectory = url.path
        }
    }

    public var canSaveArchive: Bool {
        engineSession != nil
    }

    private func buildCurrentSidecarCrops(forSingleHighResCrop crop: CropBoxModel? = nil) -> [SidecarCrop] {
        if let crop {
            return [
                SidecarCrop(
                    label: crop.label,
                    x: 0.0,
                    y: 0.0,
                    width: 1.0,
                    height: 1.0,
                    rotationQuarterTurns: crop.rotationQuarterTurns,
                    straightenDegrees: crop.straightenDegrees,
                    flipHorizontal: crop.flipHorizontal,
                    adjustments: crop.adjustments,
                    spotHeals: crop.spotHeals
                )
            ]
        }
        return crops.map { c in
            SidecarCrop(
                label: c.label,
                x: c.x,
                y: c.y,
                width: c.width,
                height: c.height,
                rotationQuarterTurns: c.rotationQuarterTurns,
                straightenDegrees: c.straightenDegrees,
                flipHorizontal: c.flipHorizontal,
                adjustments: c.adjustments,
                spotHeals: c.spotHeals
            )
        }
    }

    /// Saves or updates the raw 16-bit linear `.raw.tif` and `.filmscan.json` sidecar without exporting
    /// finished display/print files. If an archive is already active, updates `.filmscan.json` in place
    /// without duplicating `.raw.tif`.
    public func saveArchive() {
        guard let baseSession = engineSession else { return }

        let selectedCrop = selectedCropIndex.map { crops[$0] }
        let hrPair = selectedCrop.flatMap { crop -> (UInt32, FilmEngineSession, HighResCropMeta, CropBoxModel)? in
            guard let hr = highResCropSessions[crop.id], let meta = highResCropMeta[crop.id] else {
                return nil
            }
            return (crop.id, hr.session, meta, crop)
        }

        let targetSession: FilmEngineSession
        let existingRawURL: URL?
        let existingSidecarURL: URL?
        let dpi: Double
        let scannerName: String
        let isPreInv: Bool
        let areaMM: ScanRegionMM?
        let sidecarCrops: [SidecarCrop]
        let frameIndexForName: Int

        if let (_, hrSession, meta, crop) = hrPair {
            targetSession = hrSession
            existingRawURL = meta.rawTIFFURL
            existingSidecarURL = meta.sidecarURL
            dpi = meta.dpi
            scannerName = meta.scannerName
            isPreInv = meta.isPreInverted
            areaMM = meta.areaMM
            sidecarCrops = buildCurrentSidecarCrops(forSingleHighResCrop: crop)
            frameIndexForName = (selectedCropIndex ?? 0) + 1
        } else {
            targetSession = baseSession
            existingRawURL = activeRawTIFFURL
            existingSidecarURL = activeArchiveURL
            dpi = currentRawDPI
            scannerName = currentRawScannerName
            isPreInv = currentIsPreInverted
            areaMM = lastScannedAreaMM
            sidecarCrops = buildCurrentSidecarCrops()
            frameIndexForName = 1
        }

        let rawURL: URL
        let sidecarURL: URL
        if let eRaw = existingRawURL, let eSidecar = existingSidecarURL {
            rawURL = eRaw
            sidecarURL = eSidecar
        } else {
            let df = DateFormatter()
            df.dateFormat = "yyyy-MM-dd"
            let expanded = FilmEngineSession.previewFilename(
                template: namingTemplate,
                frameNumber: frameIndexForName,
                roll: exportRoll,
                stock: exportStock,
                scanner: scannerName,
                date: df.string(from: Date())
            )
            let stem = FilmScanSidecar.baseStem(for: URL(fileURLWithPath: expanded))
            let rawDir = URL(fileURLWithPath: exportDirectory).appendingPathComponent("Raw", isDirectory: true)
            rawURL = rawDir.appendingPathComponent(stem + FilmScanSidecar.rawTiffSuffix)
            sidecarURL = rawDir.appendingPathComponent(stem + FilmScanSidecar.sidecarSuffix)
        }

        let sidecar = FilmScanSidecar(
            rawFilename: rawURL.lastPathComponent,
            scannerName: scannerName,
            dpi: dpi,
            isPreInverted: isPreInv,
            scannedAreaMM: areaMM.map { SidecarRegionMM(x: $0.x, y: $0.y, width: $0.width, height: $0.height) },
            filmType: filmType,
            stockPreset: stockPreset,
            stripFilmBase: stripFilmBase,
            crops: sidecarCrops,
            exportRoll: exportRoll,
            exportStock: exportStock,
            namingTemplate: namingTemplate
        )

        let needsRawWrite = !FileManager.default.fileExists(atPath: rawURL.path)
        let hrCropIDToUpdate = hrPair?.0
        statusMessage = needsRawWrite
            ? "Archiving raw 16-bit TIFF + adjustments…"
            : "Updating \(sidecarURL.lastPathComponent)…"

        renderQueue.async {
            do {
                if needsRawWrite {
                    try targetSession.saveRawTIFF(to: rawURL, compression: .lzw)
                }
                try sidecar.write(to: sidecarURL)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let cid = hrCropIDToUpdate, var meta = self.highResCropMeta[cid] {
                        meta.rawTIFFURL = rawURL
                        meta.sidecarURL = sidecarURL
                        self.highResCropMeta[cid] = meta
                    } else {
                        self.activeRawTIFFURL = rawURL
                        self.activeArchiveURL = sidecarURL
                    }
                    self.setStatus(needsRawWrite
                        ? "Saved archive \(rawURL.lastPathComponent) + \(sidecarURL.lastPathComponent)"
                        : "Updated \(sidecarURL.lastPathComponent) in place")
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.setStatus("Save archive failed: \(error.localizedDescription)", isError: true)
                }
            }
        }
    }

    public func runBatchExport() {
        guard let session = engineSession else { return }
        isExporting = true
        let format = exportFormat
        setStatus("Batch exporting \(max(crops.count, 1)) frame(s) as \(format.rawValue)...")

        let scannerName = scanners.first(where: { $0.id == selectedScannerID })?.name ?? currentRawScannerName
        let shouldArchive = autoSaveRawArchive
        let existingRawURL = activeRawTIFFURL
        let existingSidecarURL = activeArchiveURL
        let totalCrops = crops.count
        let hrExports: [(index: Int, session: FilmEngineSession, meta: HighResCropMeta?, sidecar: FilmScanSidecar)] = crops.enumerated().compactMap { (i, crop) in
            guard let hr = highResCropSessions[crop.id] else { return nil }
            let meta = highResCropMeta[crop.id]
            let sc = FilmScanSidecar(
                rawFilename: meta?.rawTIFFURL?.lastPathComponent ?? "",
                scannerName: meta?.scannerName ?? currentRawScannerName,
                dpi: meta?.dpi ?? currentRawDPI,
                isPreInverted: meta?.isPreInverted ?? currentIsPreInverted,
                scannedAreaMM: (meta?.areaMM ?? lastScannedAreaMM).map {
                    SidecarRegionMM(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
                },
                filmType: filmType,
                stockPreset: stockPreset,
                stripFilmBase: stripFilmBase,
                crops: buildCurrentSidecarCrops(forSingleHighResCrop: crop),
                exportRoll: exportRoll,
                exportStock: exportStock,
                namingTemplate: namingTemplate
            )
            return (i, hr.session, meta, sc)
        }
        let allCropsHaveHighRes = totalCrops > 0 && hrExports.count == totalCrops
        let sidecarTemplate = FilmScanSidecar(
            rawFilename: existingRawURL?.lastPathComponent ?? "",
            scannerName: currentRawScannerName,
            dpi: currentRawDPI,
            isPreInverted: currentIsPreInverted,
            scannedAreaMM: lastScannedAreaMM.map {
                SidecarRegionMM(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            },
            filmType: filmType,
            stockPreset: stockPreset,
            stripFilmBase: stripFilmBase,
            crops: buildCurrentSidecarCrops(),
            exportRoll: exportRoll,
            exportStock: exportStock,
            namingTemplate: namingTemplate
        )
        let req = ExportRequest(
            outputDirectory: exportDirectory,
            namingTemplate: namingTemplate,
            colorSpace: exportColorSpace,
            compression: exportCompression,
            roll: exportRoll,
            stock: exportStock,
            scanner: scannerName
        )

        renderQueue.async {
            do {
                var rawFiles: [ExportedFrameInfo] = allCropsHaveHighRes ? [] : (try session.batchExport(request: req))
                var hrRawFiles: [(index: Int, file: ExportedFrameInfo, session: FilmEngineSession, sidecar: FilmScanSidecar)] = []

                for entry in hrExports {
                    let frameNum = entry.index + 1
                    let frameTmpl = req.namingTemplate
                        .replacingOccurrences(of: "{frame:04}", with: String(format: "%04d", frameNum))
                        .replacingOccurrences(of: "{frame:03}", with: String(format: "%03d", frameNum))
                        .replacingOccurrences(of: "{frame:02}", with: String(format: "%02d", frameNum))
                        .replacingOccurrences(of: "{frame}", with: "\(frameNum)")
                    let frameReq = ExportRequest(
                        outputDirectory: req.outputDirectory,
                        namingTemplate: frameTmpl,
                        colorSpace: req.colorSpace,
                        compression: req.compression,
                        roll: req.roll,
                        stock: req.stock,
                        scanner: req.scanner
                    )
                    let exported = try entry.session.batchExport(request: frameReq)
                    if let first = exported.first {
                        hrRawFiles.append((entry.index, first, entry.session, entry.sidecar))
                        if allCropsHaveHighRes {
                            rawFiles.append(first)
                        } else if entry.index < rawFiles.count {
                            rawFiles[entry.index] = first
                        } else {
                            rawFiles.append(first)
                        }
                    }
                }

                let files = Self.finalizeExportFiles(rawFiles, format: format)

                var archivedPair: (URL, URL)? = nil
                if shouldArchive {
                    if !hrRawFiles.isEmpty && allCropsHaveHighRes {
                        let rawDir = URL(fileURLWithPath: req.outputDirectory)
                            .appendingPathComponent("Raw", isDirectory: true)
                        for entry in hrRawFiles {
                            let stem = FilmScanSidecar.baseStem(for: URL(fileURLWithPath: entry.file.path))
                            let rawURL = rawDir.appendingPathComponent(stem + FilmScanSidecar.rawTiffSuffix)
                            let sidecarURL = rawDir.appendingPathComponent(stem + FilmScanSidecar.sidecarSuffix)
                            if !FileManager.default.fileExists(atPath: rawURL.path) {
                                try entry.session.saveRawTIFF(to: rawURL, compression: .lzw)
                            }
                            var sc = entry.sidecar
                            sc.rawFilename = rawURL.lastPathComponent
                            sc.updatedAt = Date()
                            try sc.write(to: sidecarURL)
                            archivedPair = (rawURL, sidecarURL)
                        }
                    } else {
                        let rawURL: URL
                        let sidecarURL: URL
                        if let eRaw = existingRawURL, let eSidecar = existingSidecarURL {
                            rawURL = eRaw
                            sidecarURL = eSidecar
                        } else {
                            let firstPath = rawFiles.first?.path ?? "scan.tif"
                            let stem = FilmScanSidecar.baseStem(for: URL(fileURLWithPath: firstPath))
                            let rawDir = URL(fileURLWithPath: req.outputDirectory)
                                .appendingPathComponent("Raw", isDirectory: true)
                            rawURL = rawDir.appendingPathComponent(stem + FilmScanSidecar.rawTiffSuffix)
                            sidecarURL = rawDir.appendingPathComponent(stem + FilmScanSidecar.sidecarSuffix)
                        }
                        if !FileManager.default.fileExists(atPath: rawURL.path) {
                            try session.saveRawTIFF(to: rawURL, compression: .lzw)
                        }
                        var sc = sidecarTemplate
                        sc.rawFilename = rawURL.lastPathComponent
                        sc.updatedAt = Date()
                        try sc.write(to: sidecarURL)
                        archivedPair = (rawURL, sidecarURL)
                    }
                }

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let (rawURL, sidecarURL) = archivedPair {
                        self.activeRawTIFFURL = rawURL
                        self.activeArchiveURL = sidecarURL
                    }
                    self.lastExportedFiles = files
                    self.isExporting = false
                    let archiveNote = archivedPair != nil ? " (+ Raw archive)" : ""
                    self.setStatus("Exported \(files.count) \(format.rawValue) file(s)\(archiveNote) to \(req.outputDirectory)")
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.isExporting = false
                    self?.setStatus("Export failed: \(error.localizedDescription)", isError: true)
                }
            }
        }
    }

    nonisolated private static func finalizeExportFiles(
        _ tiffFiles: [ExportedFrameInfo],
        format: ExportFormat
    ) -> [ExportedFrameInfo] {
        guard format != .tiff16 else { return tiffFiles }
        var out: [ExportedFrameInfo] = []
        let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        for item in tiffFiles {
            if format == .tiffAndJpeg {
                out.append(item)
            }
            let tifURL = URL(fileURLWithPath: item.path)
            let jpgURL = tifURL.deletingPathExtension().appendingPathExtension("jpg")
            if let src = CGImageSourceCreateWithURL(tifURL as CFURL, nil),
               let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil),
               let ctx = CGContext(
                   data: nil,
                   width: cgImage.width,
                   height: cgImage.height,
                   bitsPerComponent: 8,
                   bytesPerRow: 0,
                   space: srgbSpace,
                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
               ),
               let dest = CGImageDestinationCreateWithURL(jpgURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            {
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
                if let converted = ctx.makeImage() {
                    let props: [CFString: Any] = [
                        kCGImageDestinationLossyCompressionQuality: 0.92
                    ]
                    CGImageDestinationAddImage(dest, converted, props as CFDictionary)
                    if CGImageDestinationFinalize(dest) {
                        out.append(ExportedFrameInfo(
                            path: jpgURL.path,
                            width: item.width,
                            height: item.height
                        ))
                        if format == .jpeg {
                            try? FileManager.default.removeItem(at: tifURL)
                        }
                    } else if format == .jpeg {
                        out.append(item)
                    }
                } else if format == .jpeg {
                    out.append(item)
                }
            } else if format == .jpeg {
                out.append(item)
            }
        }
        return out
    }
}
