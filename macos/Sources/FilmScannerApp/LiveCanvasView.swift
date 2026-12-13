import AppKit
import CoreGraphics
import SwiftUI

/// Center interactive preview canvas (Layer 3: strictly display and input capture).
/// Renders the `CGImage` produced by Rust, supports smooth zoom/pan, and captures:
/// - Multi-crop box drawing, selection, dragging, and 4-corner resizing (for 120 strips)
/// - Eyedropper clicks to sample the film-base orange mask border
/// - Spot-heal brush clicks (with toolbar Undo + Cmd+Z) in Focused Frame mode
public struct LiveCanvasView: View {
    @ObservedObject var viewModel: ScannerViewModel

    @State private var zoomScale: CGFloat = 1.0
    @State private var oneToOneZoomScale: CGFloat = 2.0
    @GestureState private var pinchScale: CGFloat = 1.0

    @State private var hoverPointInImage: CGPoint? = nil
    @State private var lastTapTime: Date = .distantPast
    @State private var lastTapCropID: UInt32? = nil

    @State private var dragStartNorm: CGPoint?
    @State private var dragCurrentNorm: CGPoint?
    @State private var draggingCropID: UInt32?
    @State private var dragMode: CropDragMode = .none
    @State private var initialCropRect: CGRect = .zero

    private enum CropDragMode {
        case none
        case drawNew
        case move
        case resizeTL
        case resizeTR
        case resizeBL
        case resizeBR
    }

    public init(viewModel: ScannerViewModel) {
        self.viewModel = viewModel
    }

    private var effectiveZoom: CGFloat {
        max(0.5, min(8.0, zoomScale * pinchScale))
    }

