import FilmEngineBridge
import SwiftUI

/// Right-hand Inspector (Layer 3: display & parameter bindings only; all math runs in Rust).
public struct InspectorView: View {
    @ObservedObject var viewModel: ScannerViewModel
    @FocusState private var focusedSlider: String?
    @State private var showCropBounds: Bool = false

    private var visibleSliderOrder: [String] {
        var ids = [
            "exposure", "contrast", "warmth", "tint",
            "blackPt", "gamma", "whitePt",
            "chromaDenoise", "lumaDenoise",
        ]
        if viewModel.currentAdjustments.autoDustEnabled {
            ids.append("dustSens")
        }
        if showCropBounds && viewModel.selectedCropIndex != nil {
            ids.append(contentsOf: ["cropLeft", "cropTop", "cropWidth", "cropHeight"])
        }
        return ids
    }

    public init(viewModel: ScannerViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("", selection: $viewModel.inspectorTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)

            if viewModel.inspectorTab == .adjust {
                histogramSection
                frameActionsBar
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if viewModel.inspectorTab == .adjust {
                        if viewModel.filmType != .e6Positive {
                            filmBaseSection
                            Divider()
                        }
                        toneAndColorSection
                        Divider()
                        perChannelLevelsSection
                        Divider()
                        dustAndHealSection
                        Divider()
                        cropBoundsSection
                    } else {
                        batchExportSection
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .padding(12)
        .frame(minWidth: 290, idealWidth: 315, maxWidth: 360)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Histogram

    private var histogramClipping: (shadows: Bool, highlights: Bool) {
        let luma = viewModel.histogram.luma
        guard luma.count == 256 else { return (false, false) }
        let total = luma.reduce(UInt64(0)) { $0 + UInt64($1) }
        guard total > 0 else { return (false, false) }
        return (
            shadows: UInt64(luma[0]) * 100 > total,
            highlights: UInt64(luma[255]) * 100 > total
        )
    }

    private var histogramSection: some View {
        let clipping = histogramClipping
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Histogram")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $viewModel.previewColorSpace) {
                    ForEach(OutputColorSpace.allCases) { cs in
                        Text(cs.displayName).tag(cs)
                    }
                }
                .labelsHidden()
                .controlSize(.mini)
                .frame(width: 130)
            }

            ZStack(alignment: .top) {
                HistogramPlotView(histogram: viewModel.histogram)
                    .frame(height: 82)
                    .background(Color(white: 0.08))
                    .cornerRadius(6)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.primary.opacity(0.14), lineWidth: 1)
                    )

                HStack {
                    Button {
                        viewModel.showClippingOverlay.toggle()
                    } label: {
                        Circle()
                            .fill(clipping.shadows ? Color.cyan : Color.white.opacity(0.20))
                            .frame(width: 7, height: 7)
                            .overlay(
                                Circle()
                                    .stroke(viewModel.showClippingOverlay ? Color.white : Color.clear, lineWidth: 1.2)
                            )
                            .padding(5)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(
                        clipping.shadows
                            ? "Shadows clipping (>1% pure black) — lower Master Black Pt or raise Master Gamma. Click to toggle Clipping Overlay (⌘J)."
                            : "Shadows unclipped — click to toggle Clipping Overlay (⌘J)."
                    )

                    Spacer()

                    Button {
                        viewModel.showClippingOverlay.toggle()
                    } label: {
                        Circle()
                            .fill(clipping.highlights ? Color.orange : Color.white.opacity(0.20))
                            .frame(width: 7, height: 7)
                            .overlay(
                                Circle()
                                    .stroke(viewModel.showClippingOverlay ? Color.white : Color.clear, lineWidth: 1.2)
                            )
                            .padding(5)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(
                        clipping.highlights
                            ? "Highlights clipping (>1% pure white) — lower Exposure or raise Master White Pt. Click to toggle Clipping Overlay (⌘J)."
                            : "Highlights unclipped — click to toggle Clipping Overlay (⌘J)."
                    )
                }
            }
        }
    }

