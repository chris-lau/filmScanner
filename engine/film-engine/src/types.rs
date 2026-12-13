use std::fmt;

/// Canonical 16-bit linear RGB image buffer ingested from Layer 1 (HAL).
/// Pixels are interleaved [R, G, B, R, G, B, ...] in 0..=65535 linear light.
#[derive(Clone, Debug)]
pub struct RawImage {
    pub width: u32,
    pub height: u32,
    pub dpi: f64,
    pub pixels: Vec<u16>,
    pub scanner_name: String,
}

impl RawImage {
    pub fn new(
        width: u32,
        height: u32,
        dpi: f64,
        pixels: Vec<u16>,
        scanner_name: impl Into<String>,
    ) -> Result<Self, EngineError> {
        let expected = (width as usize)
            .checked_mul(height as usize)
            .and_then(|n| n.checked_mul(3))
            .ok_or_else(|| EngineError::InvalidInput("Image dimensions overflow".into()))?;
        if width == 0 || height == 0 {
            return Err(EngineError::InvalidInput(
                "Image width and height must be non-zero".into(),
            ));
        }
        if pixels.len() != expected {
            return Err(EngineError::InvalidInput(format!(
                "Expected {} u16 samples ({}x{}x3), got {}",
                expected,
                width,
                height,
                pixels.len()
            )));
        }
        Ok(Self {
            width,
            height,
            dpi: if dpi.is_finite() && dpi > 0.0 {
                dpi
            } else {
                3200.0
            },
            pixels,
            scanner_name: scanner_name.into(),
        })
    }

    #[inline]
    pub fn pixel_at(&self, x: u32, y: u32) -> [f32; 3] {
        let idx = ((y as usize) * (self.width as usize) + (x as usize)) * 3;
        [
            self.pixels[idx] as f32 / 65535.0,
            self.pixels[idx + 1] as f32 / 65535.0,
            self.pixels[idx + 2] as f32 / 65535.0,
        ]
    }
}

/// Supported film emulsions / inversion modes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum FilmType {
    C41ColorNegative = 0,
    BlackAndWhiteNegative = 1,
    E6Positive = 2,
}

impl Default for FilmType {
    fn default() -> Self {
        Self::C41ColorNegative
    }
}

/// Sensitometric film stock presets derived from manufacturer datasheets and open-source
/// negative inversion profiles.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum FilmStockPreset {
    Generic = 0,
    KodakGold200 = 1,
    KodakUltraMax400 = 2,
    KodakEktar100 = 3,
    KodakPortra400 = 4,
    FujiSuperia400 = 5,
    IlfordHP5Plus = 6,
}

impl Default for FilmStockPreset {
    fn default() -> Self {
        Self::Generic
    }
}

/// Per-stock sensitometric tuning applied during log density inversion.
#[derive(Clone, Copy, Debug)]
pub struct StockSensitometry {
    /// Base inverse density slope (1 / film_gamma).
    pub inv_slope_base: f32,
    /// Per-channel optical density multipliers [R, G, B] to align dye layer gradients.
    pub channel_density_scales: [f32; 3],
    /// Contrast multiplier applied on top of user contrast slider.
    pub contrast_bias: f32,
    /// Subtle warmth shift applied on top of user warmth slider.
    pub warmth_bias: f32,
    /// Subtle tint shift applied on top of user tint slider.
    pub tint_bias: f32,
}

impl FilmStockPreset {
    pub fn from_u32(v: u32) -> Self {
        match v {
            1 => Self::KodakGold200,
            2 => Self::KodakUltraMax400,
            3 => Self::KodakEktar100,
            4 => Self::KodakPortra400,
            5 => Self::FujiSuperia400,
            6 => Self::IlfordHP5Plus,
            _ => Self::Generic,
        }
    }

