use crate::color::encode_to_output_space;
use crate::heal::{apply_auto_dust, apply_chroma_denoise, apply_luma_denoise, apply_spot_heals};
use crate::parallel::parallel_for_rows;
use crate::types::{
    AdjustmentParams, CropBox, FilmBaseSample, FilmStockPreset, FilmType, Histogram,
    OutputColorSpace, OutputImage16, PreviewFrame, RawImage,
};

/// Creates a downsampled 16-bit linear proxy (box-filtered) whose longest edge is at most `max_dim`.
pub fn build_proxy(raw: &RawImage, max_dim: u32) -> RawImage {
    let longest = raw.width.max(raw.height);
    if longest <= max_dim || max_dim == 0 {
        return raw.clone();
    }
    let scale = max_dim as f64 / longest as f64;
    let dst_w = ((raw.width as f64 * scale).round() as u32).max(1);
    let dst_h = ((raw.height as f64 * scale).round() as u32).max(1);

    let mut dst_pixels = vec![0u16; (dst_w as usize) * (dst_h as usize) * 3];
    let src_w = raw.width as usize;
    let src_h = raw.height as usize;
    let row_stride = (dst_w as usize) * 3;

    parallel_for_rows(&mut dst_pixels, row_stride, |dy, dst_row| {
        let sy0 = ((dy as f64) / scale).floor() as usize;
        let sy1 = (((dy + 1) as f64) / scale).ceil() as usize;
        let sy1 = sy1.clamp(sy0 + 1, src_h);

        for dx in 0..(dst_w as usize) {
            let sx0 = ((dx as f64) / scale).floor() as usize;
            let sx1 = (((dx + 1) as f64) / scale).ceil() as usize;
            let sx1 = sx1.clamp(sx0 + 1, src_w);

            let mut acc_r: u64 = 0;
            let mut acc_g: u64 = 0;
            let mut acc_b: u64 = 0;
            let mut count: u64 = 0;

            for sy in sy0..sy1 {
                let row_off = sy * src_w;
                for sx in sx0..sx1 {
                    let idx = (row_off + sx) * 3;
                    acc_r += raw.pixels[idx] as u64;
                    acc_g += raw.pixels[idx + 1] as u64;
                    acc_b += raw.pixels[idx + 2] as u64;
                    count += 1;
                }
            }

            let o = dx * 3;
            dst_row[o] = (acc_r / count) as u16;
            dst_row[o + 1] = (acc_g / count) as u16;
            dst_row[o + 2] = (acc_b / count) as u16;
        }
    });

    RawImage {
        width: dst_w,
        height: dst_h,
        dpi: raw.dpi * scale,
        pixels: dst_pixels,
        scanner_name: raw.scanner_name.clone(),
    }
}

/// Samples the film-base transmittance using a median patch centered at normalized `(norm_x, norm_y)`.
/// Using the per-channel median rejects dust specks and grain spikes on the film rebate.
pub fn sample_film_base(
    raw: &RawImage,
    norm_x: f32,
    norm_y: f32,
    half_patch: i32,
) -> FilmBaseSample {
    let cx = (norm_x.clamp(0.0, 1.0) * (raw.width - 1) as f32).round() as i32;
    let cy = (norm_y.clamp(0.0, 1.0) * (raw.height - 1) as f32).round() as i32;
    let r = half_patch.clamp(1, 24);

    let x0 = (cx - r).max(0);
    let x1 = (cx + r).min(raw.width as i32 - 1);
    let y0 = (cy - r).max(0);
    let y1 = (cy + r).min(raw.height as i32 - 1);

    let mut rs = Vec::new();
    let mut gs = Vec::new();
    let mut bs = Vec::new();

    for y in y0..=y1 {
        for x in x0..=x1 {
            let p = raw.pixel_at(x as u32, y as u32);
            rs.push(p[0]);
            gs.push(p[1]);
            bs.push(p[2]);
        }
    }

    if rs.is_empty() {
        return FilmBaseSample::default();
    }

    rs.sort_unstable_by(|a, b| a.total_cmp(b));
    gs.sort_unstable_by(|a, b| a.total_cmp(b));
    bs.sort_unstable_by(|a, b| a.total_cmp(b));
    let mid = rs.len() / 2;

    FilmBaseSample {
        r: rs[mid],
        g: gs[mid],
        b: bs[mid],
    }
    .clamped()
}

