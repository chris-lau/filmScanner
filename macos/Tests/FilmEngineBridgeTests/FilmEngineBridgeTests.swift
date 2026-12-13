import FilmEngineBridge
import FilmScannerHAL
import Foundation
import Testing

@Suite("End-to-End HAL -> Rust Engine Bridge")
struct FilmEngineBridgeTests {
    @Test("Multi-crop 120 strip preview, eyedropper, spot-heal, and 16-bit TIFF batch export")
    func endToEndHALToRustEngineMultiCropAndBatchExport() async throws {
        // Layer 1: Acquire synthetic 120 C-41 strip (3 frames of 6x6)
        let hal = VirtualFilmScannerDriver()
        let raw = try await hal.scan(
            deviceID: VirtualFilmScannerDriver.synthetic120DeviceID,
            parameters: ScanParameters(dpi: 600),
            progress: nil
        )

        // Layer 2: Ingest into platform-independent Rust engine via C ABI
        let session = try FilmEngineSession(
            pixels: raw.pixels,
            width: raw.width,
            height: raw.height,
            dpi: raw.dpi,
            scannerName: raw.scannerName
        )
        session.setFilmType(.c41ColorNegative)

        // Eyedropper sample top-left film rebate (orange mask)
        let base = try session.sampleEyedropper(normX: 0.02, normY: 0.02)
        #expect(base.r > base.g)
        #expect(base.g > base.b)

        // Add 2 crop boxes on the 120 strip
        let c1 = session.addCrop(x: 0.05, y: 0.11, width: 0.27, height: 0.78, label: "Frame 01")
        let c2 = session.addCrop(x: 0.36, y: 0.11, width: 0.27, height: 0.78, label: "Frame 02")
        #expect(c1 != c2)

        // Apply independent per-frame adjustments & manual spot heal
        var adj2 = AdjustmentParams()
        adj2.exposureEV = 0.25
        adj2.autoDustEnabled = true
        try session.updateCropAdjustments(id: c2, adjustments: adj2)
        let spotCount = try session.addSpotHeal(cropID: c2, op: SpotHealOp(x: 0.5, y: 0.25, radius: 0.02))
        #expect(spotCount == 1)

        // Render live previews from proxy
        let stripPreview = try session.renderStripPreview(colorSpace: .displayP3)
        #expect(stripPreview.width == raw.width)
        #expect(stripPreview.height == raw.height)
        #expect(stripPreview.histogram.red.count == 256)

        let cropPreview = try session.renderCropPreview(cropID: c2, colorSpace: .displayP3)
        #expect(cropPreview.width > 0)
        #expect(cropPreview.height > 0)

        // Batch-export 16-bit TIFFs with naming template
        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilmScannerBridgeTest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outDir) }

        let req = ExportRequest(
            outputDirectory: outDir.path,
            namingTemplate: "{roll}_{frame:02}_{stock}",
            colorSpace: .displayP3,
            compression: .lzw,
            roll: "Roll042",
            stock: "Portra400",
            scanner: "Virtual120",
            date: "2026-12-11"
        )
        let exported = try session.batchExport(request: req)
        #expect(exported.count == 2)
        #expect(exported[0].path.hasSuffix("Roll042_01_Portra400.tif"))
        #expect(exported[1].path.hasSuffix("Roll042_02_Portra400.tif"))

        for file in exported {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = (attrs[.size] as? Int) ?? 0
            #expect(size > 1024)
        }
    }
}
