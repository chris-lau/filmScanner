import CoreGraphics
import FilmEngineBridge
import FilmScannerHAL
import Foundation
import ImageIO

struct VerifyFailure: Error, CustomStringConvertible {
    let description: String
}

func check(_ condition: Bool, _ message: String) throws {
    if !condition {
        throw VerifyFailure(description: message)
    }
}

@main
struct FilmScannerVerify {
    static func main() async {
        let args = CommandLine.arguments
        if args.count >= 2 && args[1] == "--scan-plustek" {
            do {
                let drv = Plustek7200SANEDriver()
                let devs = await drv.discoverDevices()
                print("Discovered:", devs.map { "\($0.id) avail=\($0.isAvailable) (\($0.statusDetail))" })
                guard let plustek = devs.first(where: { $0.isAvailable }) else {
                    print("No available Plustek device")
                    exit(1)
                }
                let buf = try await drv.scan(
                    deviceID: plustek.id,
                    parameters: ScanParameters(dpi: 900, region: nil),
                    progress: { p in print(String(format: "progress: %.1f%%", p * 100)) }
                )
                let minPx = buf.pixels.min() ?? 0
                let maxPx = buf.pixels.max() ?? 0
                let meanPx = buf.pixels.reduce(0, { $0 + Int($1) }) / max(buf.pixels.count, 1)
                print("SUCCESS: \(buf.width)x\(buf.height), pixels=\(buf.pixels.count), min=\(minPx), max=\(maxPx), mean=\(meanPx), audit=\(buf.linearizationAudit.summary)")
                // Convert through FilmEngineSession and save PNG
                let session = try FilmEngineSession(
                    pixels: buf.pixels, width: buf.width, height: buf.height, dpi: buf.dpi, scannerName: buf.scannerName
                )
                let estBase = session.getStripFilmBase()
                print(String(format: "Auto-estimated film base: R=%.3f G=%.3f B=%.3f", estBase.r, estBase.g, estBase.b))
                session.setFilmType(FilmEngineBridge.FilmType.c41ColorNegative)
                let cid = session.addCrop(x: 0.06, y: 0.06, width: 0.88, height: 0.88, label: "Frame 01")
                let cal = try session.autoCalibrateCrop(id: cid)
                print(String(format: "Auto-calibrated EV=%+.2f R[%.3f..%.3f] G[%.3f..%.3f] B[%.3f..%.3f]",
                             cal.exposureEV,
                             cal.levels.red.blackPoint, cal.levels.red.whitePoint,
                             cal.levels.green.blackPoint, cal.levels.green.whitePoint,
                             cal.levels.blue.blackPoint, cal.levels.blue.whitePoint))
                let preview = try session.renderCropPreview(cropID: cid, colorSpace: FilmEngineBridge.OutputColorSpace.sRGB)
                let dstURL = URL(fileURLWithPath: "/tmp/plustek_live_converted.png")
                let dst = CGImageDestinationCreateWithURL(dstURL as CFURL, "public.png" as CFString, 1, nil)!
                CGImageDestinationAddImage(dst, preview.cgImage, nil)
                CGImageDestinationFinalize(dst)
                print("Saved /tmp/plustek_live_converted.png (\(preview.width)x\(preview.height))")

                // Also save raw positive-bypass (E-6 mode) to see the uninverted negative + orange mask
                session.setFilmType(FilmEngineBridge.FilmType.e6Positive)
                let rawPreview = try session.renderStripPreview(colorSpace: FilmEngineBridge.OutputColorSpace.sRGB)
                let rawURL = URL(fileURLWithPath: "/tmp/plustek_raw_negative.png")
                let rawDst = CGImageDestinationCreateWithURL(rawURL as CFURL, "public.png" as CFString, 1, nil)!
                CGImageDestinationAddImage(rawDst, rawPreview.cgImage, nil)
                CGImageDestinationFinalize(rawDst)
                print("Saved /tmp/plustek_raw_negative.png")
            } catch {
                print("SCAN ERROR: \(error)")
                exit(1)
            }
            return
        }
        if args.count >= 4 && args[1] == "--convert-real" {
            do {
                try await convertRealNegative(inputPath: args[2], outputPath: args[3])
            } catch {
                fputs("Conversion error: \(error)\n", stderr)
                exit(1)
            }
            return
        }

        var passed = 0
        var failed = 0

        let cases: [(String, () async throws -> Void)] = [
            ("HAL: Virtual 120 C-41 strip emits canonical 16-bit linear buffer", testVirtualDriver),
            ("HAL: Epson TRCLinearizer inverts Gamma 2.2 & sRGB within 2 LSB", testTRCLinearizer),
            ("HAL: Epson ICA extractor linearizes sRGB CGImage & records audit", testEpsonExtractor),
            ("HAL: Plustek SANE driver degrades gracefully without libsane", testPlustekGraceful),
            ("E2E: HAL -> Rust Engine multi-crop preview, eyedropper, heal & 16-bit TIFF export", testEndToEnd),
            ("E2E: Raw 16-bit TIFF archive + .filmscan.json sidecar round-trip & forward-compat", testRawArchiveAndSidecar),
        ]

        for (name, fn) in cases {
            do {
                try await fn()
                print("  [PASS] \(name)")
                passed += 1
            } catch {
                print("  [FAIL] \(name): \(error)")
                failed += 1
            }
        }

        print("\nVerification summary: \(passed) passed, \(failed) failed.")
        if failed > 0 {
            exit(1)
        }
    }