    pub fn sensitometry(self) -> StockSensitometry {
        match self {
            Self::Generic => StockSensitometry {
                inv_slope_base: 1.55,
                channel_density_scales: [1.0, 1.0, 1.0],
                contrast_bias: 1.0,
                warmth_bias: 0.0,
                tint_bias: 0.0,
            },
            // Kodak Pub E-7022: warm consumer contrast, rich golds/reds
            Self::KodakGold200 => StockSensitometry {
                inv_slope_base: 1.55,
                channel_density_scales: [1.02, 0.96, 0.88],
                contrast_bias: 1.08,
                warmth_bias: 0.08,
                tint_bias: 0.01,
            },
            // Kodak Pub E-7023: punchy 400-speed consumer curve
            Self::KodakUltraMax400 => StockSensitometry {
                inv_slope_base: 1.58,
                channel_density_scales: [1.00, 0.94, 0.86],
                contrast_bias: 1.12,
                warmth_bias: 0.02,
                tint_bias: -0.02,
            },
            // Kodak Ektar 100: density balance ratios (1.0, 0.807, 0.579) + high saturation/contrast
            Self::KodakEktar100 => StockSensitometry {
                inv_slope_base: 1.60,
                channel_density_scales: [1.00, 0.807, 0.579],
                contrast_bias: 1.15,
                warmth_bias: 0.03,
                tint_bias: 0.0,
            },
            // Kodak Portra 400: gentle highlight roll-off, natural skin tones
            Self::KodakPortra400 => StockSensitometry {
                inv_slope_base: 1.48,
                channel_density_scales: [1.00, 0.96, 0.90],
                contrast_bias: 0.96,
                warmth_bias: 0.04,
                tint_bias: 0.01,
            },
            // Fujicolor Superia X-TRA 400 (Pub AF3-0217E): wide latitude, cooler cyan-green shadow bias
            Self::FujiSuperia400 => StockSensitometry {
                inv_slope_base: 1.52,
                channel_density_scales: [0.95, 1.00, 0.93],
                contrast_bias: 1.02,
                warmth_bias: -0.06,
                tint_bias: -0.05,
            },
            // Ilford HP5 Plus 400 datasheet: Contrast Index ~0.63 -> inv_slope = 1 / 0.63 = 1.59
            Self::IlfordHP5Plus => StockSensitometry {
                inv_slope_base: 1.59,
                channel_density_scales: [1.0, 1.0, 1.0],
                contrast_bias: 1.04,
                warmth_bias: 0.0,
                tint_bias: 0.0,
            },
        }
    }
}

/// Linear transmittance sampled from the unexposed film base / rebate border.
/// Values are in (0.0, 1.0]. For typical C-41 orange mask: R ~ 0.78, G ~ 0.36, B ~ 0.16.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct FilmBaseSample {
    pub r: f32,
    pub g: f32,
    pub b: f32,
}

impl Default for FilmBaseSample {
    fn default() -> Self {
        Self {
            r: 0.80,
            g: 0.38,
            b: 0.18,
        }
    }
}

impl FilmBaseSample {
    pub fn clamped(self) -> Self {
        Self {
            r: self.r.clamp(0.002, 1.0),
            g: self.g.clamp(0.002, 1.0),
            b: self.b.clamp(0.002, 1.0),
        }
    }
}

/// Levels control for a single channel (normalized 0.0..=1.0).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ChannelLevels {
    pub black_point: f32,
    pub white_point: f32,
    /// Midtone gamma: 1.0 = neutral, >1.0 brightens midtones, <1.0 darkens.
    pub gamma: f32,
}

impl Default for ChannelLevels {
    fn default() -> Self {
        Self {
            black_point: 0.0,
            white_point: 1.0,
            gamma: 1.0,
        }
    }
}

impl ChannelLevels {
    #[inline]
    pub fn apply(&self, v: f32) -> f32 {
        let bp = self.black_point.clamp(0.0, 0.99);
        let wp = self.white_point.clamp(bp + 0.005, 1.0);
        let t = ((v - bp) / (wp - bp)).clamp(0.0, 1.0);
        let g = self.gamma.clamp(0.1, 5.0);
        t.powf(1.0 / g)
    }
}

/// Master + per-channel levels.
#[derive(Clone, Copy, Debug, PartialEq, Default)]
pub struct PerChannelLevels {
    pub master: ChannelLevels,
    pub red: ChannelLevels,
    pub green: ChannelLevels,
    pub blue: ChannelLevels,
}

/// Non-destructive manual dust/scratch spot-heal operation in normalized [0..1] crop coordinates.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SpotHealOp {
    /// Center X in normalized crop coordinates [0.0, 1.0].
    pub x: f32,
    /// Center Y in normalized crop coordinates [0.0, 1.0].
    pub y: f32,
    /// Radius relative to crop longest edge (e.g., 0.008 = 0.8% of frame).
    pub radius: f32,
}

/// Per-frame adjustment parameters.
#[derive(Clone, Debug, PartialEq)]
pub struct AdjustmentParams {
    /// Exposure compensation in stops (-4.0 .. +4.0).
    pub exposure_ev: f32,
    /// S-curve / density contrast multiplier (0.5 .. 2.0, default 1.0).
    pub contrast: f32,
    /// Color temperature / warmth shift (-1.0 .. +1.0).
    pub warmth: f32,
    /// Green-magenta tint shift (-1.0 .. +1.0).
    pub tint: f32,
    /// Per-channel levels.
    pub levels: PerChannelLevels,
    /// Optional per-frame override for film base sample. If None, uses strip-level sample.
    pub film_base_override: Option<FilmBaseSample>,
    /// Enable automated dust/scratch detection and healing pass.
    pub auto_dust_enabled: bool,
    /// Sensitivity for auto-dust pass (0.0 .. 1.0, default 0.5).
    pub auto_dust_sensitivity: f32,
    /// Chroma noise reduction strength (0.0 .. 1.0, default 0.0).
    pub chroma_denoise: f32,
    /// Edge-preserving luminance noise reduction strength (0.0 .. 1.0, default 0.0).
    pub luma_denoise: f32,
    /// Non-destructive manual spot-heal ops in normalized crop coordinates.
    pub spot_heals: Vec<SpotHealOp>,
}