/// Extracts a crop box from a `RawImage` into linear `f32` RGB [0.0, 1.0],
/// applying quarter-turn rotation and optional fine straighten angle with bilinear resampling.
pub fn extract_crop_linear(raw: &RawImage, crop: &CropBox) -> (u32, u32, Vec<f32>) {
    let (nx, ny, nw, nh) = crop.clamped_rect();
    let src_x0 = nx as f64 * raw.width as f64;
    let src_y0 = ny as f64 * raw.height as f64;
    let base_w = ((nw as f64 * raw.width as f64).round() as u32).max(1);
    let base_h = ((nh as f64 * raw.height as f64).round() as u32).max(1);

    let q = crop.rotation_quarter_turns % 4;
    let (out_w, out_h) = if q == 1 || q == 3 {
        (base_h, base_w)
    } else {
        (base_w, base_h)
    };

    let cx = src_x0 + (base_w as f64) * 0.5;
    let cy = src_y0 + (base_h as f64) * 0.5;
    let total_angle_rad = ((q as f64) * 90.0 + crop.straighten_degrees as f64).to_radians();
    // Inverse rotation maps output pixel -> source pixel
    let cos_a = (-total_angle_rad).cos();
    let sin_a = (-total_angle_rad).sin();

    let mut out = vec![0.0f32; (out_w as usize) * (out_h as usize) * 3];
    let row_stride = (out_w as usize) * 3;
    let half_ow = (out_w as f64) * 0.5;
    let half_oh = (out_h as f64) * 0.5;

    parallel_for_rows(&mut out, row_stride, |y, row| {
        let dy = (y as f64 + 0.5) - half_oh;
        for x in 0..(out_w as usize) {
            let dx_base = (x as f64 + 0.5) - half_ow;
            let dx = if crop.flip_horizontal { -dx_base } else { dx_base };
            let sx = cx + dx * cos_a - dy * sin_a - 0.5;
            let sy = cy + dx * sin_a + dy * cos_a - 0.5;
            let p = sample_bilinear(raw, sx, sy);
            let o = x * 3;
            row[o] = p[0];
            row[o + 1] = p[1];
            row[o + 2] = p[2];
        }
    });

    (out_w, out_h, out)
}

#[inline]
fn sample_bilinear(raw: &RawImage, sx: f64, sy: f64) -> [f32; 3] {
    let max_x = (raw.width - 1) as f64;
    let max_y = (raw.height - 1) as f64;
    let x = sx.clamp(0.0, max_x);
    let y = sy.clamp(0.0, max_y);

    let x0 = x.floor() as u32;
    let y0 = y.floor() as u32;
    let x1 = (x0 + 1).min(raw.width - 1);
    let y1 = (y0 + 1).min(raw.height - 1);

    let fx = (x - x0 as f64) as f32;
    let fy = (y - y0 as f64) as f32;

    let p00 = raw.pixel_at(x0, y0);
    let p10 = raw.pixel_at(x1, y0);
    let p01 = raw.pixel_at(x0, y1);
    let p11 = raw.pixel_at(x1, y1);

    let w00 = (1.0 - fx) * (1.0 - fy);
    let w10 = fx * (1.0 - fy);
    let w01 = (1.0 - fx) * fy;
    let w11 = fx * fy;

    [
        p00[0] * w00 + p10[0] * w10 + p01[0] * w01 + p11[0] * w11,
        p00[1] * w00 + p10[1] * w10 + p01[1] * w01 + p11[1] * w11,
        p00[2] * w00 + p10[2] * w10 + p01[2] * w01 + p11[2] * w11,
    ]
}