    static func testVirtualDriver() async throws {
        let driver = VirtualFilmScannerDriver()
        let devices = await driver.discoverDevices()
        try check(devices.count == 1, "Expected 1 virtual device, got \(devices.count)")

        let raw = try await driver.scan(
            deviceID: VirtualFilmScannerDriver.synthetic120DeviceID,
            parameters: ScanParameters(dpi: 1200),
            progress: nil
        )
        try check(raw.width > 0 && raw.height > 0, "Invalid dimensions")
        try check(raw.pixels.count == raw.width * raw.height * 3, "Pixel count mismatch")
        try check(raw.driverKind == .virtualStrip, "Wrong driver kind")
        try check(raw.pixels[0] > raw.pixels[1] && raw.pixels[1] > raw.pixels[2], "Expected C-41 orange mask R > G > B")
    }

    static func testTRCLinearizer() async throws {
        let linearSamples: [Double] = [0.0, 0.02, 0.18, 0.50, 0.85, 1.0]

        var gamma22 = linearSamples.map { UInt16((pow($0, 1.0 / 2.2) * 65535.0).rounded()) }
        TRCLinearizer.linearizeInPlace(&gamma22, curve: .gamma(2.2))
        for (i, expectedLin) in linearSamples.enumerated() {
            let err = abs(Double(gamma22[i]) - (expectedLin * 65535.0).rounded())
            try check(err <= 2.0, "Gamma 2.2 LUT error \(err) at \(i)")
        }

        var srgb = linearSamples.map { lin -> UInt16 in
            let enc = lin <= 0.0031308 ? 12.92 * lin : 1.055 * pow(lin, 1.0 / 2.4) - 0.055
            return UInt16((enc * 65535.0).rounded())
        }
        TRCLinearizer.linearizeInPlace(&srgb, curve: .sRGB)
        for (i, expectedLin) in linearSamples.enumerated() {
            let err = abs(Double(srgb[i]) - (expectedLin * 65535.0).rounded())
            try check(err <= 2.0, "sRGB LUT error \(err) at \(i)")
        }
    }

    static func testEpsonExtractor() async throws {
        let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let linGray = 0.18
        let encGray = 1.055 * pow(linGray, 1.0 / 2.4) - 0.055
        let encU16 = UInt16((encGray * 65535.0).rounded())

        var rgba16 = [UInt16](repeating: 65535, count: 4 * 4 * 4)
        for i in 0..<(4 * 4) {
            rgba16[i * 4] = encU16
            rgba16[i * 4 + 1] = encU16
            rgba16[i * 4 + 2] = encU16
        }

        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        )
        let data = rgba16.withUnsafeBytes { Data($0) }
        let provider = CGDataProvider(data: data as CFData)!
        let cgImage = CGImage(
            width: 4,
            height: 4,
            bitsPerComponent: 16,
            bitsPerPixel: 64,
            bytesPerRow: 4 * 8,
            space: srgbSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!

        let raw = try EpsonV550ICADriver.extractLinearRawBuffer(
            from: cgImage,
            dpi: 3200,
            scannerName: "Epson Perfection V550"
        )
        let recoveredLin = Double(raw.pixels[0]) / 65535.0
        try check(abs(recoveredLin - linGray) < 0.002, "Linearization recovery error: \(recoveredLin)")
        if case .invertedDriverTRC = raw.linearizationAudit {
            // OK
        } else {
            throw VerifyFailure(description: "Expected invertedDriverTRC audit")
        }
    }

    static func testPlustekGraceful() async throws {
        let driver = Plustek7200SANEDriver()
        let devices = await driver.discoverDevices()
        for d in devices {
            print("    -> SANE device: id='\(d.id)' name='\(d.name)' available=\(d.isAvailable) detail='\(d.statusDetail)'")
        }
        try check(!devices.isEmpty, "Plustek driver should return status entry even when libsane absent")
    }