    // MARK: - Frame-Wide Adjustment Actions

    private var frameActionsBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    viewModel.autoCalibrateSelectedCrop()
                } label: {
                    Label("Auto", systemImage: "wand.and.stars")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.small)
                .help("Auto-calibrate film base, exposure, and per-channel R/G/B levels for this frame")

                if viewModel.crops.count > 1 {
                    Button("Apply All") {
                        viewModel.applyAdjustmentsToAllCrops()
                    }
                    .controlSize(.small)
                    .help("Copy all adjustments from this frame to every frame on the strip")
                }

                Button("Reset All") {
                    viewModel.resetCurrentAdjustments()
                }
                .controlSize(.small)
                .help("Reset all adjustments on this frame to defaults")
            }

            if let summary = viewModel.lastAutoSummary {
                Text(summary)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
            }
        }
        .disabled(viewModel.selectedCropID == nil)
    }

    // MARK: - Film Base (Orange Mask)

    private var filmBaseSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(viewModel.filmType == .c41ColorNegative ? "Film Base (C-41 Orange Mask)" : "Film Base")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                let isPickingBase = viewModel.activeTool == .eyedropper
                Button {
                    viewModel.activeTool = isPickingBase ? .crop : .eyedropper
                } label: {
                    Label(isPickingBase ? "Picking…" : "Pick Base", systemImage: "eyedropper")
                }
                .buttonStyle(.bordered)
                .tint(isPickingBase ? .accentColor : nil)
                .controlSize(.mini)
                .help("Sample unexposed film border to neutralize the film base (⌃4)")
            }

            let base = viewModel.currentAdjustments.filmBaseOverride ?? viewModel.stripFilmBase
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(red: Double(base.r), green: Double(base.g), blue: Double(base.b)))
                    .frame(width: 34, height: 26)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.25), lineWidth: 1))

                VStack(alignment: .leading, spacing: 2) {
                    Text(String(format: "R %.3f   G %.3f   B %.3f", base.r, base.g, base.b))
                        .font(.caption.monospaced())
                    Text(viewModel.currentAdjustments.filmBaseOverride != nil ? "Per-frame override active" : "Strip-wide rebate sample")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if viewModel.currentAdjustments.filmBaseOverride != nil {
                    Button("Use Strip") {
                        var adj = viewModel.currentAdjustments
                        adj.filmBaseOverride = nil
                        viewModel.currentAdjustments = adj
                    }
                    .controlSize(.mini)
                }
            }
        }
    }

    // MARK: - Exposure & Color Balance

    private var toneAndColorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Exposure & Color")
                .font(.caption.bold())
                .foregroundStyle(.secondary)

            labeledSlider(
                id: "exposure",
                title: "Exposure",
                value: Binding(
                    get: { viewModel.currentAdjustments.exposureEV },
                    set: { var a = viewModel.currentAdjustments; a.exposureEV = $0; viewModel.currentAdjustments = a }
                ),
                range: -3.0...3.0,
                format: "%+.2f EV",
                defaultValue: 0.0
            )

            labeledSlider(
                id: "contrast",
                title: "Contrast",
                value: Binding(
                    get: { viewModel.currentAdjustments.contrast },
                    set: { var a = viewModel.currentAdjustments; a.contrast = $0; viewModel.currentAdjustments = a }
                ),
                range: 0.5...1.8,
                format: "%.2f",
                defaultValue: 1.0
            )

            labeledSlider(
                id: "warmth",
                title: "Warmth",
                value: Binding(
                    get: { viewModel.currentAdjustments.warmth },
                    set: { var a = viewModel.currentAdjustments; a.warmth = $0; viewModel.currentAdjustments = a }
                ),
                range: -1.0...1.0,
                format: "%+.2f",
                defaultValue: 0.0
            )

            labeledSlider(
                id: "tint",
                title: "Tint",
                value: Binding(
                    get: { viewModel.currentAdjustments.tint },
                    set: { var a = viewModel.currentAdjustments; a.tint = $0; viewModel.currentAdjustments = a }
                ),
                range: -1.0...1.0,
                format: "%+.2f",
                defaultValue: 0.0
            )
        }
        .disabled(viewModel.selectedCropID == nil)
    }

    // MARK: - Per-Channel Levels

    private var activeLevelsTint: Color? {
        switch viewModel.levelsChannel {
        case .master: return nil
        case .red: return .red
        case .green: return .green
        case .blue: return .blue
        }
    }

    private var perChannelLevelsSection: some View {
        let chBinding = currentLevelsBinding()
        let isChannelModified = chBinding.wrappedValue != ChannelLevels()
        let channelTint = activeLevelsTint

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Per-Channel Levels")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Reset") {
                    viewModel.resetCurrentLevelsChannel()
                }
                .controlSize(.mini)
                .disabled(!isChannelModified)
                .help("Reset only the selected channel's levels")
            }

            Picker("Channel", selection: $viewModel.levelsChannel) {
                ForEach(LevelsChannelTab.allCases) { tab in
                    Text(channelTabLabel(tab)).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)

            labeledSlider(
                id: "blackPt",
                title: "Black Pt",
                value: Binding(
                    get: { chBinding.wrappedValue.blackPoint },
                    set: { var lv = chBinding.wrappedValue; lv.blackPoint = min($0, lv.whitePoint - 0.02); chBinding.wrappedValue = lv }
                ),
                range: 0.0...0.6,
                format: "%.3f",
                defaultValue: 0.0,
                tintColor: channelTint
            )

            labeledSlider(
                id: "gamma",
                title: "Gamma",
                value: Binding(
                    get: { chBinding.wrappedValue.gamma },
                    set: { var lv = chBinding.wrappedValue; lv.gamma = $0; chBinding.wrappedValue = lv }
                ),
                range: 0.3...2.5,
                format: "%.2f",
                defaultValue: 1.0,
                tintColor: channelTint
            )

            labeledSlider(
                id: "whitePt",
                title: "White Pt",
                value: Binding(
                    get: { chBinding.wrappedValue.whitePoint },
                    set: { var lv = chBinding.wrappedValue; lv.whitePoint = max($0, lv.blackPoint + 0.02); chBinding.wrappedValue = lv }
                ),
                range: 0.05...1.0,
                format: "%.3f",
                defaultValue: 1.0,
                tintColor: channelTint
            )
        }
        .disabled(viewModel.selectedCropID == nil)
    }

    // MARK: - Dust, Scratch & Noise Reduction

    private var dustAndHealSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Noise & Dust Healing")
                .font(.caption.bold())
                .foregroundStyle(.secondary)

            labeledSlider(
                id: "chromaDenoise",
                title: "Chroma Denoise",
                value: Binding(
                    get: { viewModel.currentAdjustments.chromaDenoise },
                    set: { var a = viewModel.currentAdjustments; a.chromaDenoise = $0; viewModel.currentAdjustments = a }
                ),
                range: 0.0...1.0,
                format: "%.2f",
                defaultValue: 0.0
            )

            labeledSlider(
                id: "lumaDenoise",
                title: "Luma Denoise",
                value: Binding(
                    get: { viewModel.currentAdjustments.lumaDenoise },
                    set: { var a = viewModel.currentAdjustments; a.lumaDenoise = $0; viewModel.currentAdjustments = a }
                ),
                range: 0.0...1.0,
                format: "%.2f",
                defaultValue: 0.0
            )

            Toggle("Auto-Dust Pass", isOn: Binding(
                get: { viewModel.currentAdjustments.autoDustEnabled },
                set: { var a = viewModel.currentAdjustments; a.autoDustEnabled = $0; viewModel.currentAdjustments = a }
            ))
            .controlSize(.small)

            if viewModel.currentAdjustments.autoDustEnabled {
                labeledSlider(
                    id: "dustSens",
                    title: "Sensitivity",
                    value: Binding(
                        get: { viewModel.currentAdjustments.autoDustSensitivity },
                        set: { var a = viewModel.currentAdjustments; a.autoDustSensitivity = $0; viewModel.currentAdjustments = a }
                    ),
                    range: 0.0...1.0,
                    format: "%.2f",
                    defaultValue: 0.5
                )
            }

            let spotCount = viewModel.selectedCropIndex.map { viewModel.crops[$0].spotHealCount } ?? 0
            HStack {
                Text("Manual Spots: \(spotCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Undo") { viewModel.undoSpotHeal() }
                    .controlSize(.mini)
                    .disabled(spotCount == 0)
                Button("Clear") { viewModel.clearSpotHeals() }
                    .controlSize(.mini)
                    .disabled(spotCount == 0)
            }
        }
        .disabled(viewModel.selectedCropID == nil)
    }

    // MARK: - Crop Bounds (Works in both Full Strip & Focused Frame)

    private var cropBoundsSection: some View {
        DisclosureGroup(isExpanded: $showCropBounds) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Spacer()
                    Button("Full Frame") {
                        if let idx = viewModel.selectedCropIndex {
                            let cid = viewModel.crops[idx].id
                            viewModel.updateCropGeometry(id: cid, x: 0.0, y: 0.0, width: 1.0, height: 1.0)
                        }
                    }
                    .controlSize(.mini)
                }

                if let idx = viewModel.selectedCropIndex {
                    let c = viewModel.crops[idx]
                    labeledSlider(
                        id: "cropLeft",
                        title: "Left",
                        value: Binding(
                            get: { c.x },
                            set: { viewModel.updateCropGeometry(id: c.id, x: $0, y: c.y, width: min(c.width, 1.0 - $0), height: c.height) }
                        ),
                        range: 0.0...0.9,
                        format: "%.2f"
                    )
                    labeledSlider(
                        id: "cropTop",
                        title: "Top",
                        value: Binding(
                            get: { c.y },
                            set: { viewModel.updateCropGeometry(id: c.id, x: c.x, y: $0, width: c.width, height: min(c.height, 1.0 - $0)) }
                        ),
                        range: 0.0...0.9,
                        format: "%.2f"
                    )
                    labeledSlider(
                        id: "cropWidth",
                        title: "Width",
                        value: Binding(
                            get: { c.width },
                            set: { viewModel.updateCropGeometry(id: c.id, x: c.x, y: c.y, width: $0, height: c.height) }
                        ),
                        range: 0.05...1.0,
                        format: "%.2f"
                    )
                    labeledSlider(
                        id: "cropHeight",
                        title: "Height",
                        value: Binding(
                            get: { c.height },
                            set: { viewModel.updateCropGeometry(id: c.id, x: c.x, y: c.y, width: c.width, height: $0) }
                        ),
                        range: 0.05...1.0,
                        format: "%.2f"
                    )
                }
            }
            .padding(.top, 4)
        } label: {
            Text("Crop Frame Bounds")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
        }
        .disabled(viewModel.selectedCropID == nil)
    }

    // MARK: - Batch 16-bit TIFF Export

    private var batchExportSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Batch Export (16-bit TIFF)")
                .font(.caption.bold())
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Roll")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("Roll001", text: $viewModel.exportRoll)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Stock")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("Portra400", text: $viewModel.exportStock)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Template ({roll}, {frame:02}, {stock}, {scanner}, {date})")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("Template", text: $viewModel.namingTemplate)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                Text("Preview: \(viewModel.previewExportFilename)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Picker("Format", selection: $viewModel.exportFormat) {
                ForEach(ExportFormat.allCases) { fmt in
                    Text(fmt.rawValue).tag(fmt)
                }
            }
            .controlSize(.small)

            if viewModel.exportFormat != .jpeg {
                Picker("ICC Profile", selection: $viewModel.exportColorSpace) {
                    ForEach(OutputColorSpace.allCases) { cs in
                        Text(cs.displayName).tag(cs)
                    }
                }
                .controlSize(.small)

                Picker("Compression", selection: $viewModel.exportCompression) {
                    ForEach(TiffCompression.allCases) { comp in
                        Text(comp.displayName).tag(comp)
                    }
                }
                .controlSize(.small)
            } else {
                HStack {
                    Text("Color Space")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("sRGB (JPEG)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle("Save Raw + Adjustments (Raw/)", isOn: $viewModel.autoSaveRawArchive)
                .toggleStyle(.checkbox)
                .font(.caption)
                .help("Also archive the un-inverted 16-bit .raw.tif and .filmscan.json sidecar in Raw/ for future re-export")

            if let archiveURL = viewModel.activeArchiveURL {
                Text("Archive: \(archiveURL.lastPathComponent)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            HStack {
                Text(viewModel.exportDirectory)
                    .font(.caption2.monospaced())
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer()
                Button("Folder…") {
                    viewModel.chooseExportDirectory()
                }
                .controlSize(.mini)
            }

            Button {
                viewModel.runBatchExport()
            } label: {
                HStack {
                    if viewModel.isExporting {
                        ProgressView().controlSize(.small)
                    }
                    Text("Export \(max(viewModel.crops.count, 1)) Frame(s) as \(viewModel.exportFormat.rawValue)")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.isExporting || viewModel.previewImage == nil)

            if !viewModel.lastExportedFiles.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Exported Files")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            viewModel.revealExportDirectory()
                        } label: {
                            Label("Finder", systemImage: "folder")
                        }
                        .controlSize(.mini)
                        .help("Open export folder in Finder")
                    }
                    ForEach(viewModel.lastExportedFiles) { file in
                        Button {
                            viewModel.revealInFinder(path: file.path)
                        } label: {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .font(.caption2)
                                Text(URL(fileURLWithPath: file.path).lastPathComponent)
                                    .font(.caption2.monospaced())
                                    .lineLimit(1)
                                Spacer()
                                Text("\(file.width)×\(file.height)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Reveal \(URL(fileURLWithPath: file.path).lastPathComponent) in Finder")
                    }
                }
                .padding(.top, 4)
            }
        }
    }

    private func channelTabLabel(_ tab: LevelsChannelTab) -> String {
        let lv = viewModel.currentAdjustments.levels
        let def = ChannelLevels()
        let modified: Bool
        switch tab {
        case .master: modified = lv.master != def
        case .red: modified = lv.red != def
        case .green: modified = lv.green != def
        case .blue: modified = lv.blue != def
        }
        return modified ? "\(tab.rawValue)•" : tab.rawValue
    }

    private func currentLevelsBinding() -> Binding<ChannelLevels> {
        Binding(
            get: {
                let lv = viewModel.currentAdjustments.levels
                switch viewModel.levelsChannel {
                case .master: return lv.master
                case .red: return lv.red
                case .green: return lv.green
                case .blue: return lv.blue
                }
            },
            set: { newValue in
                var a = viewModel.currentAdjustments
                switch viewModel.levelsChannel {
                case .master: a.levels.master = newValue
                case .red: a.levels.red = newValue
                case .green: a.levels.green = newValue
                case .blue: a.levels.blue = newValue
                }
                viewModel.currentAdjustments = a
            }
        )
    }

    private func moveSliderFocus(from id: String, delta: Int) {
        let order = visibleSliderOrder
        guard let idx = order.firstIndex(of: id) else { return }
        let next = (idx + delta + order.count) % order.count
        focusedSlider = order[next]
    }

    private func labeledSlider(
        id: String,
        title: String,
        value: Binding<Float>,
        range: ClosedRange<Float>,
        format: String,
        defaultValue: Float? = nil,
        tintColor: Color? = nil
    ) -> some View {
        let isFocused = focusedSlider == id
        let isModified = defaultValue.map { abs(value.wrappedValue - $0) > 0.004 } ?? false
        let highlight = tintColor ?? Color.accentColor
        let fineStep = (range.upperBound - range.lowerBound) / 100.0
        let coarseStep = fineStep * 5.0

        return VStack(spacing: 2) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(isFocused ? highlight : .primary)
                if isModified {
                    Circle()
                        .fill(highlight)
                        .frame(width: 4.5, height: 4.5)
                }
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isFocused ? highlight : .secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                if let def = defaultValue {
                    value.wrappedValue = def
                }
            }
            .help(defaultValue != nil ? "Double-click to reset \(title); use ←/→ to nudge when focused" : "Use ←/→ to nudge when focused")
            Slider(value: value, in: range)
                .controlSize(.small)
                .tint(tintColor)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isFocused ? highlight.opacity(0.10) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(isFocused ? highlight.opacity(0.65) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .focusable()
        .focused($focusedSlider, equals: id)
        .focusEffectDisabled()
        .onTapGesture {
            focusedSlider = id
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
            let step = press.modifiers.contains(.shift) ? coarseStep : fineStep
            switch press.key {
            case .leftArrow:
                value.wrappedValue = max(range.lowerBound, value.wrappedValue - step)
                return .handled
            case .rightArrow:
                value.wrappedValue = min(range.upperBound, value.wrappedValue + step)
                return .handled
            case .upArrow:
                moveSliderFocus(from: id, delta: -1)
                return .handled
            case .downArrow:
                moveSliderFocus(from: id, delta: 1)
                return .handled
            default:
                return .ignored
            }
        }
    }
}

