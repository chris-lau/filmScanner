import AppKit
import FilmEngineBridge
import FilmScannerHAL
import SwiftUI
import UniformTypeIdentifiers

@main
public struct FilmScannerApp: App {
    @StateObject private var viewModel = ScannerViewModel()

    public init() {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--record-demo"), idx + 1 < args.count {
            let outputPath = args[idx + 1]
            _ = NSApplication.shared
            NSApplication.shared.setActivationPolicy(.accessory)
            let semaphore = DispatchSemaphore(value: 0)
            var recordError: Error?
            Task { @MainActor in
                do {
                    try await DemoRecorder().run(outputPath: outputPath)
                } catch {
                    recordError = error
                }
                semaphore.signal()
            }
            while semaphore.wait(timeout: .now()) == .timedOut {
                RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
            }
            if let err = recordError {
                fputs("Demo recording failed: \(err)\n", stderr)
                exit(1)
            }
            exit(0)
        }
        NSApplication.shared.setActivationPolicy(.regular)
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
            ?? Bundle.module.url(forResource: "AppIcon", withExtension: "png")
            ?? Bundle.module.url(forResource: "AppIcon", withExtension: "icns"),
           let iconImage = NSImage(contentsOf: iconURL)
        {
            NSApplication.shared.applicationIconImage = iconImage
        }
    }

    public var body: some Scene {
        WindowGroup("FilmScanner") {
            MainWorkspaceView(viewModel: viewModel)
                .frame(minWidth: 1120, minHeight: 700)
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Scan…") {
                    viewModel.openLocalTIFF()
                }
                .keyboardShortcut("o", modifiers: .command)
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save Raw + Adjustments") {
                    viewModel.saveArchive()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!viewModel.canSaveArchive)

                Button("Export Frames") {
                    viewModel.runBatchExport()
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(viewModel.isExporting || viewModel.previewImage == nil)
            }
            CommandMenu("Film") {
                Button(viewModel.viewMode == .fullStrip ? "Focus Selected Frame" : "Show Full Strip") {
                    viewModel.toggleViewMode()
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(viewModel.selectedCropID == nil)

                Button(viewModel.showBeforeComparison ? "Show Adjusted" : "Show Original (Before)") {
                    viewModel.showBeforeComparison.toggle()
                }
                .keyboardShortcut("\\", modifiers: .command)
                .disabled(viewModel.previewImage == nil)

                Button(viewModel.showClippingOverlay ? "Hide Clipping Overlay" : "Show Clipping Overlay") {
                    viewModel.showClippingOverlay.toggle()
                }
                .keyboardShortcut("j", modifiers: .command)
                .disabled(viewModel.previewImage == nil)

                Divider()

                Button(viewModel.showSidebar ? "Hide Scanner Sidebar" : "Show Scanner Sidebar") {
                    viewModel.showSidebar.toggle()
                }
                .keyboardShortcut("s", modifiers: [.command, .option])

                Button(viewModel.showInspector ? "Hide Inspector" : "Show Inspector") {
                    viewModel.showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])

                Divider()

                Button("Previous Frame") {
                    viewModel.selectAdjacentCrop(delta: -1)
                }
                .keyboardShortcut("[", modifiers: .option)
                .disabled(viewModel.crops.count < 2)

                Button("Next Frame") {
                    viewModel.selectAdjacentCrop(delta: 1)
                }
                .keyboardShortcut("]", modifiers: .option)
                .disabled(viewModel.crops.count < 2)

                Divider()

                Button("Rotate 90° CCW") {
                    viewModel.rotateSelectedCrop(clockwise: false)
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(viewModel.selectedCropID == nil)

                Button("Rotate 90° CW") {
                    viewModel.rotateSelectedCrop(clockwise: true)
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(viewModel.selectedCropID == nil)

                Button("Delete Selected Frame") {
                    viewModel.removeSelectedCrop()
                }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(viewModel.selectedCropID == nil)

                Divider()

                Button("Crop Tool") { viewModel.activeTool = .crop }
                    .keyboardShortcut("1", modifiers: .control)
                Button("WB Picker Tool") { viewModel.activeTool = .whiteBalance }
                    .keyboardShortcut("2", modifiers: .control)
                Button("Spot Heal Tool") { viewModel.activeTool = .spotHeal }
                    .keyboardShortcut("3", modifiers: .control)
                Button("Pick Film Base") { viewModel.activeTool = .eyedropper }
                    .keyboardShortcut("4", modifiers: .control)
                    .disabled(viewModel.filmType == .e6Positive)
            }
            FilmHelpCommands()
        }

        Window("FilmScanner Quick Reference", id: "help") {
            HelpView()
        }
        .defaultSize(width: 540, height: 640)
    }
}