impl Default for AdjustmentParams {
    fn default() -> Self {
        Self {
            exposure_ev: 0.0,
            contrast: 1.0,
            warmth: 0.0,
            tint: 0.0,
            levels: PerChannelLevels::default(),
            film_base_override: None,
            auto_dust_enabled: false,
            auto_dust_sensitivity: 0.5,
            chroma_denoise: 0.0,
            luma_denoise: 0.0,
            spot_heals: Vec::new(),
        }
    }
}

/// A crop box on a film strip in normalized [0.0, 1.0] strip coordinates.
#[derive(Clone, Debug, PartialEq)]
pub struct CropBox {
    pub id: u32,
    pub label: String,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
    /// Clockwise quarter-turn rotation: 0, 90, 180, or 270.
    pub rotation_quarter_turns: u8,
    /// Fine straighten angle in degrees (-15.0 .. +15.0).
    pub straighten_degrees: f32,
    /// Horizontal mirror flip (useful when film is scanned emulsion-side inverted).
    pub flip_horizontal: bool,
    pub adjustments: AdjustmentParams,
}

impl CropBox {
    pub fn clamped_rect(&self) -> (f32, f32, f32, f32) {
        let x = self.x.clamp(0.0, 0.99);
        let y = self.y.clamp(0.0, 0.99);
        let w = self.width.clamp(0.01, 1.0 - x);
        let h = self.height.clamp(0.01, 1.0 - y);
        (x, y, w, h)
    }
}

/// Output color space for preview and 16-bit TIFF export.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum OutputColorSpace {
    SRGB = 0,
    DisplayP3 = 1,
    AdobeRGB = 2,
}

impl Default for OutputColorSpace {
    fn default() -> Self {
        Self::DisplayP3
    }
}

/// TIFF compression mode.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum TiffCompression {
    None = 0,
    Lzw = 1,
}

impl Default for TiffCompression {
    fn default() -> Self {
        Self::Lzw
    }
}

/// 256-bin R, G, B, and Luma histograms computed by the engine.
#[derive(Clone, Debug)]
pub struct Histogram {
    pub red: [u32; 256],
    pub green: [u32; 256],
    pub blue: [u32; 256],
    pub luma: [u32; 256],
}

impl Default for Histogram {
    fn default() -> Self {
        Self {
            red: [0; 256],
            green: [0; 256],
            blue: [0; 256],
            luma: [0; 256],
        }
    }
}

/// Rendered 8-bit RGBA preview buffer returned to the UI layer.
#[derive(Clone, Debug)]
pub struct PreviewFrame {
    pub width: u32,
    pub height: u32,
    pub rgba: Vec<u8>,
    pub histogram: Histogram,
}

/// Rendered 16-bit RGB image ready for TIFF encoding.
#[derive(Clone, Debug)]
pub struct OutputImage16 {
    pub width: u32,
    pub height: u32,
    pub dpi: f64,
    pub pixels: Vec<u16>,
    pub color_space: OutputColorSpace,
}

/// Template metadata used to expand batch export filenames.
#[derive(Clone, Debug)]
pub struct ExportTemplateContext {
    pub roll: String,
    pub stock: String,
    pub scanner: String,
    pub date: String,
}

/// Configuration for batch 16-bit TIFF export.
#[derive(Clone, Debug)]
pub struct ExportConfig {
    pub output_dir: String,
    pub naming_template: String,
    pub color_space: OutputColorSpace,
    pub compression: TiffCompression,
    pub context: ExportTemplateContext,
}

/// Result for a single exported crop frame.
#[derive(Clone, Debug)]
pub struct ExportedFile {
    pub crop_id: u32,
    pub frame_index: usize,
    pub path: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Clone, Debug)]
pub enum EngineError {
    InvalidInput(String),
    CropNotFound(u32),
    Io(String),
    TiffDecode(String),
}

impl fmt::Display for EngineError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            EngineError::InvalidInput(msg) => write!(f, "Invalid input: {}", msg),
            EngineError::CropNotFound(id) => write!(f, "Crop box {} not found", id),
            EngineError::Io(msg) => write!(f, "I/O error: {}", msg),
            EngineError::TiffDecode(msg) => write!(f, "TIFF decode error: {}", msg),
        }
    }
}

impl std::error::Error for EngineError {}