/// Renders the 256-bin R, G, B, and Luma histograms computed by Rust.
private struct HistogramPlotView: View {
    let histogram: HistogramData

    var body: some View {
        Canvas { ctx, size in
            // Subtle quarter-tone vertical guides (25%, 50%, 75%)
            var grid = Path()
            for frac in [0.25, 0.5, 0.75] as [CGFloat] {
                let x = size.width * frac
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
            }
            ctx.stroke(grid, with: .color(.white.opacity(0.08)), lineWidth: 0.75)

            // Ignore clipped bin 0 & bin 255 spikes (e.g. black plastic holder border)
            // when scaling Y-axis so the tonal distribution stays readable.
            let interiorMax = max(
                histogram.red[1..<255].max() ?? 0,
                max(
                    histogram.green[1..<255].max() ?? 0,
                    histogram.blue[1..<255].max() ?? 0
                )
            )
            let fullMax = max(
                histogram.red.max() ?? 1,
                max(histogram.green.max() ?? 1, histogram.blue.max() ?? 1)
            )
            let maxVal = max(1, interiorMax > 0 ? interiorMax : fullMax)
            drawChannel(ctx: ctx, size: size, bins: histogram.luma, maxVal: maxVal, color: .white.opacity(0.28))
            drawChannel(ctx: ctx, size: size, bins: histogram.red, maxVal: maxVal, color: .red.opacity(0.55))
            drawChannel(ctx: ctx, size: size, bins: histogram.green, maxVal: maxVal, color: .green.opacity(0.55))
            drawChannel(ctx: ctx, size: size, bins: histogram.blue, maxVal: maxVal, color: .blue.opacity(0.55))
        }
    }

    private func drawChannel(
        ctx: GraphicsContext,
        size: CGSize,
        bins: [UInt32],
        maxVal: UInt32,
        color: Color
    ) {
        guard bins.count == 256 else { return }
        var path = Path()
        path.move(to: CGPoint(x: 0, y: size.height))
        for i in 0..<256 {
            let x = CGFloat(i) / 255.0 * size.width
            let norm = CGFloat(bins[i]) / CGFloat(maxVal)
            let y = size.height - norm * size.height * 0.92
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: size.width, y: size.height))
        path.closeSubpath()
        ctx.fill(path, with: .color(color))
    }
}