private struct FilmHelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("FilmScanner Quick Reference") {
                openWindow(id: "help")
            }
            .keyboardShortcut("?", modifiers: .command)
        }
    }
}

struct MainWorkspaceView: View {
    @ObservedObject var viewModel: ScannerViewModel
    @State private var hoveredCropID: UInt32? = nil

    var body: some View {
        HSplitView {
            if viewModel.showSidebar {
                sidebarView
                    .frame(minWidth: 235, idealWidth: 260, maxWidth: 300)
            }

            LiveCanvasView(viewModel: viewModel)
                .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)

            if viewModel.showInspector {
                InspectorView(viewModel: viewModel)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleFileDrop(providers: providers)
        }
    }

    private func handleFileDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let direct = item as? URL {
                url = direct
            } else {
                url = nil
            }
            guard let droppedURL = url else { return }
            Task { @MainActor in
                viewModel.openDroppedURLs([droppedURL])
            }
        }
        return true
    }

    private var sidebarView: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Layer 1: Scanner Hardware Controls
            VStack(alignment: .leading, spacing: 8) {
                Text("Scanner")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    Picker("Device", selection: $viewModel.selectedScannerID) {
                        Text("Select a Scanner…").tag("")
                        ForEach(viewModel.scanners) { scanner in
                            Text(scanner.name).tag(scanner.id)
                        }
                    }
                    .labelsHidden()

                    Button {
                        Task { await viewModel.refreshScanners() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("Refresh SANE & Image Capture devices")
                }

                if let current = viewModel.scanners.first(where: { $0.id == viewModel.selectedScannerID }) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(current.isAvailable ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Text(current.statusDetail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                } else {
                    Text("No physical scanner auto-selected. Choose a scanner or open a 16-bit TIFF.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                if viewModel.availableDPIOptions.count > 1 {
                    Picker("Resolution", selection: $viewModel.scanDPI) {
                        ForEach(viewModel.availableDPIOptions, id: \.dpi) { opt in
                            Text(opt.label).tag(opt.dpi)
                        }
                    }
                    .controlSize(.small)
                } else if let onlyOption = viewModel.availableDPIOptions.first {
                    HStack {
                        Text("Resolution")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(onlyOption.label)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if viewModel.crops.isEmpty {
                    if viewModel.isSingleFrameScanner {
                        Button {
                            Task { await viewModel.performScan() }
                        } label: {
                            Label(viewModel.isScanning ? "Scanning…" : "Scan Frame", systemImage: "scanner")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(viewModel.isScanning || viewModel.selectedScannerID.isEmpty)
                        .help("Scan the current 35mm frame at \(viewModel.scanDPI) DPI")
                    } else {
                        Button {
                            Task { await viewModel.performPrescan() }
                        } label: {
                            Label(viewModel.isScanning ? "Scanning…" : "Prescan Strip", systemImage: "viewfinder")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(viewModel.isScanning || viewModel.selectedScannerID.isEmpty)
                        .help("Fast 600 DPI full-strip overview for placing crop boxes")
                    }
                } else {
                    VStack(spacing: 6) {
                        HStack(spacing: 6) {
                            Button {
                                Task { await viewModel.scanSelectedCropHighRes() }
                            } label: {
                                Label(viewModel.isScanning ? "Scanning…" : "Scan Crop", systemImage: "crop")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(viewModel.isScanning || viewModel.selectedScannerID.isEmpty || viewModel.selectedCropID == nil)
                            .help("Scan only the selected crop box at \(viewModel.scanDPI) DPI")

                            if viewModel.isSingleFrameScanner {
                                Button {
                                    Task { await viewModel.performScan() }
                                } label: {
                                    Label("Next Frame", systemImage: "scanner")
                                        .frame(maxWidth: .infinity)
                                }
                                .controlSize(.small)
                                .disabled(viewModel.isScanning || viewModel.selectedScannerID.isEmpty)
                                .help("Scan the next 35mm frame at \(viewModel.scanDPI) DPI")
                            } else {
                                Button {
                                    Task { await viewModel.performPrescan() }
                                } label: {
                                    Label("Prescan", systemImage: "viewfinder")
                                        .frame(maxWidth: .infinity)
                                }
                                .controlSize(.small)
                                .disabled(viewModel.isScanning || viewModel.selectedScannerID.isEmpty)
                                .help("Re-prescan the strip at 600 DPI")
                            }
                        }

                        if !viewModel.isSingleFrameScanner && viewModel.crops.count > 1 && !viewModel.selectedScannerID.isEmpty {
                            Button {
                                Task { await viewModel.batchScanAndExportAllCrops() }
                            } label: {
                                Label("Scan & Export All", systemImage: "square.and.arrow.down.on.square")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.small)
                            .disabled(viewModel.isScanning)
                            .help("Scan each crop box at \(viewModel.scanDPI) DPI and export 16-bit TIFFs")
                        }
                    }
                }

                HStack(spacing: 6) {
                    Button {
                        viewModel.openLocalTIFF()
                    } label: {
                        Label("Open Scan…", systemImage: "doc.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                    .help("Open a 16-bit raw TIFF or .filmscan.json sidecar (⌘O)")

                    Button {
                        viewModel.saveArchive()
                    } label: {
                        Label("Save", systemImage: "square.and.arrow.down")
                    }
                    .controlSize(.small)
                    .disabled(!viewModel.canSaveArchive)
                    .help("Save raw 16-bit TIFF + .filmscan.json adjustments (⌘S)")
                }

                if viewModel.isScanning {
                    ProgressView(value: viewModel.scanProgress)
                }
            }

            Divider()

            // Layer 2: Emulsion / Film Type & Stock Preset
            VStack(alignment: .leading, spacing: 8) {
                Text("Film")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)

                Picker("Film Type", selection: $viewModel.filmType) {
                    ForEach(FilmType.allCases) { ft in
                        Text(ft.displayName).tag(ft)
                    }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)

                if viewModel.filmType != .e6Positive {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Stock Preset")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Picker("Stock Preset", selection: $viewModel.stockPreset) {
                            ForEach(FilmStockPreset.allCases) { preset in
                                Text(preset.displayName).tag(preset)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
            }

            // Multi-Crop Box List (120 Strips / multi-frame sessions)
            if !viewModel.isSingleFrameScanner || viewModel.crops.count > 1 {
                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Frames (\(viewModel.crops.count))")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            viewModel.addCropBox(x: 0.15, y: 0.15, width: 0.25, height: 0.70)
                        } label: {
                            Image(systemName: "plus")
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .help("Add a new crop frame")
                    }

                    List(selection: $viewModel.selectedCropID) {
                        ForEach(viewModel.crops) { crop in
                            let showTrash = hoveredCropID == crop.id || viewModel.selectedCropID == crop.id
                            HStack(spacing: 5) {
                                Text(crop.label)
                                    .font(.callout)
                                Spacer()
                                if let hrDPI = viewModel.highResDPI(for: crop.id) {
                                    Text("\(hrDPI)")
                                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.green.opacity(0.18), in: Capsule())
                                        .foregroundStyle(.green)
                                        .help("High-res scan acquired at \(hrDPI) DPI")
                                } else if viewModel.isPrescanLoaded {
                                    Text("Pre")
                                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.15), in: Capsule())
                                        .foregroundStyle(.secondary)
                                        .help("600 DPI prescan — click Scan Crop for full resolution")
                                }
                                if crop.spotHealCount > 0 {
                                    Image(systemName: "bandage.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Button {
                                    viewModel.removeCropBox(id: crop.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .opacity(showTrash ? 1 : 0)
                                .allowsHitTesting(showTrash)
                            }
                            .onHover { isHovering in
                                if isHovering {
                                    hoveredCropID = crop.id
                                } else if hoveredCropID == crop.id {
                                    hoveredCropID = nil
                                }
                            }
                            .tag(crop.id)
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.08), lineWidth: 1))
                    .frame(minHeight: 160)

                    Button {
                        viewModel.toggleViewMode()
                    } label: {
                        Text(viewModel.viewMode == .fullStrip ? "Focus Selected Frame" : "Show Full Strip")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                    .disabled(viewModel.selectedCropID == nil)
                    .help("Toggle Full Strip / Focused Frame (⌘F)")
                }
            }

            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