    public var body: some View {
        VStack(spacing: 0) {
            canvasToolbar
            Divider()
            GeometryReader { geo in
                ZStack {
                    Color(white: 0.13)

                    if let cgImage = viewModel.previewImage {
                        let baseSize = fittedImageSize(
                            imageSize: CGSize(width: cgImage.width, height: cgImage.height),
                            containerSize: geo.size
                        )
                        let zoomedW = baseSize.width * effectiveZoom
                        let zoomedH = baseSize.height * effectiveZoom
                        let zoomedSize = CGSize(width: zoomedW, height: zoomedH)

                        ScrollView([.horizontal, .vertical], showsIndicators: effectiveZoom > 1.01) {
                            ZStack {
                                Image(decorative: cgImage, scale: 1.0)
                                    .resizable()
                                    .interpolation(effectiveZoom > 2.0 ? .none : .high)
                                    .frame(width: zoomedW, height: zoomedH)
                                    .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
                                    .overlay {
                                        // All overlays & gestures live inside the Image's exact bounds
                                        ZStack {
                                            if viewModel.showClippingOverlay, let clipImg = viewModel.clippingOverlayImage {
                                                Image(decorative: clipImg, scale: 1.0)
                                                    .resizable()
                                                    .interpolation(.none)
                                                    .frame(width: zoomedW, height: zoomedH)
                                                    .allowsHitTesting(false)
                                            }

                                            if viewModel.viewMode == .fullStrip {
                                                let imageRect = CGRect(origin: .zero, size: zoomedSize)
                                                ForEach(viewModel.crops) { crop in
                                                    cropOverlay(crop: crop, imageRect: imageRect)
                                                }
                                                if dragMode == .drawNew, let rect = draftNormRect {
                                                    let pxRect = denormalize(rect, in: imageRect)
                                                    Rectangle()
                                                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                                                        .background(Color.accentColor.opacity(0.12))
                                                        .frame(width: pxRect.width, height: pxRect.height)
                                                        .position(x: pxRect.midX, y: pxRect.midY)
                                                }
                                            } else if viewModel.activeTool == .spotHeal, let idx = viewModel.selectedCropIndex {
                                                // Show subtle indicator rings at placed spot-heal locations
                                                let longest = max(zoomedW, zoomedH)
                                                ForEach(viewModel.crops[idx].spotHeals) { op in
                                                    let d = max(6.0, CGFloat(op.radius) * longest * 2.0)
                                                    Circle()
                                                        .stroke(Color.green.opacity(0.65), style: StrokeStyle(lineWidth: 1.2, dash: [3, 3]))
                                                        .frame(width: d, height: d)
                                                        .position(
                                                            x: CGFloat(op.x) * zoomedW,
                                                            y: CGFloat(op.y) * zoomedH
                                                        )
                                                        .allowsHitTesting(false)
                                                }
                                                if let pt = hoverPointInImage {
                                                    let d = max(8.0, CGFloat(viewModel.healBrushRadius) * longest * 2.0)
                                                    Circle()
                                                        .stroke(Color.white.opacity(0.9), lineWidth: 1.5)
                                                        .background(Circle().stroke(Color.black.opacity(0.55), lineWidth: 3.0))
                                                        .frame(width: d, height: d)
                                                        .position(x: pt.x, y: pt.y)
                                                        .allowsHitTesting(false)
                                                }
                                            }

                                            Color.clear
                                                .contentShape(Rectangle())
                                                .gesture(canvasGesture(imageSize: zoomedSize))
                                                .onContinuousHover { phase in
                                                    switch phase {
                                                    case .active(let location):
                                                        if viewModel.activeTool == .spotHeal && viewModel.viewMode == .focusedFrame {
                                                            hoverPointInImage = location
                                                        } else if hoverPointInImage != nil {
                                                            hoverPointInImage = nil
                                                        }
                                                        updateHoverCursor(active: true)
                                                    case .ended:
                                                        if hoverPointInImage != nil {
                                                            hoverPointInImage = nil
                                                        }
                                                        updateHoverCursor(active: false)
                                                    }
                                                }
                                        }
                                    }
                                    .onAppear {
                                        oneToOneZoomScale = max(1.0, min(8.0, CGFloat(cgImage.width) / max(baseSize.width, 1)))
                                    }
                                    .onChange(of: geo.size) { _, newGeo in
                                        let bs = fittedImageSize(
                                            imageSize: CGSize(width: cgImage.width, height: cgImage.height),
                                            containerSize: newGeo
                                        )
                                        oneToOneZoomScale = max(1.0, min(8.0, CGFloat(cgImage.width) / max(bs.width, 1)))
                                    }
                            }
                            .frame(
                                minWidth: geo.size.width,
                                minHeight: geo.size.height
                            )
                        }
                        .gesture(
                            MagnifyGesture()
                                .updating($pinchScale) { value, state, _ in
                                    state = value.magnification
                                }
                                .onEnded { value in
                                    zoomScale = max(0.5, min(8.0, zoomScale * value.magnification))
                                }
                        )
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "film")
                                .font(.system(size: 40))
                                .foregroundStyle(.white.opacity(0.45))
                            Text("No Scan Loaded")
                                .font(.headline)
                                .foregroundStyle(.white.opacity(0.9))
                            Text("Drop a 16-bit TIFF or .filmscan.json here, or start a scan.")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.55))
                            HStack(spacing: 10) {
                                if !viewModel.selectedScannerID.isEmpty {
                                    Button {
                                        Task {
                                            if viewModel.isSingleFrameScanner {
                                                await viewModel.performScan()
                                            } else {
                                                await viewModel.performPrescan()
                                            }
                                        }
                                    } label: {
                                        Label(
                                            viewModel.isSingleFrameScanner ? "Scan Frame" : "Prescan Strip",
                                            systemImage: viewModel.isSingleFrameScanner ? "scanner" : "viewfinder"
                                        )
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.regular)
                                    .disabled(viewModel.isScanning)
                                }

                                Button {
                                    viewModel.openLocalTIFF()
                                } label: {
                                    Label("Open Scan…", systemImage: "doc.badge.plus")
                                }
                                .controlSize(.regular)
                            }
                            .padding(.top, 4)
                        }
                    }

