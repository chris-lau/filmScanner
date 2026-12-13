import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import FilmEngineBridge
import FilmScannerHAL
import Foundation
import SwiftUI

/// Drives the real `MainWorkspaceView` + `ScannerViewModel` through every feature of FilmScanner
/// and records a 1280x800 @ 30fps H.264 MP4 demo video directly from the live SwiftUI view hierarchy.
@MainActor
final class DemoRecorder {
    private let width = 1280
    private let height = 800
    private let fps: Int32 = 30

    private var writer: AVAssetWriter!
    private var videoInput: AVAssetWriterInput!
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor!
    private var frameIndex: Int64 = 0

    private var window: NSWindow!
    private var hostingView: NSHostingView<MainWorkspaceView>!
    private let viewModel = ScannerViewModel(autoDiscover: false)

    func run(outputPath: String) async throws {
        let outURL = URL(fileURLWithPath: outputPath)
        try? FileManager.default.removeItem(at: outURL)
        try FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        try setupWriter(outputURL: outURL)
        setupWindow()

        // 1. Discover scanners & acquire Virtual 120 C-41 Strip
        viewModel.demoCaption = "1. HAL: Acquiring 16-bit Linear Raw 120 C-41 Strip (3× 6×6)"
        await viewModel.refreshScanners()
        viewModel.selectedScannerID = VirtualFilmScannerDriver.synthetic120DeviceID
        await viewModel.performScan()
        await viewModel.renderNow()
        await captureHold(seconds: 2.2)
        saveStill(to: "/tmp/demo_strip.png")

        // 2. Multi-crop boxes on 120 strip
        viewModel.demoCaption = "2. Multi-Crop Boxes: Selecting & Adjusting 120 Strip Frames"
        if viewModel.crops.count >= 2 {
            viewModel.selectedCropID = viewModel.crops[1].id
            await viewModel.renderNow()
            await captureHold(seconds: 1.0)

            let c2 = viewModel.crops[1]
            // Subtle resize animation on Frame 02 crop box
            for step in 1...12 {
                let delta = Float(step) * 0.002
                viewModel.updateCropGeometry(
                    id: c2.id,
                    x: c2.x - delta * 0.5,
                    y: c2.y - delta * 0.5,
                    width: c2.width + delta,
                    height: c2.height + delta
                )
                await captureFrames(count: 2)
            }
            viewModel.updateCropGeometry(id: c2.id, x: c2.x, y: c2.y, width: c2.width, height: c2.height)
            await captureHold(seconds: 0.8)
        }

        // 3. Eyedropper film-base sampling
        viewModel.demoCaption = "3. Base Eyedropper: Sampling Rebate to Neutralize C-41 Orange Mask"
        viewModel.activeTool = .eyedropper
        await captureHold(seconds: 1.0)
        viewModel.sampleFilmBaseAt(normX: 0.02, normY: 0.02, overrideSelectedCropOnly: false)
        await viewModel.renderNow()
        await captureHold(seconds: 1.6)

        // 4. Focused Frame + Real-time Exposure, Contrast, Warmth & Per-Channel Levels
        viewModel.demoCaption = "4. Focused Frame: Real-Time Exposure, Color & Per-Channel Levels"
        viewModel.activeTool = .crop
        if let firstID = viewModel.crops.first?.id {
            viewModel.selectedCropID = firstID
        }
        viewModel.viewMode = .focusedFrame
        await viewModel.renderNow()
        await captureHold(seconds: 1.4)
        saveStill(to: "/tmp/demo_focused.png")

        // Animate Exposure EV: 0 -> +0.7 -> -0.2 -> +0.15
        for ev in stride(from: Float(0.0), through: 0.7, by: 0.07) {
            var a = viewModel.currentAdjustments
            a.exposureEV = ev
            viewModel.currentAdjustments = a
            await viewModel.renderNow()
            await captureFrames(count: 2)
        }
        for ev in stride(from: Float(0.7), through: 0.15, by: -0.055) {
            var a = viewModel.currentAdjustments
            a.exposureEV = ev
            viewModel.currentAdjustments = a
            await viewModel.renderNow()
            await captureFrames(count: 2)
        }

        // Animate Contrast & Warmth
        for c in stride(from: Float(1.0), through: 1.24, by: 0.03) {
            var a = viewModel.currentAdjustments
            a.contrast = c
            a.warmth = (c - 1.0) * 0.6
            viewModel.currentAdjustments = a
            await viewModel.renderNow()
            await captureFrames(count: 2)
        }

        // Per-Channel Levels (Master black point + Blue channel)
        viewModel.levelsChannel = .blue
        for bp in stride(from: Float(0.0), through: 0.06, by: 0.01) {
            var a = viewModel.currentAdjustments
            a.levels.blue.blackPoint = bp
            a.levels.blue.gamma = 1.08
            viewModel.currentAdjustments = a
            await viewModel.renderNow()
            await captureFrames(count: 2)
        }
        await captureHold(seconds: 1.0)

        // 5. Dust & Scratch Spot-Healing on Frame 01
        viewModel.demoCaption = "5. Dust & Scratch Healing: Auto-Dust Pass + Manual Spot-Heal"
        viewModel.activeTool = .spotHeal
        var healAdj = viewModel.currentAdjustments
        healAdj.autoDustEnabled = true
        healAdj.autoDustSensitivity = 0.75
        viewModel.currentAdjustments = healAdj
        await viewModel.renderNow()
        await captureHold(seconds: 1.2)

        viewModel.applySpotHealAt(normCropX: 0.33, normCropY: 0.33)
        await viewModel.renderNow()
        await captureFrames(count: 15)
        viewModel.applySpotHealAt(normCropX: 0.66, normCropY: 0.60)
        await viewModel.renderNow()
        await captureHold(seconds: 1.2)

        // 6. Switch to B&W Tri-X 400 and E-6 Velvia 50 strips
        viewModel.demoCaption = "6. Multi-Emulsion Support: B&W Negative & E-6 Slide Transparency"
        viewModel.viewMode = .fullStrip
        viewModel.activeTool = .crop
        viewModel.filmType = .blackAndWhiteNegative
        viewModel.stockPreset = .ilfordHP5Plus
        await viewModel.performScan()
        await viewModel.renderNow()
        await captureHold(seconds: 1.6)

        viewModel.filmType = .e6Positive
        viewModel.stockPreset = .generic
        await viewModel.performScan()
        await viewModel.renderNow()
        await captureHold(seconds: 1.6)

        // Switch back to C-41 for Batch 16-bit TIFF Export
        viewModel.filmType = .c41ColorNegative
        viewModel.stockPreset = .kodakPortra400
        await viewModel.performScan()
        await viewModel.renderNow()

        // 7. Batch 16-bit TIFF Export
        viewModel.demoCaption = "7. Batch Export: 16-bit LZW TIFFs + Embedded Display P3 ICC Profile"
        viewModel.inspectorTab = .export
        let demoExportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilmScannerDemoExports_\(UUID().uuidString)").path
        viewModel.exportDirectory = demoExportDir
        viewModel.exportRoll = "Roll042"
        viewModel.exportStock = "Portra400"
        viewModel.namingTemplate = "{roll}_{frame:02}_{stock}"
        viewModel.exportColorSpace = .displayP3
        viewModel.exportCompression = .lzw

        await captureHold(seconds: 1.0)
        viewModel.runBatchExport()
        // Wait for export completion
        for _ in 0..<60 {
            if !viewModel.isExporting && !viewModel.lastExportedFiles.isEmpty {
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
            await captureFrames(count: 1)
        }
        await captureHold(seconds: 2.2)
        saveStill(to: "/tmp/demo_export.png")

        try? FileManager.default.removeItem(atPath: demoExportDir)
        try await finishWriter()
        print("Demo video written to \(outputPath) (\(frameIndex) frames)")
    }

    private func setupWindow() {
        let contentView = MainWorkspaceView(viewModel: viewModel)
        hostingView = NSHostingView(rootView: contentView)
        hostingView.frame = NSRect(x: 0, y: 0, width: width, height: height)

        window = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: width, height: height),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.layoutIfNeeded()
        window.display()
    }