/// Core deterministic film transform on a single linear RGB pixel.
/// Used identically for both proxy preview and full-resolution 16-bit export.
#[inline]
pub fn transform_pixel_linear(
    raw_linear: [f32; 3],
    film_type: FilmType,
    stock_preset: FilmStockPreset,
    base: FilmBaseSample,
    adj: &AdjustmentParams,
) -> [f32; 3] {
    let sens = stock_preset.sensitometry();
    let ev_gain = 2.0f32.powf(adj.exposure_ev.clamp(-5.0, 5.0));
    let contrast = (adj.contrast * sens.contrast_bias).clamp(0.3, 2.5);

    // Warmth & tint white-balance multipliers in linear space
    let warmth = (adj.warmth + sens.warmth_bias).clamp(-1.0, 1.0);
    let tint = (adj.tint + sens.tint_bias).clamp(-1.0, 1.0);
    let wb_r = 2.0f32.powf(warmth * 0.45 + tint * 0.20);
    let wb_g = 2.0f32.powf(-tint * 0.30);
    let wb_b = 2.0f32.powf(-warmth * 0.45 + tint * 0.20);

    let mut rgb = match film_type {
        FilmType::C41ColorNegative | FilmType::BlackAndWhiteNegative => {
            let b = base.clamped();
            // 1. Film-base neutralization (relative transmittance)
            let t_r = (raw_linear[0] / b.r).clamp(1e-4, 1.0);
            let t_g = (raw_linear[1] / b.g).clamp(1e-4, 1.0);
            let t_b = (raw_linear[2] / b.b).clamp(1e-4, 1.0);

            // 2. Optical density D = -log10(T), scaled by stock-specific dye gradient ratios
            let d_r = -t_r.log10() * sens.channel_density_scales[0];
            let d_g = -t_g.log10() * sens.channel_density_scales[1];
            let d_b = -t_b.log10() * sens.channel_density_scales[2];

            // 3. Logarithmic density inversion to linear positive light
            let inv_slope = sens.inv_slope_base * contrast;
            let pivot_d = 0.45f32;
            let mid_gray = 0.18f32;

            let p_r = mid_gray * 10.0f32.powf((d_r - pivot_d) * inv_slope) * ev_gain * wb_r;
            let p_g = mid_gray * 10.0f32.powf((d_g - pivot_d) * inv_slope) * ev_gain * wb_g;
            let p_b = mid_gray * 10.0f32.powf((d_b - pivot_d) * inv_slope) * ev_gain * wb_b;

            // Smooth filmic highlight shoulder to prevent harsh digital clipping
            let shoulder = |x: f32| -> f32 {
                let v = x.max(0.0);
                if v <= 0.85 {
                    v
                } else {
                    0.85 + (v - 0.85) / (1.0 + (v - 0.85) / 0.15)
                }
            };

            let mut pos = [shoulder(p_r), shoulder(p_g), shoulder(p_b)];
            if film_type == FilmType::BlackAndWhiteNegative {
                let luma = 0.2126 * pos[0] + 0.7152 * pos[1] + 0.0722 * pos[2];
                pos = [luma, luma, luma];
            }
            pos
        }
        FilmType::E6Positive => {
            // Bypass negative inversion; apply exposure, white balance, and contrast around 18% gray
            let pivot = 0.18f32;
            let apply_pos = |v: f32, wb: f32| -> f32 {
                let scaled = (v * ev_gain * wb).max(1e-5);
                let contrasted = pivot * (scaled / pivot).powf(contrast);
                contrasted.clamp(0.0, 1.0)
            };
            [
                apply_pos(raw_linear[0], wb_r),
                apply_pos(raw_linear[1], wb_g),
                apply_pos(raw_linear[2], wb_b),
            ]
        }
    };

    // 4. Per-channel levels (R, G, B) followed by Master levels
    rgb[0] = adj.levels.master.apply(adj.levels.red.apply(rgb[0]));
    rgb[1] = adj.levels.master.apply(adj.levels.green.apply(rgb[1]));
    rgb[2] = adj.levels.master.apply(adj.levels.blue.apply(rgb[2]));
    rgb
}