    static func testEndToEnd() async throws {
        let hal = VirtualFilmScannerDriver()
        let raw = try await hal.scan(
            deviceID: VirtualFilmScannerDriver.synthetic120DeviceID,
            parameters: ScanParameters(dpi: 600),
            progress: nil
        )

        let session = try FilmEngineSession(
            pixels: raw.pixels,
            width: raw.width,
            height: raw.height,
            dpi: raw.dpi,
            scannerName: raw.scannerName
        )
        session.setFilmType(.c41ColorNegative)

        let base = try session.sampleEyedropper(normX: 0.02, normY: 0.02)
        try check(base.r > base.g && base.g > base.b, "Eyedropper did not sample orange mask")

        let c1 = session.addCrop(x: 0.05, y: 0.11, width: 0.27, height: 0.78, label: "Frame 01")
        let c2 = session.addCrop(x: 0.36, y: 0.11, width: 0.27, height: 0.78, label: "Frame 02")
        try check(c1 != c2, "Crop IDs must be distinct")

        var adj2 = AdjustmentParams()
        adj2.exposureEV = 0.25
        adj2.autoDustEnabled = true
        try session.updateCropAdjustments(id: c2, adjustments: adj2)
        let spotCount = try session.addSpotHeal(cropID: c2, op: SpotHealOp(x: 0.5, y: 0.25, radius: 0.02))
        try check(spotCount == 1, "Spot heal count mismatch")

        let stripPreview = try session.renderStripPreview(colorSpace: .displayP3)
        try check(stripPreview.width == raw.width && stripPreview.height == raw.height, "Strip preview size mismatch")
        try check(stripPreview.histogram.red.count == 256, "Histogram bin count mismatch")

        let cropPreview = try session.renderCropPreview(cropID: c2, colorSpace: .displayP3)
        try check(cropPreview.width > 0 && cropPreview.height > 0, "Crop preview empty")

        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilmScannerVerify_\(UUID().uuidString)")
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
        try check(exported.count == 2, "Expected 2 exported TIFFs")
        try check(exported[0].path.hasSuffix("Roll042_01_Portra400.tif"), "Bad filename 1: \(exported[0].path)")
        try check(exported[1].path.hasSuffix("Roll042_02_Portra400.tif"), "Bad filename 2: \(exported[1].path)")

        for file in exported {
            let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
            let size = (attrs[.size] as? Int) ?? 0
            try check(size > 1024, "Exported TIFF too small (\(size) bytes)")
        }
    }

