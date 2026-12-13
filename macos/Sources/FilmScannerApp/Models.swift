import FilmEngineBridge
import Foundation

public enum CanvasTool: String, CaseIterable, Identifiable {
    case crop = "Crop"
    case eyedropper = "Eyedropper"
    case whiteBalance = "WB Picker"
    case spotHeal = "Spot Heal"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .crop: return "crop"
        case .eyedropper: return "eyedropper"
        case .whiteBalance: return "circle.lefthalf.filled"
        case .spotHeal: return "bandage"
        }
    }
}

public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case tiff16 = "16-bit TIFF"
    case jpeg = "JPEG (sRGB)"
    case tiffAndJpeg = "TIFF + JPEG"

    public var id: String { rawValue }
}

public enum CanvasViewMode: String, CaseIterable, Identifiable, Sendable {
    case fullStrip = "Full Strip"
    case focusedFrame = "Focused Frame"

    public var id: String { rawValue }
}

public enum AspectRatioPreset: String, CaseIterable, Identifiable {
    case free = "Free"
    case medium6x6 = "6×6"
    case medium6x45 = "6×4.5"
    case medium6x7 = "6×7"
    case medium6x9 = "6×9"
    case full35mm = "35mm (3:2)"

    public var id: String { rawValue }

    /// Frame length along the strip divided by frame width across the strip (`0` = freeform).
    public var alongToAcrossRatio: Float {
        switch self {
        case .free: return 0.0
        case .medium6x6: return 1.0
        case .medium6x45: return 4.5 / 6.0
        case .medium6x7: return 7.0 / 6.0
        case .medium6x9: return 9.0 / 6.0
        case .full35mm: return 1.5
        }
    }

    /// Target normalized `width / height` in image space, adapting to strip orientation
    /// (vertical TPU strip vs horizontal strip). Returns `nil` for `.free`.
    public func normalizedAspect(imageWidth: Int, imageHeight: Int) -> Double? {
        guard alongToAcrossRatio > 0 else { return nil }
        let w = Double(max(imageWidth, 1))
        let h = Double(max(imageHeight, 1))
        let isVerticalStrip = h > w
        let pixelRatio = isVerticalStrip
            ? (1.0 / Double(alongToAcrossRatio))
            : Double(alongToAcrossRatio)
        let imgAspect = w / h
        return pixelRatio / imgAspect
    }
}

public enum InspectorTab: String, CaseIterable, Identifiable, Sendable {
    case adjust = "Adjust"
    case export = "Batch Export"

    public var id: String { rawValue }
}

public enum LevelsChannelTab: String, CaseIterable, Identifiable {
    case master = "Master"
    case red = "R"
    case green = "G"
    case blue = "B"

    public var id: String { rawValue }
}

/// UI-side mirror of a crop box managed by Layer 2 (`FilmEngineSession`).
public struct CropBoxModel: Identifiable, Equatable {
    public let id: UInt32
    public var label: String
    /// Normalized [0, 1] coordinates on the strip.
    public var x: Float
    public var y: Float
    public var width: Float
    public var height: Float
    public var rotationQuarterTurns: UInt8 = 0
    public var straightenDegrees: Float = 0.0
    public var flipHorizontal: Bool = false
    public var adjustments = AdjustmentParams()
    public var spotHealCount: Int = 0
    public var spotHeals: [SpotHealOp] = []
}
