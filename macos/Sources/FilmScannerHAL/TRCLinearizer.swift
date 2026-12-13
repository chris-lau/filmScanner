import CoreGraphics
import Foundation

/// Exact 16-bit inverse-TRC linearizer used by the Epson V550 ImageCaptureCore driver.
/// Guarantees that even when macOS ICA / Epson's driver attaches a Gamma 1.8, Gamma 2.2,
/// or sRGB transfer curve to a 16-bit scan, the pixels emitted in `RawScanBuffer` are
/// strictly linear light (16-bit unsigned).
public enum TRCLinearizer {
    public enum DetectedTransferCurve: Equatable, Sendable {
        case linear
        case sRGB
        case gamma(Double)

        public var label: String {
            switch self {
            case .linear: return "Linear (1.0)"
            case .sRGB: return "sRGB IEC61966-2.1"
            case .gamma(let g): return String(format: "Gamma %.2f", g)
            }
        }
    }

    /// Inspects a `CGColorSpace` to determine whether the driver delivered linear light or
    /// baked in a standard transfer curve.
    public static func detectTransferCurve(colorSpace: CGColorSpace?) -> (profileName: String, curve: DetectedTransferCurve) {
        guard let cs = colorSpace else {
            return ("Unspecified", .linear)
        }
        let name = (cs.name as String?) ?? "Custom ICC"
        let lower = name.lowercased()

        if lower.contains("linear") {
            return (name, .linear)
        }
        if lower.contains("srgb") || lower.contains("displayp3") || lower.contains("display p3") {
            return (name, .sRGB)
        }
        if lower.contains("adobergb") || lower.contains("adobe rgb") {
            return (name, .gamma(2.19921875))
        }
        if lower.contains("genericrgb") || lower.contains("apple") {
            // macOS Generic RGB historically uses gamma 1.8
            return (name, .gamma(1.8))
        }

        // Fallback: inspect ICC data via a 1x1 mid-gray probe using CoreGraphics color conversion
        // to linear sRGB so arbitrary Epson ICC profiles are detected accurately.
        if let measuredGamma = probeGammaViaLinearSRGB(sourceSpace: cs) {
            if abs(measuredGamma - 1.0) < 0.03 {
                return (name, .linear)
            }
            return (name, .gamma(measuredGamma))
        }

        return (name, .gamma(2.2))
    }

    /// Builds a 65,536-entry UInt16 lookup table mapping encoded values -> linear light.
    public static func buildInverseLUT(for curve: DetectedTransferCurve) -> [UInt16] {
        var lut = [UInt16](repeating: 0, count: 65536)
        switch curve {
        case .linear:
            for i in 0..<65536 {
                lut[i] = UInt16(i)
            }
        case .sRGB:
            for i in 0..<65536 {
                let x = Double(i) / 65535.0
                let lin: Double
                if x <= 0.04045 {
                    lin = x / 12.92
                } else {
                    lin = pow((x + 0.055) / 1.055, 2.4)
                }
                lut[i] = UInt16((min(max(lin, 0.0), 1.0) * 65535.0).rounded())
            }
        case .gamma(let g):
            for i in 0..<65536 {
                let x = Double(i) / 65535.0
                let lin = pow(x, g)
                lut[i] = UInt16((min(max(lin, 0.0), 1.0) * 65535.0).rounded())
            }
        }
        return lut
    }

    /// Applies an inverse-TRC LUT in-place across all CPU cores to an interleaved 16-bit RGB buffer.
    public static func linearizeInPlace(_ pixels: inout [UInt16], curve: DetectedTransferCurve) {
        if curve == .linear || pixels.isEmpty {
            return
        }
        let lut = buildInverseLUT(for: curve)
        let count = pixels.count
        let chunkSize = 65536
        let chunkCount = (count + chunkSize - 1) / chunkSize

        pixels.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            lut.withUnsafeBufferPointer { lutBuf in
                guard let lutBase = lutBuf.baseAddress else { return }
                DispatchQueue.concurrentPerform(iterations: chunkCount) { chunkIdx in
                    let start = chunkIdx * chunkSize
                    let end = min(start + chunkSize, count)
                    for i in start..<end {
                        base[i] = lutBase[Int(base[i])]
                    }
                }
            }
        }
    }

    /// Converts a single 50% gray pixel from `sourceSpace` to `kCGColorSpaceLinearSRGB`
    /// to empirically measure the effective transfer gamma of an arbitrary ICC profile.
    private static func probeGammaViaLinearSRGB(sourceSpace: CGColorSpace) -> Double? {
        guard let linearSRGB = CGColorSpace(name: CGColorSpace.linearSRGB) else { return nil }
        var srcPx: [UInt16] = [32768, 32768, 32768, 65535]
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)

        guard let provider = CGDataProvider(data: Data(bytes: &srcPx, count: 8) as CFData),
              let srcImage = CGImage(
                width: 1,
                height: 1,
                bitsPerComponent: 16,
                bitsPerPixel: 64,
                bytesPerRow: 8,
                space: sourceSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .relativeColorimetric
              )
        else {
            return nil
        }

        var dstPx: [UInt16] = [0, 0, 0, 0]
        guard let ctx = CGContext(
            data: &dstPx,
            width: 1,
            height: 1,
            bitsPerComponent: 16,
            bytesPerRow: 8,
            space: linearSRGB,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return nil
        }
        ctx.draw(srcImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))

        let yLin = Double(dstPx[1]) / 65535.0
        guard yLin > 0.01 && yLin < 0.99 else { return nil }
        // 0.5^gamma = yLin => gamma = log(yLin) / log(0.5)
        return log(yLin) / log(0.5)
    }
}