    static func testRawArchiveAndSidecar() async throws {
        let hal = VirtualFilmScannerDriver()
        let raw = try await hal.scan(
            deviceID: VirtualFilmScannerDriver.synthetic120DeviceID,
            parameters: ScanParameters(dpi: 600),
            progress: nil
        )
        let session = try FilmEngineSession(
            pixels: raw.pixels,
            width: raw.width,
            height: raw.height,
            dpi: raw.dpi,
            scannerName: raw.scannerName
        )

        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilmScannerArchiveVerify_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outDir) }

        let rawURL = outDir.appendingPathComponent("Raw/Roll007_01_Portra400.raw.tif")
        let sidecarURL = FilmScanSidecar.sidecarURL(forRawTIFF: rawURL)
        try check(sidecarURL.lastPathComponent == "Roll007_01_Portra400.filmscan.json", "Bad sidecar URL: \(sidecarURL.path)")

        try session.saveRawTIFF(to: rawURL, compression: .lzw)
        let decoded = try FilmEngineSession.decodeRawTIFF(at: rawURL)
        try check(decoded.width == raw.width && decoded.height == raw.height, "Decoded raw dims mismatch")
        try check(abs(decoded.dpi - raw.dpi) < 0.1, "Decoded raw DPI mismatch: \(decoded.dpi)")
        try check(decoded.pixels == raw.pixels, "Decoded raw 16-bit pixels are not bit-exact")

        var adj = AdjustmentParams()
        adj.exposureEV = 0.42
        adj.contrast = 1.15
        adj.warmth = -0.12
        adj.tint = 0.08
        adj.levels.red = ChannelLevels(blackPoint: 0.02, whitePoint: 0.96, gamma: 1.05)
        adj.autoDustEnabled = true
        adj.chromaDenoise = 0.35
        adj.lumaDenoise = 0.2

        let sidecar = FilmScanSidecar(
            rawFilename: rawURL.lastPathComponent,
            scannerName: "Epson Perfection V550",
            dpi: 3200.0,
            isPreInverted: true,
            scannedAreaMM: SidecarRegionMM(x: 1.0, y: 2.0, width: 60.0, height: 60.0),
            filmType: .c41ColorNegative,
            stockPreset: .kodakPortra400,
            stripFilmBase: FilmBaseSample(r: 0.81, g: 0.39, b: 0.19),
            crops: [
                SidecarCrop(
                    label: "Frame 01",
                    x: 0.05,
                    y: 0.10,
                    width: 0.85,
                    height: 0.80,
                    rotationQuarterTurns: 1,
                    straightenDegrees: -1.25,
                    flipHorizontal: true,
                    adjustments: adj,
                    spotHeals: [SpotHealOp(x: 0.4, y: 0.6, radius: 0.015)]
                )
            ],
            exportRoll: "Roll007",
            exportStock: "Portra400",
            namingTemplate: "{roll}_{frame:02}_{stock}"
        )
        try sidecar.write(to: sidecarURL)
        let loaded = try FilmScanSidecar.load(from: sidecarURL)
        try check(loaded.rawFilename == sidecar.rawFilename, "Sidecar rawFilename mismatch")
        try check(loaded.isPreInverted == true, "Sidecar isPreInverted mismatch")
        try check(loaded.filmType == .c41ColorNegative, "Sidecar filmType mismatch")
        try check(loaded.stockPreset == .kodakPortra400, "Sidecar stockPreset mismatch")
        try check(loaded.crops.count == 1, "Sidecar crop count mismatch")
        try check(loaded.crops[0].adjustments == adj, "Sidecar adjustments mismatch")
        try check(loaded.crops[0].rotationQuarterTurns == 1 && loaded.crops[0].flipHorizontal, "Sidecar geometry mismatch")
        try check(loaded.crops[0].spotHeals.count == 1, "Sidecar spotHeals mismatch")

        // Forward-compat check: minimal JSON missing optional/future adjustment fields must still decode cleanly
        let minimalJSON = """
        {
          "schemaVersion": 1,
          "rawFilename": "Roll007_01_Portra400.raw.tif",
          "crops": [
            { "label": "Frame 01", "adjustments": { "exposureEV": 0.5 } }
          ]
        }
        """.data(using: .utf8)!
        let minimalDecoded = try JSONDecoder().decode(FilmScanSidecar.self, from: minimalJSON)
        try check(minimalDecoded.crops.count == 1, "Minimal sidecar crop count mismatch")
        try check(abs(minimalDecoded.crops[0].adjustments.exposureEV - 0.5) < 1e-5, "Minimal sidecar exposureEV mismatch")
        try check(abs(minimalDecoded.crops[0].adjustments.contrast - 1.0) < 1e-5, "Minimal sidecar default contrast mismatch")
    }

    static func convertRealNegative(inputPath: String, outputPath: String) async throws {
        let srcURL = URL(fileURLWithPath: inputPath)
        let imgSrc = CGImageSourceCreateWithURL(srcURL as CFURL, nil)!
        let fullCG = CGImageSourceCreateImageAtIndex(imgSrc, 0, nil)!
        // Crop left half (raw C-41 negative) excluding black scanner holder border
        let cropRect = CGRect(
            x: Double(fullCG.width) * 0.02,
            y: Double(fullCG.height) * 0.04,
            width: Double(fullCG.width) * 0.455,
            height: Double(fullCG.height) * 0.91
        )
        let negCG = fullCG.cropping(to: cropRect)!
        let raw = try EpsonV550ICADriver.extractLinearRawBuffer(
            from: negCG,
            dpi: 3200,
            scannerName: "Real C-41 Sample"
        )
        let session = try FilmEngineSession(
            pixels: raw.pixels,
            width: raw.width,
            height: raw.height,
            dpi: raw.dpi,
            scannerName: raw.scannerName
        )
        session.setFilmType(FilmEngineBridge.FilmType.c41ColorNegative)
        // Sample unexposed/thin highlight area near bottom-left foliage (brightest orange/cream on negative)
        let sample = try session.sampleEyedropper(normX: 0.15, normY: 0.85)
        print(String(format: "Sampled film base: R=%.3f G=%.3f B=%.3f", sample.r, sample.g, sample.b))

        let cid = session.addCrop(x: 0.0, y: 0.0, width: 1.0, height: 1.0, label: "Real C41")
        let preview = try session.renderCropPreview(cropID: cid, colorSpace: FilmEngineBridge.OutputColorSpace.sRGB)
        let dstURL = URL(fileURLWithPath: outputPath)
        let dst = CGImageDestinationCreateWithURL(dstURL as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, preview.cgImage, nil)
        CGImageDestinationFinalize(dst)
        print("Saved converted positive to \(outputPath) (\(preview.width)x\(preview.height))")
    }
}