/// Runs the complete pipeline on a linear `f32` buffer (crop-extracted or full strip),
/// mutating it in-place into encoded output-space RGB [0.0, 1.0].
pub fn run_pipeline_in_place(
    buf: &mut [f32],
    width: u32,
    height: u32,
    film_type: FilmType,
    stock_preset: FilmStockPreset,
    strip_base: FilmBaseSample,
    adj: &AdjustmentParams,
    output_space: OutputColorSpace,
) {
    // 1. Dust & scratch healing in raw linear space (before log amplification)
    if adj.auto_dust_enabled {
        apply_auto_dust(buf, width, height, adj.auto_dust_sensitivity);
    }
    if !adj.spot_heals.is_empty() {
        apply_spot_heals(buf, width, height, &adj.spot_heals);
    }

    let effective_base = adj.film_base_override.unwrap_or(strip_base);
    let row_stride = (width as usize) * 3;

    // 2. Neutralization, log density inversion, and levels in linear space
    parallel_for_rows(buf, row_stride, |_y, row| {
        for px in row.chunks_exact_mut(3) {
            let linear_out = transform_pixel_linear(
                [px[0], px[1], px[2]],
                film_type,
                stock_preset,
                effective_base,
                adj,
            );
            px[0] = linear_out[0];
            px[1] = linear_out[1];
            px[2] = linear_out[2];
        }
    });

    // 3. Optional YCbCr chroma & bilateral luma noise reduction
    if adj.chroma_denoise > 0.001 {
        apply_chroma_denoise(buf, width, height, adj.chroma_denoise);
    }
    if adj.luma_denoise > 0.001 {
        apply_luma_denoise(buf, width, height, adj.luma_denoise);
    }

    // 4. Output color space encoding
    parallel_for_rows(buf, row_stride, |_y, row| {
        for px in row.chunks_exact_mut(3) {
            let encoded = encode_to_output_space([px[0], px[1], px[2]], output_space);
            px[0] = encoded[0];
            px[1] = encoded[1];
            px[2] = encoded[2];
        }
    });
}

/// Renders an 8-bit RGBA preview + 256-bin histogram from an encoded `f32` RGB buffer.
pub fn pack_preview_rgba(encoded: &[f32], width: u32, height: u32) -> PreviewFrame {
    let pixel_count = (width as usize) * (height as usize);
    let mut rgba = vec![255u8; pixel_count * 4];
    let mut hist = Histogram::default();

    for i in 0..pixel_count {
        let s = i * 3;
        let d = i * 4;
        let r = (encoded[s].clamp(0.0, 1.0) * 255.0).round() as u8;
        let g = (encoded[s + 1].clamp(0.0, 1.0) * 255.0).round() as u8;
        let b = (encoded[s + 2].clamp(0.0, 1.0) * 255.0).round() as u8;
        let luma = (0.2126 * r as f32 + 0.7152 * g as f32 + 0.0722 * b as f32).round() as u8;

        rgba[d] = r;
        rgba[d + 1] = g;
        rgba[d + 2] = b;
        rgba[d + 3] = 255;

        hist.red[r as usize] += 1;
        hist.green[g as usize] += 1;
        hist.blue[b as usize] += 1;
        hist.luma[luma as usize] += 1;
    }

    PreviewFrame {
        width,
        height,
        rgba,
        histogram: hist,
    }
}

/// Renders a full-resolution 16-bit RGB `OutputImage16` for a specific crop box.
pub fn render_crop_16bit(
    raw: &RawImage,
    crop: &CropBox,
    film_type: FilmType,
    stock_preset: FilmStockPreset,
    strip_base: FilmBaseSample,
    output_space: OutputColorSpace,
) -> OutputImage16 {
    let (w, h, mut linear) = extract_crop_linear(raw, crop);
    run_pipeline_in_place(
        &mut linear,
        w,
        h,
        film_type,
        stock_preset,
        strip_base,
        &crop.adjustments,
        output_space,
    );

    let mut pixels = vec![0u16; (w as usize) * (h as usize) * 3];
    let row_stride = (w as usize) * 3;
    parallel_for_rows(&mut pixels, row_stride, |y, row| {
        let src_start = y * row_stride;
        for i in 0..row_stride {
            row[i] = (linear[src_start + i].clamp(0.0, 1.0) * 65535.0).round() as u16;
        }
    });

    OutputImage16 {
        width: w,
        height: h,
        dpi: raw.dpi,
        pixels,
        color_space: output_space,
    }
}
