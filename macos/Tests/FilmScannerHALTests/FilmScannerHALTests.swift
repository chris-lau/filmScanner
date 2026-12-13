import CoreGraphics
import FilmScannerHAL
import Foundation
import Testing

@Suite("Layer 1: Hardware Abstraction Layer")
struct FilmScannerHALTests {
    @Test("Virtual driver emits canonical 16-bit linear C-41 raw buffer")
    func virtualDriverEmitsCanonical16BitLinearBuffer() async throws {
        let driver = VirtualFilmScannerDriver()
        let devices = await driver.discoverDevices()
        #expect(devices.count == 1)

        let raw = try await driver.scan(
            deviceID: VirtualFilmScannerDriver.synthetic120DeviceID,
            parameters: ScanParameters(dpi: 1200),
            progress: nil
        )
        #expect(raw.width > 0)
        #expect(raw.height > 0)
        #expect(raw.pixels.count == raw.width * raw.height * 3)
        #expect(raw.driverKind == .virtualStrip)

        // Top-left rebate pixel should exhibit C-41 orange mask transmittance (R > G > B)
        let r = raw.pixels[0]
        let g = raw.pixels[1]
        let b = raw.pixels[2]
        #expect(r > g)
        #expect(g > b)
    }

    @Test("Epson TRCLinearizer inverts Gamma 2.2 and sRGB within 2 LSB")
    func epsonTRCLinearizerInvertsGamma22AndSRGB() {
        let linearSamples: [Double] = [0.0, 0.02, 0.18, 0.50, 0.85, 1.0]
        var gamma22Encoded = linearSamples.map { lin -> UInt16 in
            UInt16((pow(lin, 1.0 / 2.2) * 65535.0).rounded())
        }
        TRCLinearizer.linearizeInPlace(&gamma22Encoded, curve: .gamma(2.2))

        for (i, expectedLin) in linearSamples.enumerated() {
            let expectedU16 = (expectedLin * 65535.0).rounded()
            let actualU16 = Double(gamma22Encoded[i])
            #expect(abs(actualU16 - expectedU16) <= 2.0)
        }

        var srgbEncoded = linearSamples.map { lin -> UInt16 in
            let enc = lin <= 0.0031308 ? 12.92 * lin : 1.055 * pow(lin, 1.0 / 2.4) - 0.055
            return UInt16((enc * 65535.0).rounded())
        }
        TRCLinearizer.linearizeInPlace(&srgbEncoded, curve: .sRGB)
        for (i, expectedLin) in linearSamples.enumerated() {
            let expectedU16 = (expectedLin * 65535.0).rounded()
            let actualU16 = Double(srgbEncoded[i])
            #expect(abs(actualU16 - expectedU16) <= 2.0)
        }
    }

    @Test("Epson ICA extractor linearizes sRGB CGImage and records audit")
    func epsonExtractLinearRawBufferLinearizesSRGBCGImage() throws {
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
        #expect(abs(recoveredLin - linGray) < 0.002)
        if case .invertedDriverTRC = raw.linearizationAudit {
            #expect(true)
        } else {
            Issue.record("Expected invertedDriverTRC audit, got \(raw.linearizationAudit)")
        }
    }

    @Test("Plustek SANE driver degrades gracefully when libsane is absent")
    func plustekSANEDriverDegradesGracefully() async {
        let driver = Plustek7200SANEDriver()
        let devices = await driver.discoverDevices()
        #expect(!devices.isEmpty)
    }
}