    private func setupWriter(outputURL: URL) throws {
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        videoInput.expectsMediaDataInRealTime = false

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: attrs
        )

        writer.add(videoInput)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
    }

    private func captureHold(seconds: Double) async {
        let count = max(1, Int((seconds * Double(fps)).rounded()))
        await captureFrames(count: count)
    }

    private func captureFrames(count: Int) async {
        // Let SwiftUI flush layout before snapshotting
        hostingView.layoutSubtreeIfNeeded()
        try? await Task.sleep(nanoseconds: 15_000_000)
        guard let cgImg = snapshotHostingView() else { return }

        for _ in 0..<count {
            while !videoInput.isReadyForMoreMediaData {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            if let pb = makePixelBuffer(from: cgImg) {
                let pts = CMTime(value: frameIndex, timescale: fps)
                adaptor.append(pb, withPresentationTime: pts)
                frameIndex += 1
            }
        }
    }

    private func snapshotHostingView() -> CGImage? {
        let bounds = hostingView.bounds
        guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: bounds) else {
            return nil
        }
        hostingView.cacheDisplay(in: bounds, to: rep)
        return rep.cgImage
    }

    private func saveStill(to path: String) {
        hostingView.layoutSubtreeIfNeeded()
        guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else { return }
        hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }

    private func makePixelBuffer(from cgImage: CGImage) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var pbOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut) == kCVReturnSuccess,
              let pb = pbOut
        else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pb
    }

    private func finishWriter() async throws {
        videoInput.markAsFinished()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                cont.resume()
            }
        }
        if let err = writer.error {
            throw err
        }
    }
}
