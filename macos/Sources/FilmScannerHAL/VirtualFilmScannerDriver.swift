import CoreGraphics
import Foundation
import ImageIO

/// Layer 1 Virtual Scanner Driver for deterministic hardware-free development, testing, and demo.
/// Emits the exact same 16-bit linear `RawScanBuffer` contract as `Plustek7200SANEDriver` and
/// `EpsonV550ICADriver`.
///
/// Supports two modes:
/// 1. Synthetic 120 Medium Format C-41 strip (3 frames of 6x6 with authentic C-41 orange mask
///    rebate, distinct color/exposure frames, and injected dust specks & hairline scratches).
/// 2. Loading an external 16-bit linear TIFF file from disk.
public final class VirtualFilmScannerDriver: ScannerDriver, @unchecked Sendable {
    public let kind: ScannerDriverKind = .virtualStrip

    public let capabilities = ScannerCapabilities(
        driverKind: .virtualStrip,
        supportedDPIs: [600, 1200, 2400, 3200],
        maxOpticalDPI: 3200,
        supportsTransparencyUnit: true,
        maxAreaMM: .film120Strip
    )

    public static let synthetic120DeviceID = "virtual:c41-120-strip"

    public init() {}

    public func discoverDevices() async -> [DiscoveredScanner] {
        [
            DiscoveredScanner(
                id: Self.synthetic120DeviceID,
                name: "Virtual 120 Film Strip",
                driverKind: .virtualStrip,
                isAvailable: true,
                statusDetail: "Synthetic 16-bit linear 120 strip (follows selected Film Type)"
            ),
        ]
    }