                    if (viewModel.showBeforeComparison || viewModel.showClippingOverlay) && viewModel.previewImage != nil {
                        VStack(spacing: 6) {
                            HStack(spacing: 8) {
                                if viewModel.showBeforeComparison {
                                    Text("BEFORE (Original)")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .background(Color.orange.opacity(0.85), in: Capsule())
                                }
                                if viewModel.showClippingOverlay {
                                    HStack(spacing: 6) {
                                        Circle().fill(Color.cyan).frame(width: 6, height: 6)
                                        Text("Shadows")
                                        Circle().fill(Color.red).frame(width: 6, height: 6)
                                        Text("Highlights")
                                    }
                                    .font(.caption2.bold())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Color.black.opacity(0.75), in: Capsule())
                                    .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                                }
                            }
                            .padding(.top, 10)
                            Spacer()
                        }
                        .allowsHitTesting(false)
                    }

                    if viewModel.isScanning {
                        VStack(spacing: 12) {
                            ProgressView()
                                .scaleEffect(1.1)
                            Text(viewModel.scanProgress > 0.01
                                 ? "Scanning 16-bit Linear Raw (\(Int(viewModel.scanProgress * 100))%)…"
                                 : "Calibrating & Warming Scanner Lamp…")
                                .font(.headline)
                            if viewModel.scanProgress > 0.01 {
                                ProgressView(value: viewModel.scanProgress)
                                    .frame(width: 240)
                            }
                            Text("The image will appear automatically once all 16-bit scanlines are acquired.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Cancel Scan", role: .cancel) {
                                viewModel.cancelScan()
                            }
                            .controlSize(.small)
                        }
                        .padding(24)
                        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color.white.opacity(0.15), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.4), radius: 16)
                    }

                    if let caption = viewModel.demoCaption {
                        VStack {
                            Spacer()
                            Text(caption)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(.black.opacity(0.78), in: Capsule())
                                .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                                .padding(.bottom, 16)
                        }
                        .allowsHitTesting(false)
                    } else if viewModel.previewImage != nil && !viewModel.isScanning {
                        floatingToolHUD
                    }
                }
            }
            Divider()
            statusBar
        }
    }

    @ViewBuilder
    private var floatingToolHUD: some View {
        let showCropHUD = viewModel.activeTool == .crop && (viewModel.viewMode == .fullStrip || viewModel.selectedCropID != nil)
        let showSpotHUD = viewModel.activeTool == .spotHeal
        let showBaseHUD = viewModel.activeTool == .eyedropper

        if showCropHUD || showSpotHUD || showBaseHUD {
            VStack {
                Spacer()
                HStack(spacing: 8) {
                    if showBaseHUD {
                        Image(systemName: "eyedropper")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                        Text(viewModel.viewMode == .fullStrip
                             ? "Click unexposed film border to sample strip base"
                             : "Click film border to override this frame's base")
                            .font(.caption)
                        Divider().frame(height: 14)
                        Button("Cancel") {
                            viewModel.activeTool = .crop
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    } else if viewModel.activeTool == .crop && viewModel.viewMode == .fullStrip {
                        Picker("", selection: $viewModel.aspectPreset) {
                            ForEach(AspectRatioPreset.allCases) { preset in
                                Text(preset.rawValue).tag(preset)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 92)

                        if !viewModel.crops.isEmpty {
                            Divider().frame(height: 14)
                            Button {
                                viewModel.detectFrames()
                            } label: {
                                Label("Detect Frames", systemImage: "viewfinder.rectangular")
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .help("Automatically detect frames on the strip")
                        }
                    } else if viewModel.activeTool == .crop && viewModel.viewMode == .focusedFrame {
                        Button {
                            viewModel.viewMode = .fullStrip
                        } label: {
                            Label("Edit Crop on Strip", systemImage: "crop")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("Switch to Full Strip view to drag crop corners (⌘F)")
                    } else if viewModel.activeTool == .spotHeal {
                        let spotCount = viewModel.selectedCropIndex.map { viewModel.crops[$0].spotHealCount } ?? 0
                        Text("Brush")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $viewModel.healBrushRadius, in: 0.005...0.06)
                            .controlSize(.mini)
                            .frame(width: 84)
                        Divider().frame(height: 14)
                        Button {
                            viewModel.undoSpotHeal()
                        } label: {
                            Label("Undo", systemImage: "arrow.uturn.backward")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .disabled(spotCount == 0)
                        .keyboardShortcut("z", modifiers: .command)
                        .help("Undo last spot heal (⌘Z)")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThickMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                .padding(.bottom, 14)
            }
        }
    }

    private var canvasToolbar: some View {
        HStack(spacing: 8) {
            Button {
                viewModel.showSidebar.toggle()
            } label: {
                Image(systemName: "sidebar.left")
            }
            .controlSize(.small)
            .buttonStyle(.borderless)
            .foregroundStyle(viewModel.showSidebar ? .primary : .secondary)
            .help(viewModel.showSidebar ? "Hide Scanner Sidebar (⌘⌥S)" : "Show Scanner Sidebar (⌘⌥S)")

            Divider().frame(height: 16)

            Picker("", selection: $viewModel.viewMode) {
                ForEach(CanvasViewMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 170)

            Divider().frame(height: 16)

            let toolbarTools: [CanvasTool] = [.crop, .whiteBalance, .spotHeal]
            Picker("", selection: $viewModel.activeTool) {
                ForEach(Array(toolbarTools.enumerated()), id: \.element.id) { idx, tool in
                    Image(systemName: tool.systemImage)
                        .help("\(tool.rawValue) (⌃\(idx + 1))")
                        .tag(tool)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 112)

            Spacer(minLength: 4)

            // Before/After & Clipping overlay toggles
            HStack(spacing: 4) {
                Button {
                    viewModel.showBeforeComparison.toggle()
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                }
                .controlSize(.small)
                .tint(viewModel.showBeforeComparison ? .orange : nil)
                .buttonStyle(.bordered)
                .disabled(viewModel.previewImage == nil)
                .help("Toggle Before/After original comparison (⌘\\)")

                Button {
                    viewModel.showClippingOverlay.toggle()
                } label: {
                    Image(systemName: "triangle.lefthalf.filled")
                }
                .controlSize(.small)
                .tint(viewModel.showClippingOverlay ? .red : nil)
                .buttonStyle(.bordered)
                .disabled(viewModel.previewImage == nil)
                .help("Toggle Clipping Overlay — Blue: shadows, Red: highlights (⌘J)")
            }

            Divider().frame(height: 16)

            // Zoom controls
            HStack(spacing: 2) {
                Button {
                    zoomScale = max(0.5, zoomScale / 1.4)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .controlSize(.small)
                .keyboardShortcut("-", modifiers: .command)
                .help("Zoom Out (⌘-)")

                Button {
                    zoomScale = 1.0
                } label: {
                    Text(abs(zoomScale - 1.0) < 0.05 ? "Fit" : "\(Int((zoomScale * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .frame(minWidth: 34)
                }
                .controlSize(.small)
                .keyboardShortcut("0", modifiers: .command)
                .help("Reset Zoom to Fit (⌘0)")

                Button {
                    zoomScale = oneToOneZoomScale
                } label: {
                    Text("1:1")
                        .font(.caption2.monospacedDigit())
                }
                .controlSize(.small)
                .keyboardShortcut("1", modifiers: .command)
                .disabled(viewModel.previewImage == nil)
                .help("Zoom to 100% (1:1 pixels) (⌘1)")

                Button {
                    zoomScale = min(8.0, zoomScale * 1.4)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .controlSize(.small)
                .keyboardShortcut("=", modifiers: .command)
                .help("Zoom In (⌘+)")
            }

            Divider().frame(height: 16)

            HStack(spacing: 4) {
                Button {
                    viewModel.rotateSelectedCrop(clockwise: false)
                } label: {
                    Image(systemName: "rotate.left")
                }
                .controlSize(.small)
                .help("Rotate selected frame 90° CCW")
                .disabled(viewModel.selectedCropID == nil)

                Button {
                    viewModel.rotateSelectedCrop(clockwise: true)
                } label: {
                    Image(systemName: "rotate.right")
                }
                .controlSize(.small)
                .help("Rotate selected frame 90° CW")
                .disabled(viewModel.selectedCropID == nil)

                Button {
                    viewModel.toggleFlipHorizontalSelectedCrop()
                } label: {
                    Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                }
                .controlSize(.small)
                .help("Flip selected frame horizontally (mirror)")
                .disabled(viewModel.selectedCropID == nil)
            }

            Divider().frame(height: 16)

            Button {
                viewModel.showInspector.toggle()
            } label: {
                Image(systemName: "sidebar.right")
            }
            .controlSize(.small)
            .buttonStyle(.borderless)
            .foregroundStyle(viewModel.showInspector ? .primary : .secondary)
            .help(viewModel.showInspector ? "Hide Inspector (⌘⌥I)" : "Show Inspector (⌘⌥I)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.bar)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if viewModel.statusIsError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Text(viewModel.statusMessage)
                .font(.caption)
                .foregroundStyle(viewModel.statusIsError ? .red : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(viewModel.rawResolutionText)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Divider().frame(height: 12)
            HStack(spacing: 4) {
                Circle()
                    .fill(viewModel.previewImage != nil ? Color.green.opacity(0.85) : Color.secondary.opacity(0.4))
                    .frame(width: 6, height: 6)
                Text(viewModel.linearityAuditText)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.05), in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    @ViewBuilder
    private func cropOverlay(crop: CropBoxModel, imageRect: CGRect) -> some View {
        let isSelected = crop.id == viewModel.selectedCropID
        let normRect = CGRect(
            x: CGFloat(crop.x),
            y: CGFloat(crop.y),
            width: CGFloat(crop.width),
            height: CGFloat(crop.height)
        )
        let pxRect = denormalize(normRect, in: imageRect)

        ZStack(alignment: .topLeading) {
            Rectangle()
                .stroke(isSelected ? Color.accentColor : Color.yellow.opacity(0.85), lineWidth: isSelected ? 2.5 : 1.5)
                .background(isSelected ? Color.accentColor.opacity(0.08) : Color.clear)

            if isSelected && dragMode != .none && draggingCropID == crop.id {
                Path { p in
                    let w = pxRect.width
                    let h = pxRect.height
                    p.move(to: CGPoint(x: w / 3, y: 0))
                    p.addLine(to: CGPoint(x: w / 3, y: h))
                    p.move(to: CGPoint(x: 2 * w / 3, y: 0))
                    p.addLine(to: CGPoint(x: 2 * w / 3, y: h))
                    p.move(to: CGPoint(x: 0, y: h / 3))
                    p.addLine(to: CGPoint(x: w, y: h / 3))
                    p.move(to: CGPoint(x: 0, y: 2 * h / 3))
                    p.addLine(to: CGPoint(x: w, y: 2 * h / 3))
                }
                .stroke(Color.white.opacity(0.45), lineWidth: 0.75)
            }

            let badgeText = viewModel.highResDPI(for: crop.id).map { "\(crop.label) · \($0)" } ?? crop.label
            Text(badgeText)
                .font(.caption2.bold())
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(isSelected ? Color.accentColor : Color.black.opacity(0.7))
                .foregroundStyle(.white)
                .cornerRadius(3)
                .offset(x: 4, y: 4)

            if isSelected {
                let corners: [(CGFloat, CGFloat)] = [
                    (0, 0),
                    (pxRect.width, 0),
                    (0, pxRect.height),
                    (pxRect.width, pxRect.height),
                ]
                ForEach(0..<4, id: \.self) { idx in
                    Circle()
                        .fill(Color.accentColor)
                        .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                        .frame(width: 11, height: 11)
                        .position(x: corners[idx].0, y: corners[idx].1)
                }
            }
        }
        .frame(width: pxRect.width, height: pxRect.height)
        .position(x: pxRect.midX, y: pxRect.midY)
        .allowsHitTesting(false)
    }

    private var currentNormAspect: Double? {
        guard let img = viewModel.previewImage else { return nil }
        return viewModel.aspectPreset.normalizedAspect(imageWidth: img.width, imageHeight: img.height)
    }

    private func constrainedRect(
        anchorX: Double,
        anchorY: Double,
        currX: Double,
        currY: Double,
        normAspect: Double?
    ) -> CGRect {
        let clampedX = max(0, min(1, currX))
        let clampedY = max(0, min(1, currY))
        let dx = clampedX - anchorX
        let dy = clampedY - anchorY
        let sx: Double = dx >= 0 ? 1.0 : -1.0
        let sy: Double = dy >= 0 ? 1.0 : -1.0
        let maxW = sx > 0 ? (1.0 - anchorX) : anchorX
        let maxH = sy > 0 ? (1.0 - anchorY) : anchorY
        var w = min(maxW, abs(dx))
        var h = min(maxH, abs(dy))

        if let aspect = normAspect, aspect > 0 {
            if w / max(h, 1e-6) >= aspect {
                h = w / aspect
            } else {
                w = h * aspect
            }
            if h > maxH {
                h = maxH
                w = h * aspect
            }
            if w > maxW {
                w = maxW
                h = w / aspect
            }
        }

        let ox = sx > 0 ? anchorX : (anchorX - w)
        let oy = sy > 0 ? anchorY : (anchorY - h)
        return CGRect(x: ox, y: oy, width: w, height: h)
    }

    private var draftNormRect: CGRect? {
        guard let a = dragStartNorm, let b = dragCurrentNorm else { return nil }
        return constrainedRect(
            anchorX: a.x,
            anchorY: a.y,
            currX: b.x,
            currY: b.y,
            normAspect: currentNormAspect
        )
    }

    private func handleTap(localPoint: CGPoint, imageSize: CGSize) {
        let nx = Float(max(0, min(1, localPoint.x / max(imageSize.width, 1))))
        let ny = Float(max(0, min(1, localPoint.y / max(imageSize.height, 1))))

        switch viewModel.activeTool {
        case .eyedropper:
            if viewModel.viewMode == .fullStrip {
                viewModel.sampleFilmBaseAt(normX: nx, normY: ny, overrideSelectedCropOnly: false)
            } else if let idx = viewModel.selectedCropIndex {
                let c = viewModel.crops[idx]
                let stripX = c.x + nx * c.width
                let stripY = c.y + ny * c.height
                viewModel.sampleFilmBaseAt(normX: stripX, normY: stripY, overrideSelectedCropOnly: true)
            }
            viewModel.activeTool = .crop
        case .whiteBalance:
            if viewModel.viewMode == .focusedFrame {
                viewModel.sampleWhiteBalanceAt(normCropX: nx, normCropY: ny)
            } else if let idx = viewModel.selectedCropIndex {
                let c = viewModel.crops[idx]
                if nx >= c.x && nx <= c.x + c.width && ny >= c.y && ny <= c.y + c.height {
                    let cropX = (nx - c.x) / max(c.width, 0.001)
                    let cropY = (ny - c.y) / max(c.height, 0.001)
                    viewModel.sampleWhiteBalanceAt(normCropX: cropX, normCropY: cropY)
                } else {
                    viewModel.statusMessage = "Click inside the selected frame (or switch to Focused Frame) to pick neutral gray."
                }
            }
        case .spotHeal:
            if viewModel.viewMode == .focusedFrame {
                viewModel.applySpotHealAt(normCropX: nx, normCropY: ny)
            } else {
                viewModel.viewMode = .focusedFrame
                viewModel.statusMessage = "Switched to Focused Frame — click dust spots to heal."
            }
        case .crop:
            if viewModel.viewMode == .fullStrip {
                if let hit = viewModel.crops.first(where: {
                    nx >= $0.x && nx <= $0.x + $0.width && ny >= $0.y && ny <= $0.y + $0.height
                }) {
                    let now = Date()
                    if lastTapCropID == hit.id && now.timeIntervalSince(lastTapTime) < 0.35 {
                        viewModel.selectedCropID = hit.id
                        viewModel.viewMode = .focusedFrame
                        lastTapCropID = nil
                    } else {
                        viewModel.selectedCropID = hit.id
                        lastTapCropID = hit.id
                        lastTapTime = now
                    }
                }
            }
        }
    }

    private func canvasGesture(imageSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard viewModel.activeTool == .crop, viewModel.viewMode == .fullStrip else { return }
                let distMoved = hypot(value.translation.width, value.translation.height)
                if dragMode == .none && distMoved < 3 {
                    return
                }
                let startNorm = CGPoint(
                    x: max(0, min(1, value.startLocation.x / max(imageSize.width, 1))),
                    y: max(0, min(1, value.startLocation.y / max(imageSize.height, 1)))
                )
                let currNorm = CGPoint(
                    x: max(0, min(1, value.location.x / max(imageSize.width, 1))),
                    y: max(0, min(1, value.location.y / max(imageSize.height, 1)))
                )

                if dragMode == .none {
                    if let idx = viewModel.selectedCropIndex {
                        let c = viewModel.crops[idx]
                        let x0 = CGFloat(c.x)
                        let y0 = CGFloat(c.y)
                        let x1 = CGFloat(c.x + c.width)
                        let y1 = CGFloat(c.y + c.height)
                        let hitRadiusPt: CGFloat = 14.0

                        let sx = value.startLocation.x
                        let sy = value.startLocation.y
                        let dTL = hypot(sx - x0 * imageSize.width, sy - y0 * imageSize.height)
                        let dTR = hypot(sx - x1 * imageSize.width, sy - y0 * imageSize.height)
                        let dBL = hypot(sx - x0 * imageSize.width, sy - y1 * imageSize.height)
                        let dBR = hypot(sx - x1 * imageSize.width, sy - y1 * imageSize.height)

                        initialCropRect = CGRect(x: x0, y: y0, width: CGFloat(c.width), height: CGFloat(c.height))
                        if dTL < hitRadiusPt {
                            dragMode = .resizeTL
                            draggingCropID = c.id
                        } else if dTR < hitRadiusPt {
                            dragMode = .resizeTR
                            draggingCropID = c.id
                        } else if dBL < hitRadiusPt {
                            dragMode = .resizeBL
                            draggingCropID = c.id
                        } else if dBR < hitRadiusPt {
                            dragMode = .resizeBR
                            draggingCropID = c.id
                        } else if startNorm.x >= x0 && startNorm.x <= x1 &&
                                    startNorm.y >= y0 && startNorm.y <= y1 {
                            dragMode = .move
                            draggingCropID = c.id
                        } else {
                            dragMode = .drawNew
                        }
                    } else {
                        dragMode = .drawNew
                    }
                    dragStartNorm = startNorm
                }

                dragCurrentNorm = currNorm

                switch dragMode {
                case .move:
                    if let cid = draggingCropID {
                        let dx = currNorm.x - startNorm.x
                        let dy = currNorm.y - startNorm.y
                        let newX = Float(max(0, min(1.0 - initialCropRect.width, initialCropRect.origin.x + dx)))
                        let newY = Float(max(0, min(1.0 - initialCropRect.height, initialCropRect.origin.y + dy)))
                        viewModel.updateCropGeometry(
                            id: cid,
                            x: newX,
                            y: newY,
                            width: Float(initialCropRect.width),
                            height: Float(initialCropRect.height)
                        )
                    }
                case .resizeTL:
                    if let cid = draggingCropID {
                        let r = constrainedRect(
                            anchorX: initialCropRect.maxX,
                            anchorY: initialCropRect.maxY,
                            currX: min(initialCropRect.maxX - 0.03, currNorm.x),
                            currY: min(initialCropRect.maxY - 0.03, currNorm.y),
                            normAspect: currentNormAspect
                        )
                        if r.width >= 0.03 && r.height >= 0.03 {
                            viewModel.updateCropGeometry(
                                id: cid,
                                x: Float(r.origin.x),
                                y: Float(r.origin.y),
                                width: Float(r.width),
                                height: Float(r.height)
                            )
                        }
                    }
                case .resizeTR:
                    if let cid = draggingCropID {
                        let r = constrainedRect(
                            anchorX: initialCropRect.origin.x,
                            anchorY: initialCropRect.maxY,
                            currX: max(initialCropRect.origin.x + 0.03, currNorm.x),
                            currY: min(initialCropRect.maxY - 0.03, currNorm.y),
                            normAspect: currentNormAspect
                        )
                        if r.width >= 0.03 && r.height >= 0.03 {
                            viewModel.updateCropGeometry(
                                id: cid,
                                x: Float(r.origin.x),
                                y: Float(r.origin.y),
                                width: Float(r.width),
                                height: Float(r.height)
                            )
                        }
                    }
                case .resizeBL:
                    if let cid = draggingCropID {
                        let r = constrainedRect(
                            anchorX: initialCropRect.maxX,
                            anchorY: initialCropRect.origin.y,
                            currX: min(initialCropRect.maxX - 0.03, currNorm.x),
                            currY: max(initialCropRect.origin.y + 0.03, currNorm.y),
                            normAspect: currentNormAspect
                        )
                        if r.width >= 0.03 && r.height >= 0.03 {
                            viewModel.updateCropGeometry(
                                id: cid,
                                x: Float(r.origin.x),
                                y: Float(r.origin.y),
                                width: Float(r.width),
                                height: Float(r.height)
                            )
                        }
                    }
                case .resizeBR:
                    if let cid = draggingCropID {
                        let r = constrainedRect(
                            anchorX: initialCropRect.origin.x,
                            anchorY: initialCropRect.origin.y,
                            currX: max(initialCropRect.origin.x + 0.03, currNorm.x),
                            currY: max(initialCropRect.origin.y + 0.03, currNorm.y),
                            normAspect: currentNormAspect
                        )
                        if r.width >= 0.03 && r.height >= 0.03 {
                            viewModel.updateCropGeometry(
                                id: cid,
                                x: Float(r.origin.x),
                                y: Float(r.origin.y),
                                width: Float(r.width),
                                height: Float(r.height)
                            )
                        }
                    }
                case .drawNew, .none:
                    break
                }
            }
            .onEnded { value in
                let distMoved = hypot(value.translation.width, value.translation.height)
                if dragMode == .none && distMoved < 12 {
                    // Use startLocation so slight mouse drift on click doesn't shift spot heal / eyedropper
                    handleTap(localPoint: value.startLocation, imageSize: imageSize)
                } else if dragMode == .drawNew, let rect = draftNormRect, rect.width > 0.03, rect.height > 0.03 {
                    viewModel.addCropBox(
                        x: Float(rect.origin.x),
                        y: Float(rect.origin.y),
                        width: Float(rect.width),
                        height: Float(rect.height)
                    )
                }
                dragMode = .none
                draggingCropID = nil
                dragStartNorm = nil
                dragCurrentNorm = nil
            }
    }

    private func updateHoverCursor(active: Bool) {
        guard active else {
            NSCursor.arrow.set()
            return
        }
        switch viewModel.activeTool {
        case .eyedropper, .whiteBalance, .spotHeal:
            NSCursor.crosshair.set()
        case .crop:
            NSCursor.arrow.set()
        }
    }

    private func fittedImageSize(imageSize: CGSize, containerSize: CGSize) -> CGSize {
        let pad: CGFloat = 24
        let availW = max(containerSize.width - pad * 2, 1)
        let availH = max(containerSize.height - pad * 2, 1)
        let scale = min(availW / max(imageSize.width, 1), availH / max(imageSize.height, 1))
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    private func denormalize(_ norm: CGRect, in imageRect: CGRect) -> CGRect {
        CGRect(
            x: imageRect.origin.x + norm.origin.x * imageRect.width,
            y: imageRect.origin.y + norm.origin.y * imageRect.height,
            width: norm.width * imageRect.width,
            height: norm.height * imageRect.height
        )
    }
}