    public func scan(
        deviceID: String,
        parameters: ScanParameters,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> RawScanBuffer {
        // Scale resolution cleanly based on DPI (keeps virtual scans fast while realistic)
        let scale = max(1, min(parameters.dpi / 600, 4))
        let width = 1200 * scale / 2
        let height = 420 * scale / 2

        progress?(0.15)
        let isE6 = !parameters.isNegativeFilm
        let isBW = parameters.isNegativeFilm && parameters.isMonochromeFilm

        let pixels = Self.generateSynthetic120Strip(
            width: width,
            height: height,
            isBW: isBW,
            isE6: isE6
        )
        progress?(1.0)

        let name: String
        let details: String
        if isE6 {
            name = "Virtual E-6 Slide Strip"
            details = "16-bit linear E-6 transparency (\(width)x\(height))"
        } else if isBW {
            name = "Virtual B&W 120 Strip"
            details = "16-bit linear B&W negative (\(width)x\(height))"
        } else {
            name = "Virtual C-41 120 Strip"
            details = "16-bit linear C-41 negative w/ orange mask (\(width)x\(height))"
        }

        return try RawScanBuffer(
            width: width,
            height: height,
            dpi: Double(parameters.dpi),
            pixels: pixels,
            scannerName: name,
            driverKind: .virtualStrip,
            linearizationAudit: .syntheticLinear(details: details)
        )
    }

    public func cancel() async {}

    /// Loads a local 16-bit linear TIFF file through the HAL contract (linearizing if needed).
    public func loadTIFFFile(at url: URL) throws -> RawScanBuffer {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else {
            throw ScannerError.scanFailed("Could not open TIFF file at \(url.path)")
        }
        return try EpsonV550ICADriver.extractLinearRawBuffer(
            from: cgImage,
            dpi: 3200.0,
            scannerName: url.lastPathComponent
        )
    }

    /// Generates a physically plausible 16-bit linear 120 film strip with 3 square 6x6 frames,
    /// realistic C-41 orange mask base transmittance, per-frame scenes, and dust/scratch defects.
    public static func generateSynthetic120Strip(
        width: Int,
        height: Int,
        isBW: Bool,
        isE6: Bool
    ) -> [UInt16] {
        var pixels = [UInt16](repeating: 0, count: width * height * 3)

        // Authentic C-41 orange mask transmittance vs neutral B&W base
        let baseR: Double = isE6 ? 0.04 : (isBW ? 0.82 : 0.79)
        let baseG: Double = isE6 ? 0.04 : (isBW ? 0.82 : 0.37)
        let baseB: Double = isE6 ? 0.04 : (isBW ? 0.80 : 0.17)

        // 3 frames horizontally across the strip with film rebate borders
        let marginY = Int(Double(height) * 0.11)
        let frameH = height - 2 * marginY
        let frameW = frameH // 6x6 square frames
        let totalFramesW = frameW * 3
        let gapX = max(8, (width - totalFramesW) / 4)

        let frameXStarts = [
            gapX,
            gapX * 2 + frameW,
            gapX * 3 + frameW * 2,
        ]

        for y in 0..<height {
            for x in 0..<width {
                var rLin = baseR
                var gLin = baseG
                var bLin = baseB

                // Determine if (x, y) lies inside one of the 3 frames
                if y >= marginY && y < marginY + frameH {
                    let v = Double(y - marginY) / Double(max(frameH - 1, 1))
                    for (frameIdx, fx0) in frameXStarts.enumerated() {
                        if x >= fx0 && x < fx0 + frameW {
                            let u = Double(x - fx0) / Double(max(frameW - 1, 1))
                            let (pr, pg, pb) = syntheticScenePositive(frame: frameIdx, u: u, v: v, isBW: isBW)

                            if isE6 {
                                rLin = pr
                                gLin = pg
                                bLin = pb
                            } else {
                                // Forward film negative physics:
                                // D = pivot + log10(P / 0.18) / 1.55, T = 10^(-D), Raw = Base * T
                                let toRaw = { (pos: Double, base: Double) -> Double in
                                    let p = max(pos, 0.005)
                                    let density = max(0.05, 0.45 + log10(p / 0.18) / 1.55)
                                    return base * pow(10.0, -density)
                                }
                                rLin = toRaw(pr, baseR)
                                gLin = toRaw(pg, baseG)
                                bLin = toRaw(pb, baseB)
                            }
                            break
                        }
                    }
                }

                // Subtle deterministic film grain
                let hash = ((x &* 73856093) ^ (y &* 19349663)) & 0xFF
                let grain = (Double(hash) / 255.0 - 0.5) * 0.004
                let idx = (y * width + x) * 3
                pixels[idx] = UInt16((min(max(rLin + grain, 0.0), 1.0) * 65535.0).rounded())
                pixels[idx + 1] = UInt16((min(max(gLin + grain, 0.0), 1.0) * 65535.0).rounded())
                pixels[idx + 2] = UInt16((min(max(bLin + grain, 0.0), 1.0) * 65535.0).rounded())
            }
        }

        // Inject realistic dust specks & a short hairline scratch in Frame 1 & Frame 2
        // (dark opaque dust on film blocks scanner light -> near-zero raw transmittance)
        let dustSpots: [(Int, Int, Int)] = [
            (frameXStarts[0] + frameW / 3, marginY + frameH / 3, 2),
            (frameXStarts[0] + (frameW * 2) / 3, marginY + (frameH * 3) / 5, 1),
            (frameXStarts[1] + frameW / 2, marginY + frameH / 4, 2),
            (frameXStarts[2] + frameW / 2, marginY + frameH / 2, 1),
        ]
        for (cx, cy, rad) in dustSpots {
            for dy in -rad...rad {
                for dx in -rad...rad where dx * dx + dy * dy <= rad * rad {
                    let px = cx + dx
                    let py = cy + dy
                    if px >= 0 && px < width && py >= 0 && py < height {
                        let idx = (py * width + px) * 3
                        pixels[idx] = 220
                        pixels[idx + 1] = 180
                        pixels[idx + 2] = 150
                    }
                }
            }
        }

        return pixels
    }

    /// Generates three distinct linear positive scenes across the 3 frames of a 120 strip:
    /// - Frame 0: Golden-hour desert sunset landscape (sky gradient, warm sun, terracotta dunes)
    /// - Frame 1: Studio ColorChecker-style 4x3 calibration chart (great for verifying orange mask removal)
    /// - Frame 2: Coastal seascape with neutral gray rock, teal water, and bright clouds
    private static func syntheticScenePositive(
        frame: Int,
        u: Double,
        v: Double,
        isBW: Bool
    ) -> (Double, Double, Double) {
        let rgb: (Double, Double, Double)
        switch frame {
        case 0:
            // Sunset landscape
            if v < 0.58 {
                let t = v / 0.58
                // Deep cobalt top -> warm amber horizon
                let r = 0.06 + 0.52 * pow(t, 1.5)
                let g = 0.10 + 0.24 * pow(t, 1.3)
                let b = 0.34 - 0.18 * t
                // Sun disc
                let dx = u - 0.68
                let dy = v - 0.36
                let sun = exp(-(dx * dx + dy * dy) / 0.0045)
                rgb = (min(r + sun * 0.75, 0.92), min(g + sun * 0.55, 0.85), min(b + sun * 0.20, 0.65))
            } else {
                // Terracotta sand dune silhouette
                let hill = 0.58 + 0.05 * sin(u * 6.283 + 0.6)
                if v < hill {
                    rgb = (0.35, 0.22, 0.14)
                } else {
                    let t = (v - hill) / (1.0 - hill)
                    rgb = (0.28 - 0.14 * t, 0.15 - 0.08 * t, 0.08 - 0.04 * t)
                }
            }
        case 1:
            // 4x3 ColorChecker calibration grid on neutral 18% gray matte
            let col = min(Int(u * 4.0), 3)
            let row = min(Int(v * 3.0), 2)
            let cellU = (u * 4.0) - Double(col)
            let cellV = (v * 3.0) - Double(row)
            if cellU < 0.10 || cellU > 0.90 || cellV < 0.10 || cellV > 0.90 {
                rgb = (0.04, 0.04, 0.04) // dark chart border
            } else {
                let patches: [(Double, Double, Double)] = [
                    (0.18, 0.10, 0.07), (0.50, 0.29, 0.21), (0.12, 0.22, 0.38), (0.11, 0.20, 0.08),
                    (0.24, 0.21, 0.42), (0.14, 0.45, 0.40), (0.58, 0.21, 0.05), (0.08, 0.13, 0.40),
                    (0.50, 0.09, 0.12), (0.72, 0.72, 0.72), (0.18, 0.18, 0.18), (0.03, 0.03, 0.03),
                ]
                rgb = patches[row * 4 + col]
            }
        default:
            // Coastal seascape
            if v < 0.48 {
                let t = v / 0.48
                let cloud = 0.18 * exp(-pow((u - 0.35) / 0.22, 2.0) - pow((v - 0.24) / 0.08, 2.0))
                rgb = (0.16 + 0.18 * t + cloud, 0.28 + 0.16 * t + cloud, 0.52 + 0.10 * t + cloud)
            } else if v < 0.78 {
                let t = (v - 0.48) / 0.30
                let wave = 0.02 * sin(u * 28.0 + v * 40.0)
                rgb = (0.04 + wave, 0.18 + 0.08 * t + wave, 0.28 + 0.06 * t + wave)
            } else {
                // Wet sand foreground
                rgb = (0.24, 0.20, 0.15)
            }
        }

        if isBW {
            let luma = 0.2126 * rgb.0 + 0.7152 * rgb.1 + 0.0722 * rgb.2
            return (luma, luma, luma)
        }
        return rgb
    }
}
