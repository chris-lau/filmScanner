pub mod color;
pub mod heal;
pub mod parallel;
pub mod pipeline;
pub mod template;
pub mod tiff_io;
pub mod types;

use std::fs;
use std::path::PathBuf;

use crate::pipeline::{
    build_proxy, extract_crop_linear, pack_preview_rgba, render_crop_16bit, run_pipeline_in_place,
    sample_film_base,
};
use crate::template::expand_naming_template;
use crate::tiff_io::{write_raw_tiff_16bit, write_tiff_16bit};
use crate::types::{
    AdjustmentParams, CropBox, EngineError, ExportConfig, ExportedFile, FilmBaseSample,
    FilmStockPreset, FilmType, OutputColorSpace, PreviewFrame, RawImage, SpotHealOp,
    TiffCompression,
};

/// Maximum longest-edge dimension for the interactive 16-bit linear proxy.
pub const DEFAULT_PROXY_MAX_DIM: u32 = 2048;

/// Stateful, platform-independent scanning session owned by Layer 2.
/// Holds the immutable full-resolution 16-bit linear scan, its downsampled proxy,
/// strip-level film-base sample, and multiple independent crop boxes for 120 strips.
pub struct StripSession {
    raw: RawImage,
    proxy: RawImage,
    film_type: FilmType,
    pre_inverted: bool,
    stock_preset: FilmStockPreset,
    strip_film_base: FilmBaseSample,
    crops: Vec<CropBox>,
    next_crop_id: u32,
}

impl StripSession {
    pub fn new(raw: RawImage) -> Self {
        let proxy = build_proxy(&raw, DEFAULT_PROXY_MAX_DIM);
        let initial_base = Self::estimate_film_base(&proxy);
        Self {
            raw,
            proxy,
            film_type: FilmType::C41ColorNegative,
            pre_inverted: false,
            stock_preset: FilmStockPreset::Generic,
            strip_film_base: initial_base,
            crops: Vec::new(),
            next_crop_id: 1,
        }
    }

    #[inline]
    fn effective_film_type(&self) -> FilmType {
        if self.pre_inverted {
            FilmType::E6Positive
        } else {
            self.film_type
        }
    }

    pub fn is_pre_inverted(&self) -> bool {
        self.pre_inverted
    }

    pub fn set_pre_inverted(&mut self, pre_inverted: bool) {
        self.pre_inverted = pre_inverted;
    }

    /// Estimates the unexposed film base transmittance per channel while ignoring opaque
    fn is_bare_lamp(p: [f32; 3], luma: f32) -> bool {
        let max_c = p[0].max(p[1]).max(p[2]);
        let min_c = p[0].min(p[1]).min(p[2]).max(0.001);
        luma > 0.88
            || (p[0] > 0.92 && p[1] > 0.92 && p[2] > 0.92)
            || (min_c > 0.55 && (max_c / min_c) < 1.25)
    }

    /// Estimates unexposed film-base transmittance across the strip while ignoring
    /// black plastic film holders (`luma <= 0.04`) and bare TPU backlight / sprocket
    /// holes (neutral high-luminance pixels near `(1, 1, 1)` on flatbed scanners like
    /// the Epson V550). Prefers C-41 orange-mask pixels (`R > G > B`) when present.
    fn estimate_film_base(proxy: &RawImage) -> FilmBaseSample {
        let step_x = (proxy.width / 64).max(1);
        let step_y = (proxy.height / 64).max(1);
        let mut orange_r = Vec::new();
        let mut orange_g = Vec::new();
        let mut orange_b = Vec::new();
        let mut rs = Vec::new();
        let mut gs = Vec::new();
        let mut bs = Vec::new();

        let mut y = 0;
        while y < proxy.height {
            let mut x = 0;
            while x < proxy.width {
                let p = proxy.pixel_at(x, y);
                let luma = 0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2];
                if luma > 0.04 && !Self::is_bare_lamp(p, luma) {
                    if p[0] > p[1] * 1.12 && p[1] > p[2] * 1.12 && p[2] > 0.02 && p[0] <= 0.96 {
                        orange_r.push(p[0]);
                        orange_g.push(p[1]);
                        orange_b.push(p[2]);
                    }
                    rs.push(p[0]);
                    gs.push(p[1]);
                    bs.push(p[2]);
                }
                x += step_x;
            }
            y += step_y;
        }

        if orange_r.len() >= 12 {
            orange_r.sort_unstable_by(|a, b| a.total_cmp(b));
            orange_g.sort_unstable_by(|a, b| a.total_cmp(b));
            orange_b.sort_unstable_by(|a, b| a.total_cmp(b));
            let idx = (((orange_r.len() as f32) * 0.95) as usize).min(orange_r.len() - 1);
            return FilmBaseSample {
                r: orange_r[idx],
                g: orange_g[idx],
                b: orange_b[idx],
            }
            .clamped();
        }

        if rs.is_empty() {
            return sample_film_base(proxy, 0.5, 0.5, 6);
        }
        rs.sort_unstable_by(|a, b| a.total_cmp(b));
        gs.sort_unstable_by(|a, b| a.total_cmp(b));
        bs.sort_unstable_by(|a, b| a.total_cmp(b));
        let idx = (((rs.len() as f32) * 0.95) as usize).min(rs.len() - 1);
        FilmBaseSample {
            r: rs[idx],
            g: gs[idx],
            b: bs[idx],
        }
        .clamped()
    }

    /// Computes per-channel levels & exposure compensation from the actual density range of a crop
    /// (ignoring outer holder borders) so real scanner negatives are immediately well-exposed and
    /// color-balanced while keeping all sliders editable.
    pub fn auto_calibrate_crop(&mut self, crop_id: u32) -> Result<AdjustmentParams, EngineError> {
        let crop = self
            .crops
            .iter()
            .find(|c| c.id == crop_id)
            .ok_or(EngineError::CropNotFound(crop_id))?
            .clone();

        if self.effective_film_type() == FilmType::E6Positive {
            if !self.pre_inverted {
                return Ok(crop.adjustments);
            }
            return self.auto_calibrate_pre_inverted_crop(crop);
        }

        let (w, h, linear) = extract_crop_linear(&self.proxy, &crop);
        let mut base = crop
            .adjustments
            .film_base_override
            .unwrap_or(self.strip_film_base)
            .clamped();
        let mut inferred_base_override: Option<FilmBaseSample> = crop.adjustments.film_base_override;

        // If no manual eyedropper sample was set and the strip-wide base looks neutral/unmasked,
        // try estimating C-41 orange film base from the selected crop itself.
        if self.film_type == FilmType::C41ColorNegative
            && inferred_base_override.is_none()
            && (base.r / base.b.max(0.001) < 1.20 || base.b > 0.65)
        {
            let mut or_r = Vec::new();
            let mut or_g = Vec::new();
            let mut or_b = Vec::new();
            let c_step = (w.max(h) / 48).max(1);
            let mut cy = 0;
            while cy < h {
                let mut cx = 0;
                while cx < w {
                    let idx = ((cy * w + cx) * 3) as usize;
                    let px = [linear[idx], linear[idx + 1], linear[idx + 2]];
                    let luma = 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2];
                    if luma > 0.04
                        && luma < 0.88
                        && px[0] > px[1] * 1.12
                        && px[1] > px[2] * 1.12
                        && px[2] > 0.02
                        && px[0] <= 0.96
                    {
                        or_r.push(px[0]);
                        or_g.push(px[1]);
                        or_b.push(px[2]);
                    }
                    cx += c_step;
                }
                cy += c_step;
            }
            if or_r.len() >= 12 {
                or_r.sort_unstable_by(|a, b| a.total_cmp(b));
                or_g.sort_unstable_by(|a, b| a.total_cmp(b));
                or_b.sort_unstable_by(|a, b| a.total_cmp(b));
                let bi = (((or_r.len() as f32) * 0.95) as usize).min(or_r.len() - 1);
                let crop_base = FilmBaseSample {
                    r: or_r[bi],
                    g: or_g[bi],
                    b: or_b[bi],
                }
                .clamped();
                base = crop_base;
                inferred_base_override = Some(crop_base);
            }
        }

        let sens = self.stock_preset.sensitometry();

        // Sample inner 80% of the crop to avoid any black plastic holder edges
        let x0 = (w as f32 * 0.10) as u32;
        let x1 = (w as f32 * 0.90) as u32;
        let y0 = (h as f32 * 0.10) as u32;
        let y1 = (h as f32 * 0.90) as u32;

        let mut sampled_raw: Vec<[f32; 3]> = Vec::new();
        let mut lumas: Vec<f32> = Vec::new();

        let step = ((x1 - x0).max(1) / 64).max(1);
        let mut y = y0;
        while y < y1 {
            let mut x = x0;
            while x < x1 {
                let idx = ((y * w + x) * 3) as usize;
                let px = [linear[idx], linear[idx + 1], linear[idx + 2]];
                let luma = 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2];
                if luma > 0.03 && !Self::is_bare_lamp(px, luma) {
                    // Run transform with neutral adjustments to measure raw positive distribution
                    let pos = crate::pipeline::transform_pixel_linear(
                        px,
                        self.film_type,
                        self.stock_preset,
                        base,
                        &AdjustmentParams::default(),
                    );
                    let pos_luma = 0.2126 * pos[0] + 0.7152 * pos[1] + 0.0722 * pos[2];
                    sampled_raw.push(px);
                    lumas.push(pos_luma);
                }
                x += step;
            }
            y += step;
        }

        if sampled_raw.len() < 16 {
            return Ok(crop.adjustments);
        }

        lumas.sort_unstable_by(|a, b| a.total_cmp(b));
        let med_luma = lumas[lumas.len() / 2];
        let hi_luma_idx = (((lumas.len() as f32) * 0.98) as usize).min(lumas.len() - 1);
        let hi_luma = lumas[hi_luma_idx];

        // Anchor midtones near 0.18 linear while preventing highlight shoulder pile-up
        let ev_from_med = (0.18f32 / med_luma.max(0.01)).log2();
        let ev_from_hi = (0.82f32 / hi_luma.max(0.01)).log2();
        let ev_boost = ev_from_med.min(ev_from_hi).clamp(-3.0, 3.0);

        let mut ev_only_adj = AdjustmentParams::default();
        ev_only_adj.exposure_ev = ev_boost;

        let mut raw_r = Vec::with_capacity(sampled_raw.len());
        let mut raw_g = Vec::with_capacity(sampled_raw.len());
        let mut raw_b = Vec::with_capacity(sampled_raw.len());
        let mut pr = Vec::with_capacity(sampled_raw.len());
        let mut pg = Vec::with_capacity(sampled_raw.len());
        let mut pb = Vec::with_capacity(sampled_raw.len());
        for px in sampled_raw {
            raw_r.push(px[0]);
            raw_g.push(px[1]);
            raw_b.push(px[2]);
            let pos = crate::pipeline::transform_pixel_linear(
                px,
                self.film_type,
                self.stock_preset,
                base,
                &ev_only_adj,
            );
            pr.push(pos[0]);
            pg.push(pos[1]);
            pb.push(pos[2]);
        }

        raw_r.sort_unstable_by(|a, b| a.total_cmp(b));
        raw_g.sort_unstable_by(|a, b| a.total_cmp(b));
        raw_b.sort_unstable_by(|a, b| a.total_cmp(b));
        pr.sort_unstable_by(|a, b| a.total_cmp(b));
        pg.sort_unstable_by(|a, b| a.total_cmp(b));
        pb.sort_unstable_by(|a, b| a.total_cmp(b));

        let lo_idx = ((pr.len() as f32) * 0.02) as usize;
        let mid_idx = pr.len() / 2;
        let hi_idx = (((pr.len() as f32) * 0.98) as usize).min(pr.len() - 1);

        let mut adj = crop.adjustments.clone();
        adj.film_base_override = inferred_base_override;
        adj.exposure_ev = ev_boost;

        let make_level = |lo: f32, hi: f32| -> crate::types::ChannelLevels {
            let bp = lo.clamp(0.0, 0.55);
            let wp = hi.clamp((bp + 0.10).min(0.98), 1.0);
            crate::types::ChannelLevels {
                black_point: bp,
                white_point: wp,
                gamma: 1.05,
            }
        };

        adj.levels.red = make_level(pr[lo_idx], pr[hi_idx]);
        adj.levels.green = make_level(pg[lo_idx], pg[hi_idx]);
        adj.levels.blue = make_level(pb[lo_idx], pb[hi_idx]);
        adj.levels.master = crate::types::ChannelLevels::default();
        let _ = sens;

        eprintln!(
            "[Auto '{}'] rect=({:.3},{:.3},{:.3},{:.3}) n={} base=({:.3},{:.3},{:.3}) raw02=({:.3},{:.3},{:.3}) raw50=({:.3},{:.3},{:.3}) raw98=({:.3},{:.3},{:.3}) | pos02=({:.3},{:.3},{:.3}) pos50=({:.3},{:.3},{:.3}) pos98=({:.3},{:.3},{:.3}) -> EV={:+.2} R={:.2}..{:.2} G={:.2}..{:.2} B={:.2}..{:.2}",
            crop.label,
            crop.x, crop.y, crop.width, crop.height,
            pr.len(),
            base.r, base.g, base.b,
            raw_r[lo_idx], raw_g[lo_idx], raw_b[lo_idx],
            raw_r[mid_idx], raw_g[mid_idx], raw_b[mid_idx],
            raw_r[hi_idx], raw_g[hi_idx], raw_b[hi_idx],
            pr[lo_idx], pg[lo_idx], pb[lo_idx],
            pr[mid_idx], pg[mid_idx], pb[mid_idx],
            pr[hi_idx], pg[hi_idx], pb[hi_idx],
            adj.exposure_ev,
            adj.levels.red.black_point, adj.levels.red.white_point,
            adj.levels.green.black_point, adj.levels.green.white_point,
            adj.levels.blue.black_point, adj.levels.blue.white_point,
        );

        if let Some(target) = self.crops.iter_mut().find(|c| c.id == crop_id) {
            target.adjustments = adj.clone();
        }
        Ok(adj)
    }

    /// Auto-balances a pre-inverted linear positive crop (e.g. Epson V550 `.negativeTransparency`),
    /// excluding inverted bare glass (`luma <= 0.010`) and white plastic holder (`luma >= 0.72`),
    /// lifting exposure so highlights sit near 0.78 linear, and aligning per-channel black/white
    /// points and midtone gamma to remove the flat cyan/blue cast without clipping.
    fn auto_calibrate_pre_inverted_crop(
        &mut self,
        crop: CropBox,
    ) -> Result<AdjustmentParams, EngineError> {
        let (w, h, linear) = extract_crop_linear(&self.proxy, &crop);
        let x0 = (w as f32 * 0.10) as u32;
        let x1 = (w as f32 * 0.90) as u32;
        let y0 = (h as f32 * 0.10) as u32;
        let y1 = (h as f32 * 0.90) as u32;

        let mut sampled_raw: Vec<[f32; 3]> = Vec::new();
        let mut raw_r = Vec::new();
        let mut raw_g = Vec::new();
        let mut raw_b = Vec::new();

        let step = ((x1 - x0).max(1) / 64).max(1);
        let mut y = y0;
        while y < y1 {
            let mut x = x0;
            while x < x1 {
                let idx = ((y * w + x) * 3) as usize;
                let px = [linear[idx], linear[idx + 1], linear[idx + 2]];
                let luma = 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2];
                if luma > 0.010 && luma < 0.72 {
                    sampled_raw.push(px);
                    raw_r.push(px[0]);
                    raw_g.push(px[1]);
                    raw_b.push(px[2]);
                }
                x += step;
            }
            y += step;
        }

        if sampled_raw.len() < 16 {
            return Ok(crop.adjustments);
        }

        raw_r.sort_unstable_by(|a, b| a.total_cmp(b));
        raw_g.sort_unstable_by(|a, b| a.total_cmp(b));
        raw_b.sort_unstable_by(|a, b| a.total_cmp(b));
        let hi_raw_idx = (((raw_r.len() as f32) * 0.98) as usize).min(raw_r.len() - 1);
        let peak_raw = raw_r[hi_raw_idx]
            .max(raw_g[hi_raw_idx])
            .max(raw_b[hi_raw_idx])
            .max(0.01);
        let ev_boost = (0.78f32 / peak_raw).log2().clamp(-3.0, 4.0);

        let mut ev_only_adj = AdjustmentParams::default();
        ev_only_adj.exposure_ev = ev_boost;

        let mut pr = Vec::with_capacity(sampled_raw.len());
        let mut pg = Vec::with_capacity(sampled_raw.len());
        let mut pb = Vec::with_capacity(sampled_raw.len());
        for px in sampled_raw {
            let pos = crate::pipeline::transform_pixel_linear(
                px,
                FilmType::E6Positive,
                self.stock_preset,
                self.strip_film_base,
                &ev_only_adj,
            );
            pr.push(pos[0]);
            pg.push(pos[1]);
            pb.push(pos[2]);
        }

        pr.sort_unstable_by(|a, b| a.total_cmp(b));
        pg.sort_unstable_by(|a, b| a.total_cmp(b));
        pb.sort_unstable_by(|a, b| a.total_cmp(b));

        let lo_idx = ((pr.len() as f32) * 0.02) as usize;
        let mid_idx = pr.len() / 2;
        let hi_idx = (((pr.len() as f32) * 0.98) as usize).min(pr.len() - 1);

        let norm_med = |lo: f32, med: f32, hi: f32| -> f32 {
            ((med - lo) / (hi - lo).max(1e-4)).clamp(0.02, 0.95)
        };
        let nm_r = norm_med(pr[lo_idx], pr[mid_idx], pr[hi_idx]);
        let nm_g = norm_med(pg[lo_idx], pg[mid_idx], pg[hi_idx]);
        let nm_b = norm_med(pb[lo_idx], pb[mid_idx], pb[hi_idx]);
        let target_med = ((nm_r + nm_g + nm_b) / 3.0).clamp(0.14, 0.28);

        let make_pos_level = |lo: f32, hi: f32, nm: f32| -> crate::types::ChannelLevels {
            let bp = lo.clamp(0.0, 0.85);
            let wp = hi.clamp((bp + 0.02).min(0.99), 1.0);
            let gamma = (nm.ln() / target_med.ln()).clamp(0.60, 2.00);
            crate::types::ChannelLevels {
                black_point: bp,
                white_point: wp,
                gamma,
            }
        };

        let mut adj = crop.adjustments.clone();
        adj.exposure_ev = ev_boost;
        adj.levels.red = make_pos_level(pr[lo_idx], pr[hi_idx], nm_r);
        adj.levels.green = make_pos_level(pg[lo_idx], pg[hi_idx], nm_g);
        adj.levels.blue = make_pos_level(pb[lo_idx], pb[hi_idx], nm_b);
        adj.levels.master = crate::types::ChannelLevels::default();

        eprintln!(
            "[Auto-PreInv '{}'] rect=({:.3},{:.3},{:.3},{:.3}) EV={:+.2} R={:.2}..{:.2}(g{:.2}) G={:.2}..{:.2}(g{:.2}) B={:.2}..{:.2}(g{:.2})",
            crop.label,
            crop.x, crop.y, crop.width, crop.height,
            adj.exposure_ev,
            adj.levels.red.black_point, adj.levels.red.white_point, adj.levels.red.gamma,
            adj.levels.green.black_point, adj.levels.green.white_point, adj.levels.green.gamma,
            adj.levels.blue.black_point, adj.levels.blue.white_point, adj.levels.blue.gamma,
        );

        if let Some(target) = self.crops.iter_mut().find(|c| c.id == crop.id) {
            target.adjustments = adj.clone();
        }
        Ok(adj)
    }

    fn find_spans(mask: &[bool], min_len: usize, max_gap: usize) -> Vec<(usize, usize)> {
        let mut closed = mask.to_vec();
        let n = closed.len();
        let mut i = 0;
        while i < n {
            if !closed[i] {
                let gap_start = i;
                while i < n && !closed[i] {
                    i += 1;
                }
                let gap_len = i - gap_start;
                if gap_start > 0 && i < n && gap_len <= max_gap {
                    for v in &mut closed[gap_start..i] {
                        *v = true;
                    }
                }
            } else {
                i += 1;
            }
        }

        let mut spans = Vec::new();
        let mut j = 0;
        while j < n {
            if closed[j] {
                let start = j;
                while j < n && closed[j] {
                    j += 1;
                }
                if j - start >= min_len {
                    spans.push((start, j));
                }
            } else {
                j += 1;
            }
        }
        spans
    }

    /// Automatically detects individual film frames on a full-strip or TPU prescan,
    /// handling both vertical TPU layouts (e.g. Epson V550 with 1 or 2 strip lanes)
    /// and horizontal strips. Replaces `self.crops` with the detected frames.
    pub fn detect_frame_crops(&mut self) -> Vec<CropBox> {
        self.detect_frame_crops_with_ratio(0.0)
    }

    /// Detects individual film frames, optionally using a known film-size
    /// `along_to_across_ratio` (frame length along strip / frame width across strip;
    /// `0.0` = freeform) to split merged frames and match the target aspect ratio.
    pub fn detect_frame_crops_with_ratio(&mut self, along_to_across_ratio: f32) -> Vec<CropBox> {
        let pw = self.proxy.width.max(1);
        let ph = self.proxy.height.max(1);
        let max_dim = pw.max(ph);
        let gw = ((pw * 512) / max_dim).clamp(32, 512) as usize;
        let gh = ((ph * 512) / max_dim).clamp(32, 512) as usize;

        let mut luma_grid = vec![0.0f32; gw * gh];
        let mut film_grid = vec![false; gw * gh];
        for gy in 0..gh {
            let py = ((gy as u32 * ph) / gh as u32).min(ph - 1);
            for gx in 0..gw {
                let px = ((gx as u32 * pw) / gw as u32).min(pw - 1);
                let p = self.proxy.pixel_at(px, py);
                let luma = 0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2];
                let idx = gy * gw + gx;
                luma_grid[idx] = luma;
                film_grid[idx] = if self.pre_inverted {
                    // On pre-inverted negativeTransparency prescans, bare glass is ~0.003 (black)
                    // and the plastic film holder is ~0.95 (bright white).
                    luma > 0.012 && luma < 0.72
                } else {
                    luma > 0.045 && !Self::is_bare_lamp(p, luma)
                };
            }
        }

        let vertical_strip = ph >= pw;
        let (cross_len, along_len) = if vertical_strip { (gw, gh) } else { (gh, gw) };
        let cell_at = |u: usize, v: usize| -> (f32, bool) {
            let (gx, gy) = if vertical_strip { (u, v) } else { (v, u) };
            let idx = gy * gw + gx;
            (luma_grid[idx], film_grid[idx])
        };

        // 1. Segment strip lanes across the cross-strip axis (handles 1 wide 120 lane or 2 35mm lanes).
        let mut lane_mask = vec![false; cross_len];
        for u in 0..cross_len {
            let film_cnt = (0..along_len).filter(|&v| cell_at(u, v).1).count();
            lane_mask[u] = (film_cnt as f32 / along_len as f32) > 0.15;
        }
        let mut lanes = Self::find_spans(&lane_mask, (cross_len / 12).max(4), (cross_len / 50).max(1));
        if lanes.is_empty() {
            lanes.push((0, cross_len));
        }

        let strip_base_luma = (0.2126 * self.strip_film_base.r
            + 0.7152 * self.strip_film_base.g
            + 0.0722 * self.strip_film_base.b)
            .max(0.15);

        let is_positive = self.effective_film_type() == FilmType::E6Positive;
        let is_pre_inv = self.pre_inverted;
        let mut detected_rects: Vec<(f32, f32, f32, f32)> = Vec::new();

        // 2. Within each strip lane, segment exposed frames along the strip axis.
        for (u0, u1) in lanes {
            let mut row_mean_luma = vec![0.0f32; along_len];
            let mut row_film_count = vec![0usize; along_len];
            for v in 0..along_len {
                let mut sum = 0.0f32;
                let mut cnt = 0usize;
                for u in u0..u1 {
                    let (luma, is_film) = cell_at(u, v);
                    if is_film {
                        sum += luma;
                        cnt += 1;
                    }
                }
                row_film_count[v] = cnt;
                if cnt > 0 {
                    row_mean_luma[v] = sum / cnt as f32;
                }
            }

            // Local sliding-window peak luma (for raw negatives) or floor luma (for pre-inverted positives).
            let win = (along_len / 8).max(8);
            let mut local_base = vec![strip_base_luma; along_len];
            let mut local_floor = vec![0.020f32; along_len];
            for v in 0..along_len {
                let w0 = v.saturating_sub(win);
                let w1 = (v + win + 1).min(along_len);
                let mut peak = 0.15f32;
                let mut floor_v = 1.0f32;
                for k in w0..w1 {
                    if row_film_count[k] >= 3 {
                        if row_mean_luma[k] > peak {
                            peak = row_mean_luma[k];
                        }
                        if row_mean_luma[k] < floor_v {
                            floor_v = row_mean_luma[k];
                        }
                    }
                }
                local_base[v] = peak;
                local_floor[v] = if floor_v < 1.0 { floor_v.max(0.012) } else { 0.020 };
            }

            let min_film_in_row = if is_pre_inv {
                ((u1 - u0) / 3).max(3)
            } else {
                3
            };
            let mut row_has_frame = vec![false; along_len];
            let mut row_active_ratio = vec![0.0f32; along_len];
            for v in 0..along_len {
                let film_in_row = row_film_count[v];
                let base_v = local_base[v];
                let floor_v = local_floor[v];
                let mut active_in_row = 0usize;
                let mut prev_luma = 0.0f32;
                let mut has_prev = false;
                for u in u0..u1 {
                    let (luma, is_film) = cell_at(u, v);
                    if is_film {
                        let is_active = if is_pre_inv {
                            let brighter_than_rebate = luma > floor_v * 1.15;
                            let has_edge = has_prev && (luma - prev_luma).abs() > 0.0035;
                            brighter_than_rebate || has_edge
                        } else if is_positive {
                            luma > 0.06
                        } else {
                            let darker_than_base = luma < base_v * 0.84;
                            let has_edge = has_prev && (luma - prev_luma).abs() > 0.035;
                            darker_than_base || has_edge
                        };
                        if is_active {
                            active_in_row += 1;
                        }
                        prev_luma = luma;
                        has_prev = true;
                    } else {
                        has_prev = false;
                    }
                }
                let ratio = if film_in_row >= min_film_in_row {
                    active_in_row as f32 / film_in_row as f32
                } else {
                    0.0
                };
                row_active_ratio[v] = ratio;
                row_has_frame[v] = film_in_row >= min_film_in_row && ratio > 0.25;
            }

            // Use max_gap = 1 (~0.5mm on a 240mm strip at 512 cells) so narrow 2-3mm inter-frame
            // rebates are never bridged across adjacent frames.
            let raw_spans = Self::find_spans(
                &row_has_frame,
                (along_len / 22).max(6),
                1,
            );

            // If a film size ratio is provided and a detected span is ~2x+ longer than expected
            // for one frame, split it near the lowest-activity inter-frame rebate boundaries.
            let expected_v_len = if along_to_across_ratio > 0.05 {
                ((u1 - u0) as f32 * 0.92 * along_to_across_ratio).max(6.0)
            } else {
                0.0
            };
            let mut v_spans: Vec<(usize, usize)> = Vec::with_capacity(raw_spans.len());
            for (sv0, sv1) in raw_spans {
                let span_len = (sv1 - sv0) as f32;
                if expected_v_len > 0.0 && span_len > expected_v_len * 1.55 {
                    let k = (span_len / (expected_v_len * 1.06)).round().max(2.0) as usize;
                    let mut cuts = Vec::with_capacity(k + 1);
                    cuts.push(sv0);
                    let search_rad = ((span_len / k as f32) * 0.18).max(2.0) as usize;
                    for m in 1..k {
                        let ideal = sv0 + ((sv1 - sv0) * m) / k;
                        let lo = ideal.saturating_sub(search_rad).max(sv0 + 2);
                        let hi = (ideal + search_rad).min(sv1.saturating_sub(2));
                        let best = (lo..=hi)
                            .min_by(|&a, &b| row_active_ratio[a].total_cmp(&row_active_ratio[b]))
                            .unwrap_or(ideal);
                        cuts.push(best);
                    }
                    cuts.push(sv1);
                    for pair in cuts.windows(2) {
                        if pair[1] > pair[0] + 4 {
                            v_spans.push((pair[0], pair[1]));
                        }
                    }
                } else {
                    v_spans.push((sv0, sv1));
                }
            }

            for (v0, v1) in v_spans {
                let v_len = (v1 - v0).max(1);
                let span_base = (v0..v1)
                    .map(|v| local_base[v])
                    .fold(0.15f32, f32::max);
                let span_floor = (v0..v1)
                    .map(|v| local_floor[v])
                    .fold(1.0f32, f32::min);
                let mut col_active = vec![false; u1 - u0];
                for (offset, u) in (u0..u1).enumerate() {
                    let act = (v0..v1)
                        .filter(|&v| {
                            let (luma, is_film) = cell_at(u, v);
                            if !is_film {
                                return false;
                            }
                            if is_pre_inv {
                                luma > span_floor * 1.12
                            } else if is_positive {
                                luma > 0.06
                            } else {
                                luma < span_base * 0.85
                            }
                        })
                        .count();
                    col_active[offset] = (act as f32 / v_len as f32) >= 0.15;
                }

                let trimmed_u0 = col_active
                    .iter()
                    .position(|&a| a)
                    .map(|p| u0 + p)
                    .unwrap_or(u0);
                let trimmed_u1 = col_active
                    .iter()
                    .rposition(|&a| a)
                    .map(|p| u0 + p + 1)
                    .unwrap_or(u1);

                let (mut x0, mut y0, mut x1, mut y1) = if vertical_strip {
                    (
                        trimmed_u0 as f32 / gw as f32,
                        v0 as f32 / gh as f32,
                        trimmed_u1 as f32 / gw as f32,
                        v1 as f32 / gh as f32,
                    )
                } else {
                    (
                        v0 as f32 / gw as f32,
                        trimmed_u0 as f32 / gh as f32,
                        v1 as f32 / gw as f32,
                        trimmed_u1 as f32 / gh as f32,
                    )
                };

                // Slight 1.5% inset to keep black holder edges and side rebates out of the crop.
                let rw = x1 - x0;
                let rh = y1 - y0;
                x0 += rw * 0.015;
                x1 -= rw * 0.015;
                y0 += rh * 0.015;
                y1 -= rh * 0.015;

                let mut nw = (x1 - x0).max(0.0);
                let mut nh = (y1 - y0).max(0.0);

                // If a film size ratio is active, snap each detected box to that aspect ratio
                // centered on the detected frame (clamped inside 0..1).
                if along_to_across_ratio > 0.05 && nw > 0.01 && nh > 0.01 {
                    let target_w_over_h = if vertical_strip {
                        (1.0 / along_to_across_ratio) * (ph as f32 / pw as f32)
                    } else {
                        along_to_across_ratio * (ph as f32 / pw as f32)
                    };
                    let cx = x0 + nw * 0.5;
                    let cy = y0 + nh * 0.5;
                    if nw / nh > target_w_over_h {
                        nw = nh * target_w_over_h;
                    } else {
                        nh = nw / target_w_over_h;
                    }
                    x0 = (cx - nw * 0.5).clamp(0.0, 1.0 - nw);
                    y0 = (cy - nh * 0.5).clamp(0.0, 1.0 - nh);
                }

                if nw >= 0.08 && nh >= 0.08 && (nw * nh) >= 0.015 {
                    detected_rects.push((x0, y0, nw, nh));
                }
            }
        }

        self.crops.clear();
        if detected_rects.is_empty() {
            self.add_crop(0.06, 0.06, 0.88, 0.88, "Frame 01".into());
        } else {
            for (i, (x, y, w, h)) in detected_rects.into_iter().enumerate() {
                self.add_crop(x, y, w, h, format!("Frame {:02}", i + 1));
            }
        }
        self.crops.clone()
    }

    pub fn raw_dimensions(&self) -> (u32, u32) {
        (self.raw.width, self.raw.height)
    }

    pub fn proxy_dimensions(&self) -> (u32, u32) {
        (self.proxy.width, self.proxy.height)
    }

    pub fn dpi(&self) -> f64 {
        self.raw.dpi
    }

    pub fn scanner_name(&self) -> &str {
        &self.raw.scanner_name
    }

    pub fn film_type(&self) -> FilmType {
        self.film_type
    }

    pub fn set_film_type(&mut self, film_type: FilmType) {
        self.film_type = film_type;
    }

    pub fn stock_preset(&self) -> FilmStockPreset {
        self.stock_preset
    }

    pub fn set_stock_preset(&mut self, preset: FilmStockPreset) {
        self.stock_preset = preset;
    }

    pub fn strip_film_base(&self) -> FilmBaseSample {
        self.strip_film_base
    }

    pub fn set_strip_film_base(&mut self, base: FilmBaseSample) {
        self.strip_film_base = base.clamped();
    }

    /// Eyedropper sampling on the full strip (normalized `[0, 1]` coordinates).
    /// Updates strip-level film base (or a specific crop's override if `target_crop_id` is Some).
    pub fn sample_eyedropper(
        &mut self,
        norm_x: f32,
        norm_y: f32,
        target_crop_id: Option<u32>,
    ) -> Result<FilmBaseSample, EngineError> {
        let sample = sample_film_base(&self.raw, norm_x, norm_y, 7);
        if let Some(cid) = target_crop_id {
            let crop = self
                .crops
                .iter_mut()
                .find(|c| c.id == cid)
                .ok_or(EngineError::CropNotFound(cid))?;
            crop.adjustments.film_base_override = Some(sample);
        } else {
            self.strip_film_base = sample;
        }
        Ok(sample)
    }

    pub fn add_crop(&mut self, x: f32, y: f32, width: f32, height: f32, label: String) -> u32 {
        let id = self.next_crop_id;
        self.next_crop_id += 1;
        let crop = CropBox {
            id,
            label: if label.is_empty() {
                format!("Frame {:02}", id)
            } else {
                label
            },
            x: x.clamp(0.0, 0.99),
            y: y.clamp(0.0, 0.99),
            width: width.clamp(0.01, 1.0),
            height: height.clamp(0.01, 1.0),
            rotation_quarter_turns: 0,
            straighten_degrees: 0.0,
            flip_horizontal: false,
            adjustments: AdjustmentParams::default(),
        };
        self.crops.push(crop);
        id
    }

    pub fn remove_crop(&mut self, crop_id: u32) -> bool {
        let before = self.crops.len();
        self.crops.retain(|c| c.id != crop_id);
        self.crops.len() < before
    }

    pub fn crops(&self) -> &[CropBox] {
        &self.crops
    }

    pub fn update_crop_geometry(
        &mut self,
        crop_id: u32,
        x: f32,
        y: f32,
        width: f32,
        height: f32,
        rotation_quarter_turns: u8,
        straighten_degrees: f32,
        flip_horizontal: bool,
    ) -> Result<(), EngineError> {
        let crop = self
            .crops
            .iter_mut()
            .find(|c| c.id == crop_id)
            .ok_or(EngineError::CropNotFound(crop_id))?;
        crop.x = x.clamp(0.0, 0.99);
        crop.y = y.clamp(0.0, 0.99);
        crop.width = width.clamp(0.01, 1.0 - crop.x);
        crop.height = height.clamp(0.01, 1.0 - crop.y);
        crop.rotation_quarter_turns = rotation_quarter_turns % 4;
        crop.straighten_degrees = straighten_degrees.clamp(-15.0, 15.0);
        crop.flip_horizontal = flip_horizontal;
        Ok(())
    }

    /// Neutral-gray white balance eyedropper: samples a 5×5 median patch inside `crop_id`
    /// at normalized crop coordinates `(norm_x, norm_y)` and solves analytically for the
    /// `warmth` and `tint` that neutralize the sampled color cast.
    pub fn sample_white_balance(
        &mut self,
        crop_id: u32,
        norm_x: f32,
        norm_y: f32,
    ) -> Result<AdjustmentParams, EngineError> {
        let crop = self
            .crops
            .iter()
            .find(|c| c.id == crop_id)
            .ok_or(EngineError::CropNotFound(crop_id))?
            .clone();

        let (w, h, linear) = extract_crop_linear(&self.proxy, &crop);
        let cx = (norm_x.clamp(0.0, 1.0) * (w.saturating_sub(1)) as f32).round() as i32;
        let cy = (norm_y.clamp(0.0, 1.0) * (h.saturating_sub(1)) as f32).round() as i32;

        let mut rs = Vec::new();
        let mut gs = Vec::new();
        let mut bs = Vec::new();
        for py in (cy - 2).max(0)..=(cy + 2).min(h as i32 - 1) {
            for px in (cx - 2).max(0)..=(cx + 2).min(w as i32 - 1) {
                let idx = ((py as u32 * w + px as u32) * 3) as usize;
                rs.push(linear[idx]);
                gs.push(linear[idx + 1]);
                bs.push(linear[idx + 2]);
            }
        }
        if rs.is_empty() {
            return Ok(crop.adjustments);
        }
        rs.sort_unstable_by(|a, b| a.total_cmp(b));
        gs.sort_unstable_by(|a, b| a.total_cmp(b));
        bs.sort_unstable_by(|a, b| a.total_cmp(b));
        let mid = rs.len() / 2;
        let raw_px = [rs[mid], gs[mid], bs[mid]];

        let base = crop
            .adjustments
            .film_base_override
            .unwrap_or(self.strip_film_base)
            .clamped();
        let sens = self.stock_preset.sensitometry();

        let mut neutral_wb_adj = crop.adjustments.clone();
        neutral_wb_adj.warmth = -sens.warmth_bias;
        neutral_wb_adj.tint = -sens.tint_bias;
        let pos = crate::pipeline::transform_pixel_linear(
            raw_px,
            self.effective_film_type(),
            self.stock_preset,
            base,
            &neutral_wb_adj,
        );

        let r0 = pos[0].max(1e-4);
        let g0 = pos[1].max(1e-4);
        let b0 = pos[2].max(1e-4);

        let total_warmth = (b0 / r0).log2() / 0.90;
        let total_tint = (g0 / (r0 * b0).sqrt()).log2() / 0.50;

        let mut updated = crop.adjustments.clone();
        updated.warmth = (total_warmth - sens.warmth_bias).clamp(-1.0, 1.0);
        updated.tint = (total_tint - sens.tint_bias).clamp(-1.0, 1.0);

        if let Some(target) = self.crops.iter_mut().find(|c| c.id == crop_id) {
            target.adjustments = updated.clone();
        }
        Ok(updated)
    }

    pub fn update_crop_adjustments(
        &mut self,
        crop_id: u32,
        adjustments: AdjustmentParams,
    ) -> Result<(), EngineError> {
        let crop = self
            .crops
            .iter_mut()
            .find(|c| c.id == crop_id)
            .ok_or(EngineError::CropNotFound(crop_id))?;
        crop.adjustments = adjustments;
        Ok(())
    }

    pub fn add_spot_heal(&mut self, crop_id: u32, op: SpotHealOp) -> Result<usize, EngineError> {
        let crop = self
            .crops
            .iter_mut()
            .find(|c| c.id == crop_id)
            .ok_or(EngineError::CropNotFound(crop_id))?;
        crop.adjustments.spot_heals.push(op);
        Ok(crop.adjustments.spot_heals.len())
    }

    pub fn pop_spot_heal(&mut self, crop_id: u32) -> Result<usize, EngineError> {
        let crop = self
            .crops
            .iter_mut()
            .find(|c| c.id == crop_id)
            .ok_or(EngineError::CropNotFound(crop_id))?;
        crop.adjustments.spot_heals.pop();
        Ok(crop.adjustments.spot_heals.len())
    }

    pub fn clear_spot_heals(&mut self, crop_id: u32) -> Result<(), EngineError> {
        let crop = self
            .crops
            .iter_mut()
            .find(|c| c.id == crop_id)
            .ok_or(EngineError::CropNotFound(crop_id))?;
        crop.adjustments.spot_heals.clear();
        Ok(())
    }

    /// Renders the full strip proxy: background/borders use default neutral settings (or
    /// `preview_adjustments` when no crops exist), and each crop box region is rendered
    /// with its own independent `crop.adjustments` so switching frames never alters other frames.
    pub fn render_strip_preview(
        &self,
        preview_adjustments: Option<&AdjustmentParams>,
        output_space: OutputColorSpace,
    ) -> PreviewFrame {
        let base_adj = if self.crops.is_empty() {
            preview_adjustments.cloned().unwrap_or_default()
        } else {
            AdjustmentParams::default()
        };
        let full_crop = CropBox {
            id: 0,
            label: "Strip".into(),
            x: 0.0,
            y: 0.0,
            width: 1.0,
            height: 1.0,
            rotation_quarter_turns: 0,
            straighten_degrees: 0.0,
            flip_horizontal: false,
            adjustments: base_adj,
        };
        let eff_type = self.effective_film_type();
        let desaturate_bw = self.pre_inverted && self.film_type == FilmType::BlackAndWhiteNegative;
        let (w, h, mut linear) = extract_crop_linear(&self.proxy, &full_crop);
        run_pipeline_in_place(
            &mut linear,
            w,
            h,
            eff_type,
            self.stock_preset,
            self.strip_film_base,
            &full_crop.adjustments,
            output_space,
        );

        for crop in &self.crops {
            let x0 = ((crop.x.clamp(0.0, 1.0) * w as f32).round() as u32).min(w);
            let y0 = ((crop.y.clamp(0.0, 1.0) * h as f32).round() as u32).min(h);
            let x1 = (((crop.x + crop.width).clamp(0.0, 1.0) * w as f32).round() as u32).min(w);
            let y1 = (((crop.y + crop.height).clamp(0.0, 1.0) * h as f32).round() as u32).min(h);
            let cw = x1.saturating_sub(x0);
            let ch = y1.saturating_sub(y0);
            if cw < 2 || ch < 2 {
                continue;
            }

            let mut sub_linear = vec![0.0f32; (cw * ch * 3) as usize];
            for sy in 0..ch {
                let src_y = y0 + sy;
                for sx in 0..cw {
                    let src_x = x0 + sx;
                    let p = self.proxy.pixel_at(src_x, src_y);
                    let dst = ((sy * cw + sx) * 3) as usize;
                    sub_linear[dst] = p[0];
                    sub_linear[dst + 1] = p[1];
                    sub_linear[dst + 2] = p[2];
                }
            }
            let base = crop
                .adjustments
                .film_base_override
                .unwrap_or(self.strip_film_base);
            run_pipeline_in_place(
                &mut sub_linear,
                cw,
                ch,
                eff_type,
                self.stock_preset,
                base,
                &crop.adjustments,
                output_space,
            );
            for sy in 0..ch {
                let dst_row = (((y0 + sy) * w + x0) * 3) as usize;
                let src_row = (sy * cw * 3) as usize;
                let row_len = (cw * 3) as usize;
                linear[dst_row..dst_row + row_len]
                    .copy_from_slice(&sub_linear[src_row..src_row + row_len]);
            }
        }
        if desaturate_bw {
            for px in linear.chunks_exact_mut(3) {
                let l = 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2];
                px[0] = l;
                px[1] = l;
                px[2] = l;
            }
        }

        pack_preview_rgba(&linear, w, h)
    }

    /// Renders a single crop box from the downsampled proxy in <16ms for real-time slider updates.
    pub fn render_crop_preview(
        &self,
        crop_id: u32,
        output_space: OutputColorSpace,
    ) -> Result<PreviewFrame, EngineError> {
        let crop = self
            .crops
            .iter()
            .find(|c| c.id == crop_id)
            .ok_or(EngineError::CropNotFound(crop_id))?;
        let (w, h, mut linear) = extract_crop_linear(&self.proxy, crop);
        run_pipeline_in_place(
            &mut linear,
            w,
            h,
            self.effective_film_type(),
            self.stock_preset,
            self.strip_film_base,
            &crop.adjustments,
            output_space,
        );
        if self.pre_inverted && self.film_type == FilmType::BlackAndWhiteNegative {
            for px in linear.chunks_exact_mut(3) {
                let l = 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2];
                px[0] = l;
                px[1] = l;
                px[2] = l;
            }
        }
        Ok(pack_preview_rgba(&linear, w, h))
    }

    /// Batch-exports all crop boxes (or the full strip if no crop boxes exist) as 16-bit RGB TIFFs
    /// with embedded ICC profiles using the full-resolution raw buffer.
    pub fn batch_export(&self, config: &ExportConfig) -> Result<Vec<ExportedFile>, EngineError> {
        let out_dir = PathBuf::from(&config.output_dir);
        fs::create_dir_all(&out_dir)
            .map_err(|e| EngineError::Io(format!("Failed to create output dir: {}", e)))?;

        let fallback_full;
        let targets: &[CropBox] = if self.crops.is_empty() {
            fallback_full = [CropBox {
                id: 1,
                label: "Frame 01".into(),
                x: 0.0,
                y: 0.0,
                width: 1.0,
                height: 1.0,
                rotation_quarter_turns: 0,
                straighten_degrees: 0.0,
                flip_horizontal: false,
                adjustments: AdjustmentParams::default(),
            }];
            &fallback_full
        } else {
            &self.crops
        };

        let mut results = Vec::with_capacity(targets.len());
        for (idx, crop) in targets.iter().enumerate() {
            let frame_number = idx + 1;
            let filename =
                expand_naming_template(&config.naming_template, frame_number, &config.context);
            let file_path = out_dir.join(filename);

            let mut img16 = render_crop_16bit(
                &self.raw,
                crop,
                self.effective_film_type(),
                self.stock_preset,
                self.strip_film_base,
                config.color_space,
            );
            if self.pre_inverted && self.film_type == FilmType::BlackAndWhiteNegative {
                for px in img16.pixels.chunks_exact_mut(3) {
                    let l = (0.2126 * px[0] as f32 + 0.7152 * px[1] as f32 + 0.0722 * px[2] as f32)
                        .round()
                        .clamp(0.0, 65535.0) as u16;
                    px[0] = l;
                    px[1] = l;
                    px[2] = l;
                }
            }
            write_tiff_16bit(&file_path, &img16, config.compression)?;

            results.push(ExportedFile {
                crop_id: crop.id,
                frame_index: frame_number,
                path: file_path.to_string_lossy().into_owned(),
                width: img16.width,
                height: img16.height,
            });
        }

        Ok(results)
    }

    /// Writes the immutable, un-inverted 16-bit linear raw buffer to a lossless TIFF
    /// (without an embedded ICC profile) for non-destructive archival and future re-export.
    pub fn save_raw_tiff(
        &self,
        path: impl AsRef<std::path::Path>,
        compression: TiffCompression,
    ) -> Result<(), EngineError> {
        write_raw_tiff_16bit(path, &self.raw, compression)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pipeline::transform_pixel_linear;
    use crate::tiff_io::{decode_tiff_16bit, encode_tiff_16bit};
    use crate::types::{
        ChannelLevels, ExportTemplateContext, OutputImage16, PerChannelLevels, TiffCompression,
    };

    /// Synthesizes a 16-bit linear C-41 negative with orange mask base (R=0.80, G=0.38, B=0.18),
    /// a neutral mid-gray patch in the center, and a dark dust speck.
    fn make_synthetic_c41(width: u32, height: u32) -> RawImage {
        let base = [0.80f32, 0.38, 0.18];
        let mut pixels = vec![0u16; (width as usize) * (height as usize) * 3];

        for y in 0..height {
            for x in 0..width {
                let idx = ((y as usize) * (width as usize) + (x as usize)) * 3;
                // Border = pure unexposed film base (orange mask)
                let in_frame = x >= width / 8
                    && x < width * 7 / 8
                    && y >= height / 8
                    && y < height * 7 / 8;

                // Inside frame: density D = 0.45 across all 3 channels (neutral 18% gray positive)
                // T = 10^(-0.45) = 0.354813
                let t = if in_frame { 10.0f32.powf(-0.45) } else { 1.0 };
                let r = (base[0] * t * 65535.0).round() as u16;
                let g = (base[1] * t * 65535.0).round() as u16;
                let b = (base[2] * t * 65535.0).round() as u16;
                pixels[idx] = r;
                pixels[idx + 1] = g;
                pixels[idx + 2] = b;
            }
        }

        // Inject a sharp 1-pixel dust speck at the center (blocks light -> near 0 transmittance)
        let cx = width / 2;
        let cy = height / 2;
        let cidx = ((cy as usize) * (width as usize) + (cx as usize)) * 3;
        pixels[cidx] = 100;
        pixels[cidx + 1] = 80;
        pixels[cidx + 2] = 60;

        RawImage::new(width, height, 3200.0, pixels, "Synthetic C41").unwrap()
    }

    #[test]
    fn orange_mask_neutralization_produces_neutral_gray() {
        let base = FilmBaseSample {
            r: 0.80,
            g: 0.38,
            b: 0.18,
        };
        let t = 10.0f32.powf(-0.45);
        let raw_px = [base.r * t, base.g * t, base.b * t];
        let pos = transform_pixel_linear(
            raw_px,
            FilmType::C41ColorNegative,
            FilmStockPreset::Generic,
            base,
            &AdjustmentParams::default(),
        );
        // Should neutralize orange cast completely -> R == G == B ~= 0.18
        assert!((pos[0] - 0.18).abs() < 1e-3, "R={}", pos[0]);
        assert!((pos[1] - 0.18).abs() < 1e-3, "G={}", pos[1]);
        assert!((pos[2] - 0.18).abs() < 1e-3, "B={}", pos[2]);
    }

    #[test]
    fn e6_positive_bypasses_inversion() {
        let raw_px = [0.5, 0.25, 0.125];
        let pos = transform_pixel_linear(
            raw_px,
            FilmType::E6Positive,
            FilmStockPreset::Generic,
            FilmBaseSample::default(),
            &AdjustmentParams::default(),
        );
        assert!((pos[0] - 0.5).abs() < 1e-3);
        assert!((pos[1] - 0.25).abs() < 1e-3);
        assert!((pos[2] - 0.125).abs() < 1e-3);
    }

    #[test]
    fn bw_negative_produces_monochrome_output() {
        let raw_px = [0.25, 0.10, 0.04];
        let pos = transform_pixel_linear(
            raw_px,
            FilmType::BlackAndWhiteNegative,
            FilmStockPreset::IlfordHP5Plus,
            FilmBaseSample::default(),
            &AdjustmentParams::default(),
        );
        assert!((pos[0] - pos[1]).abs() < 1e-5);
        assert!((pos[1] - pos[2]).abs() < 1e-5);
    }

    #[test]
    fn stock_presets_apply_distinct_sensitometry() {
        let base = FilmBaseSample::default();
        let raw_px = [base.r * 0.2, base.g * 0.2, base.b * 0.2];
        let generic = transform_pixel_linear(
            raw_px,
            FilmType::C41ColorNegative,
            FilmStockPreset::Generic,
            base,
            &AdjustmentParams::default(),
        );
        let ektar = transform_pixel_linear(
            raw_px,
            FilmType::C41ColorNegative,
            FilmStockPreset::KodakEktar100,
            base,
            &AdjustmentParams::default(),
        );
        let superia = transform_pixel_linear(
            raw_px,
            FilmType::C41ColorNegative,
            FilmStockPreset::FujiSuperia400,
            base,
            &AdjustmentParams::default(),
        );
        assert_ne!(generic, ektar);
        assert_ne!(ektar, superia);
    }

    #[test]
    fn chroma_denoise_reduces_color_noise_while_preserving_luma() {
        let w = 16u32;
        let h = 16u32;
        let mut buf = vec![0.0f32; (w * h * 3) as usize];
        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) * 3) as usize;
                // Alternating red/blue chroma checkerboard around ~0.5 luma
                if (x + y) % 2 == 0 {
                    buf[idx] = 0.65;
                    buf[idx + 1] = 0.48;
                    buf[idx + 2] = 0.35;
                } else {
                    buf[idx] = 0.35;
                    buf[idx + 1] = 0.48;
                    buf[idx + 2] = 0.65;
                }
            }
        }
        let cidx = ((8 * w + 8) * 3) as usize;
        let before_luma = 0.2126 * buf[cidx] + 0.7152 * buf[cidx + 1] + 0.0722 * buf[cidx + 2];
        let before_spread = (buf[cidx] - buf[cidx + 2]).abs();

        crate::heal::apply_chroma_denoise(&mut buf, w, h, 1.0);

        let after_luma = 0.2126 * buf[cidx] + 0.7152 * buf[cidx + 1] + 0.0722 * buf[cidx + 2];
        let after_spread = (buf[cidx] - buf[cidx + 2]).abs();

        assert!((after_luma - before_luma).abs() < 0.01, "Luma shifted");
        assert!(after_spread < before_spread * 0.25, "Chroma noise not reduced: {} -> {}", before_spread, after_spread);
    }

    #[test]
    fn luma_denoise_smooths_flat_noise_while_preserving_edges() {
        let w = 16u32;
        let h = 16u32;
        let mut buf = vec![0.0f32; (w * h * 3) as usize];
        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) * 3) as usize;
                // Left half: dark ~0.15 with +-0.02 noise; Right half: bright ~0.85
                let v = if x < 8 {
                    if (x + y) % 2 == 0 { 0.17 } else { 0.13 }
                } else {
                    0.85
                };
                buf[idx] = v;
                buf[idx + 1] = v;
                buf[idx + 2] = v;
            }
        }
        let flat_a = ((4 * w + 4) * 3) as usize;
        let flat_b = ((4 * w + 5) * 3) as usize;
        let edge_left = ((4 * w + 7) * 3) as usize;
        let edge_right = ((4 * w + 8) * 3) as usize;

        crate::heal::apply_luma_denoise(&mut buf, w, h, 1.0);

        let flat_diff = (buf[flat_a] - buf[flat_b]).abs();
        let edge_step = (buf[edge_right] - buf[edge_left]).abs();
        assert!(flat_diff < 0.015, "Flat luma noise should be smoothed, got {}", flat_diff);
        assert!(edge_step > 0.60, "Sharp edge should be preserved, got {}", edge_step);
    }

    #[test]
    fn per_channel_levels_monotonic_and_clamped() {
        let lv = ChannelLevels {
            black_point: 0.1,
            white_point: 0.9,
            gamma: 1.2,
        };
        assert_eq!(lv.apply(0.05), 0.0);
        assert_eq!(lv.apply(0.95), 1.0);
        assert!(lv.apply(0.5) > 0.5); // gamma > 1 brightens midtones
        assert!(lv.apply(0.3) < lv.apply(0.6));
    }

    #[test]
    fn auto_dust_and_manual_spot_heal_reduce_defect() {
        let raw = make_synthetic_c41(128, 128);
        let mut session = StripSession::new(raw);
        let crop_id = session.add_crop(0.2, 0.2, 0.6, 0.6, "Frame 01".into());

        // Without healing, center pixel is a bright white speck after negative inversion
        let unhealed = session
            .render_crop_preview(crop_id, OutputColorSpace::SRGB)
            .unwrap();
        let center_idx = ((unhealed.height / 2) * unhealed.width + (unhealed.width / 2)) as usize * 4;
        let neighbor_idx = center_idx + 12;
        let unhealed_diff = (unhealed.rgba[center_idx] as i32 - unhealed.rgba[neighbor_idx] as i32).abs();
        assert!(unhealed_diff > 40, "Expected visible dust defect, got diff={}", unhealed_diff);

        // Enable auto-dust
        let mut adj = AdjustmentParams::default();
        adj.auto_dust_enabled = true;
        adj.auto_dust_sensitivity = 0.7;
        session.update_crop_adjustments(crop_id, adj).unwrap();

        let auto_healed = session
            .render_crop_preview(crop_id, OutputColorSpace::SRGB)
            .unwrap();
        let auto_diff = (auto_healed.rgba[center_idx] as i32 - auto_healed.rgba[neighbor_idx] as i32).abs();
        assert!(auto_diff < 5, "Auto-dust should heal speck, got diff={}", auto_diff);

        // Disable auto-dust and verify manual spot-heal at center (0.5, 0.5)
        session
            .update_crop_adjustments(crop_id, AdjustmentParams::default())
            .unwrap();
        session
            .add_spot_heal(
                crop_id,
                SpotHealOp {
                    x: 0.5,
                    y: 0.5,
                    radius: 0.04,
                },
            )
            .unwrap();
        let manual_healed = session
            .render_crop_preview(crop_id, OutputColorSpace::SRGB)
            .unwrap();
        let manual_diff = (manual_healed.rgba[center_idx] as i32 - manual_healed.rgba[neighbor_idx] as i32).abs();
        assert!(manual_diff < 5, "Manual spot-heal should heal speck, got diff={}", manual_diff);
    }

    #[test]
    fn tiff_16bit_lzw_and_uncompressed_roundtrip_with_icc() {
        let mut pixels = Vec::with_capacity(64 * 48 * 3);
        for y in 0..48u16 {
            for x in 0..64u16 {
                pixels.push(x * 1000);
                pixels.push(y * 1200);
                pixels.push((x + y) * 500);
            }
        }
        let img = OutputImage16 {
            width: 64,
            height: 48,
            dpi: 3200.0,
            pixels: pixels.clone(),
            color_space: OutputColorSpace::DisplayP3,
        };

        for comp in [TiffCompression::None, TiffCompression::Lzw] {
            let encoded = encode_tiff_16bit(&img, comp).unwrap();
            let (decoded, icc) = decode_tiff_16bit(&encoded).unwrap();
            assert_eq!(decoded.width, 64);
            assert_eq!(decoded.height, 48);
            assert_eq!(decoded.pixels, pixels, "Round-trip mismatch for {:?}", comp);
            let icc_bytes = icc.expect("ICC profile must be embedded in TIFF tag 34675");
            assert_eq!(&icc_bytes[36..40], b"acsp");
        }
    }

    #[test]
    fn naming_template_expansion_and_batch_export() {
        let ctx = ExportTemplateContext {
            roll: "Roll 042".into(),
            stock: "Portra 400".into(),
            scanner: "Epson V550".into(),
            date: "2026-12-11".into(),
        };
        let name = expand_naming_template("{roll}_{frame:02}_{stock}_{scanner}_{date}", 3, &ctx);
        assert_eq!(name, "Roll_042_03_Portra_400_Epson_V550_2026-12-11.tif");

        let raw = make_synthetic_c41(160, 80);
        let mut session = StripSession::new(raw);
        let c1 = session.add_crop(0.1, 0.1, 0.35, 0.8, "Frame 1".into());
        let c2 = session.add_crop(0.55, 0.1, 0.35, 0.8, "Frame 2".into());
        assert_ne!(c1, c2);

        let mut adj2 = AdjustmentParams::default();
        adj2.levels = PerChannelLevels {
            master: ChannelLevels {
                black_point: 0.02,
                white_point: 0.98,
                gamma: 1.05,
            },
            ..Default::default()
        };
        session.update_crop_adjustments(c2, adj2).unwrap();

        let tmp = std::env::temp_dir().join("film_scanner_engine_test_export");
        let _ = fs::remove_dir_all(&tmp);
        let cfg = ExportConfig {
            output_dir: tmp.to_string_lossy().into_owned(),
            naming_template: "{roll}_{frame:02}_{stock}".into(),
            color_space: OutputColorSpace::AdobeRGB,
            compression: TiffCompression::Lzw,
            context: ctx,
        };
        let exported = session.batch_export(&cfg).unwrap();
        assert_eq!(exported.len(), 2);
        for f in &exported {
            let data = fs::read(&f.path).unwrap();
            let (decoded, icc) = decode_tiff_16bit(&data).unwrap();
            assert_eq!(decoded.width, f.width);
            assert_eq!(decoded.height, f.height);
            assert!(icc.is_some());
        }
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn v550_tpu_bare_lamp_does_not_corrupt_film_base_or_crop_auto() {
        // Simulate an Epson V550 TPU scan:
        // - Top 25%: bare white TPU backlight (1.0, 1.0, 1.0)
        // - Left/right 10%: black plastic holder (0.01, 0.01, 0.01)
        // - Middle: C-41 strip with orange base (0.72, 0.34, 0.16) and a neutral gray patch
        let w = 200u32;
        let h = 160u32;
        let base_r = 0.72f32;
        let base_g = 0.34f32;
        let base_b = 0.16f32;
        let mut pixels = vec![0u16; (w * h * 3) as usize];

        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) * 3) as usize;
                let (r, g, b) = if y < 40 {
                    (0.99, 0.99, 0.99) // bare TPU backlight
                } else if x < 20 || x >= 180 {
                    (0.01, 0.01, 0.01) // black holder
                } else if y < 55 || y >= 145 || x < 35 || x >= 165 {
                    (base_r, base_g, base_b) // unexposed orange film base
                } else {
                    // Exposed neutral negative gradient inside the frame
                    let t = (x - 35) as f32 / 130.0;
                    let att = 0.25 + 0.55 * t;
                    (base_r * att, base_g * att, base_b * att)
                };
                pixels[idx] = (r * 65535.0) as u16;
                pixels[idx + 1] = (g * 65535.0) as u16;
                pixels[idx + 2] = (b * 65535.0) as u16;
            }
        }

        let raw = RawImage {
            width: w,
            height: h,
            dpi: 3200.0,
            pixels,
            scanner_name: "Epson Perfection V550".into(),
        };
        let mut session = StripSession::new(raw);
        let fb = session.strip_film_base();
        assert!(
            fb.r < 0.80 && fb.r > fb.g * 1.5 && fb.g > fb.b * 1.5,
            "Film base must ignore bare TPU lamp and recover orange mask, got {:?}",
            fb
        );

        let crop_id = session.add_crop(0.18, 0.35, 0.64, 0.55, "Frame 01".into());
        session.auto_calibrate_crop(crop_id).unwrap();
        let preview = session
            .render_crop_preview(crop_id, OutputColorSpace::SRGB)
            .unwrap();
        let center_idx = ((preview.height / 2) * preview.width + (preview.width / 2)) as usize * 4;
        let r = preview.rgba[center_idx] as i32;
        let g = preview.rgba[center_idx + 1] as i32;
        let b = preview.rgba[center_idx + 2] as i32;
        let spread = (r - g).abs().max((g - b).abs()).max((r - b).abs());
        assert!(
            spread < 20,
            "Neutral negative frame after Auto should stay neutral, got RGB=({},{},{})",
            r, g, b
        );
    }

    #[test]
    fn detect_frame_crops_finds_dual_lane_v550_frames() {
        // Simulate a vertical Epson V550 TPU prescan (240x400) with 2 side-by-side strip lanes
        // separated by black plastic holder, each containing 2 exposed negative frames.
        let w = 240u32;
        let h = 400u32;
        let mut pixels = vec![0u16; (w * h * 3) as usize];
        let base = [0.74f32, 0.35f32, 0.16f32];

        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) * 3) as usize;
                let in_left_lane = x >= 24 && x < 104;
                let in_right_lane = x >= 136 && x < 216;
                let in_frame_1 = y >= 30 && y < 170;
                let in_frame_2 = y >= 210 && y < 350;

                let rgb = if y < 12 {
                    [0.98, 0.98, 0.98] // bare TPU backlight top gap
                } else if !in_left_lane && !in_right_lane {
                    [0.01, 0.01, 0.01] // black plastic holder dividers
                } else if (in_frame_1 || in_frame_2)
                    && ((in_left_lane && x >= 30 && x < 98) || (in_right_lane && x >= 142 && x < 210))
                {
                    // Exposed negative image content
                    let att = 0.32 + 0.18 * (((x + y) % 17) as f32 / 17.0);
                    [base[0] * att, base[1] * att, base[2] * att]
                } else {
                    base // unexposed orange inter-frame & side rebates
                };

                pixels[idx] = (rgb[0] * 65535.0) as u16;
                pixels[idx + 1] = (rgb[1] * 65535.0) as u16;
                pixels[idx + 2] = (rgb[2] * 65535.0) as u16;
            }
        }

        let raw = RawImage {
            width: w,
            height: h,
            dpi: 600.0,
            pixels,
            scanner_name: "Epson Perfection V550".into(),
        };
        let mut session = StripSession::new(raw);
        let frames = session.detect_frame_crops();
        assert_eq!(frames.len(), 4, "Expected 4 frames across 2 TPU lanes, got {:?}", frames);
        // Left lane frames should have x < 0.5, right lane frames x > 0.5
        assert!(frames[0].x < 0.45 && frames[1].x < 0.45);
        assert!(frames[2].x > 0.45 && frames[3].x > 0.45);
    }

    #[test]
    fn detect_frame_crops_splits_four_frames_with_narrow_gaps() {
        // Simulate 4 frames in a single 120 strip (160x600) separated by narrow (~2% height) rebates.
        let w = 160u32;
        let h = 600u32;
        let mut pixels = vec![0u16; (w * h * 3) as usize];
        let base = [0.74f32, 0.35f32, 0.16f32];
        let frame_ranges = [(30u32, 150u32), (162u32, 282u32), (294u32, 414u32), (426u32, 546u32)];

        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) * 3) as usize;
                let in_film_x = x >= 20 && x < 140;
                let in_frame_y = frame_ranges.iter().any(|&(y0, y1)| y >= y0 && y < y1);
                let rgb = if !in_film_x {
                    [0.01, 0.01, 0.01]
                } else if in_frame_y && x >= 26 && x < 134 {
                    let att = 0.35 + 0.15 * (((x + y) % 13) as f32 / 13.0);
                    [base[0] * att, base[1] * att, base[2] * att]
                } else {
                    base
                };
                pixels[idx] = (rgb[0] * 65535.0) as u16;
                pixels[idx + 1] = (rgb[1] * 65535.0) as u16;
                pixels[idx + 2] = (rgb[2] * 65535.0) as u16;
            }
        }

        let raw = RawImage {
            width: w,
            height: h,
            dpi: 600.0,
            pixels,
            scanner_name: "Epson Perfection V550".into(),
        };
        let mut session = StripSession::new(raw);
        let frames = session.detect_frame_crops();
        assert_eq!(frames.len(), 4, "Expected 4 frames in single strip, got {:?}", frames);
    }

    #[test]
    fn detect_frame_crops_splits_merged_span_using_film_size() {
        // 4 square (6x6) frames touching with near-zero gaps on a 120 strip (160x600)
        let w = 160u32;
        let h = 600u32;
        let mut pixels = vec![0u16; (w * h * 3) as usize];
        let base = [0.74f32, 0.35f32, 0.16f32];

        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) * 3) as usize;
                let in_film_x = x >= 20 && x < 140;
                let in_exposed = y >= 40 && y < 520 && x >= 26 && x < 134;
                let rgb = if !in_film_x {
                    [0.01, 0.01, 0.01]
                } else if in_exposed {
                    let att = 0.35 + 0.12 * (((x + y) % 11) as f32 / 11.0);
                    [base[0] * att, base[1] * att, base[2] * att]
                } else {
                    base
                };
                pixels[idx] = (rgb[0] * 65535.0) as u16;
                pixels[idx + 1] = (rgb[1] * 65535.0) as u16;
                pixels[idx + 2] = (rgb[2] * 65535.0) as u16;
            }
        }

        let raw = RawImage {
            width: w,
            height: h,
            dpi: 600.0,
            pixels,
            scanner_name: "Epson Perfection V550".into(),
        };
        let mut session = StripSession::new(raw);
        let frames = session.detect_frame_crops_with_ratio(1.0);
        assert_eq!(frames.len(), 4, "Expected 6x6 ratio to split 4 frames, got {:?}", frames);
    }

    #[test]
    fn auto_calibrate_crop_computes_independent_settings_per_frame() {
        // Frame 1 (left): bright warm-tinted negative; Frame 2 (right): dark cool-tinted negative.
        let w = 200u32;
        let h = 100u32;
        let base = [0.74f32, 0.35f32, 0.16f32];
        let mut pixels = vec![0u16; (w * h * 3) as usize];

        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) * 3) as usize;
                let rgb = if x < 100 {
                    // Frame 1: denser negative (bright scene) with stronger red attenuation
                    let t = (x as f32 / 100.0) * 0.4 + 0.2;
                    [base[0] * t * 0.75, base[1] * t, base[2] * t * 1.1]
                } else {
                    // Frame 2: thinner negative (dark scene) with stronger blue attenuation
                    let t = ((x - 100) as f32 / 100.0) * 0.3 + 0.5;
                    [base[0] * t * 1.1, base[1] * t, base[2] * t * 0.7]
                };
                pixels[idx] = (rgb[0].clamp(0.0, 1.0) * 65535.0) as u16;
                pixels[idx + 1] = (rgb[1].clamp(0.0, 1.0) * 65535.0) as u16;
                pixels[idx + 2] = (rgb[2].clamp(0.0, 1.0) * 65535.0) as u16;
            }
        }

        let raw = RawImage {
            width: w,
            height: h,
            dpi: 600.0,
            pixels,
            scanner_name: "Epson Perfection V550".into(),
        };
        let mut session = StripSession::new(raw);
        let c1 = session.add_crop(0.05, 0.1, 0.4, 0.8, "Frame 01".into());
        let c2 = session.add_crop(0.55, 0.1, 0.4, 0.8, "Frame 02".into());

        let adj1 = session.auto_calibrate_crop(c1).unwrap();
        let adj2 = session.auto_calibrate_crop(c2).unwrap();

        assert!(
            (adj1.exposure_ev - adj2.exposure_ev).abs() > 0.2,
            "Expected distinct EV per frame: {:?} vs {:?}",
            adj1.exposure_ev,
            adj2.exposure_ev
        );
        assert!(
            (adj1.levels.red.white_point - adj2.levels.red.white_point).abs() > 0.05
                || (adj1.levels.blue.white_point - adj2.levels.blue.white_point).abs() > 0.05,
            "Expected distinct per-channel levels per frame: {:?} vs {:?}",
            adj1.levels,
            adj2.levels
        );

        // Also verify Full Strip preview renders each crop with its own independent adjustments
        // even when preview_adjustments changes.
        let mut bright_adj = adj1.clone();
        bright_adj.exposure_ev = 2.0;
        session.update_crop_adjustments(c1, bright_adj).unwrap();

        let preview_a = session.render_strip_preview(Some(&adj2), OutputColorSpace::SRGB);
        let preview_b = session.render_strip_preview(Some(&adj1), OutputColorSpace::SRGB);
        let px_c1_a = preview_a.rgba[((50 * w + 50) * 4) as usize];
        let px_c1_b = preview_b.rgba[((50 * w + 50) * 4) as usize];
        let px_c2_a = preview_a.rgba[((50 * w + 150) * 4) as usize];
        let px_c2_b = preview_b.rgba[((50 * w + 150) * 4) as usize];
        assert_eq!(px_c1_a, px_c1_b, "Frame 1 in strip preview must not change when selection changes");
        assert_eq!(px_c2_a, px_c2_b, "Frame 2 in strip preview must not change when selection changes");
    }

    #[test]
    fn flip_horizontal_and_white_balance_eyedropper_work() {
        let w = 64u32;
        let h = 64u32;
        let mut pixels = vec![0u16; (w * h * 3) as usize];
        let base = [0.76f32, 0.36f32, 0.16f32];
        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) * 3) as usize;
                let att = 0.25 + 0.5 * (x as f32 / (w - 1) as f32);
                pixels[idx] = (base[0] * att * 65535.0) as u16;
                pixels[idx + 1] = (base[1] * att * 1.15 * 65535.0).min(65535.0) as u16;
                pixels[idx + 2] = (base[2] * att * 0.72 * 65535.0) as u16;
            }
        }

        let raw = RawImage {
            width: w,
            height: h,
            dpi: 1200.0,
            pixels,
            scanner_name: "Test".into(),
        };
        let mut session = StripSession::new(raw);
        let cid = session.add_crop(0.0, 0.0, 1.0, 1.0, "Frame 01".into());
        session.sample_white_balance(cid, 0.5, 0.5).unwrap();
        let balanced = session.render_crop_preview(cid, OutputColorSpace::SRGB).unwrap();
        let mid = ((balanced.height / 2) * balanced.width + (balanced.width / 2)) as usize * 4;
        let r = balanced.rgba[mid] as i32;
        let g = balanced.rgba[mid + 1] as i32;
        let b = balanced.rgba[mid + 2] as i32;
        assert!(
            (r - g).abs().max((g - b).abs()).max((r - b).abs()) <= 8,
            "WB eyedropper should neutralize sampled spot, got RGB=({},{},{})",
            r, g, b
        );

        let unflipped_left = balanced.rgba[((balanced.height / 2) * balanced.width + 4) as usize * 4];
        session.update_crop_geometry(cid, 0.0, 0.0, 1.0, 1.0, 0, 0.0, true).unwrap();
        let flipped = session.render_crop_preview(cid, OutputColorSpace::SRGB).unwrap();
        let flipped_right = flipped.rgba[((flipped.height / 2) * flipped.width + (flipped.width - 5)) as usize * 4];
        assert!(
            (unflipped_left as i32 - flipped_right as i32).abs() <= 4,
            "Horizontal flip should mirror left to right ({} vs {})",
            unflipped_left, flipped_right
        );
    }

    #[test]
    fn pre_inverted_v550_strip_detects_four_frames_and_auto_balances() {
        // Simulate Epson V550 .negativeTransparency prescan:
        // - Left lane: bare black glass (0.003)
        // - Holder dividers: bright white (0.96)
        // - Right lane: dark rebate (0.022) + 4 flat blue-cast positive frames
        let w = 240u32;
        let h = 640u32;
        let mut pixels = vec![0u16; (w * h * 3) as usize];
        let frame_ys = [(200u32, 290u32), (305, 395), (410, 500), (515, 605)];

        for y in 0..h {
            for x in 0..w {
                let idx = ((y * w + x) * 3) as usize;
                let rgb = if x >= 15 && x < 100 {
                    [0.003f32, 0.003, 0.003] // bare glass in left lane
                } else if x >= 140 && x < 225 {
                    if y < 190 {
                        [0.003, 0.003, 0.003] // bare glass above strip
                    } else if frame_ys.iter().any(|&(y0, y1)| y >= y0 && y < y1) {
                        // Neutral ramp with heavy V550 blue cast (R 0.03..0.10, G 0.05..0.22, B 0.09..0.48)
                        let t = (x - 140) as f32 / 85.0;
                        [0.03 + 0.07 * t, 0.05 + 0.17 * t, 0.09 + 0.39 * t]
                    } else {
                        [0.018, 0.022, 0.030] // dark unexposed inter-frame rebate
                    }
                } else {
                    [0.98, 0.96, 0.90] // white inverted plastic holder
                };
                pixels[idx] = (rgb[0] * 65535.0) as u16;
                pixels[idx + 1] = (rgb[1] * 65535.0) as u16;
                pixels[idx + 2] = (rgb[2] * 65535.0) as u16;
            }
        }

        let raw = RawImage {
            width: w,
            height: h,
            dpi: 300.0,
            pixels,
            scanner_name: "Epson Perfection V550".into(),
        };
        let mut session = StripSession::new(raw);
        session.set_pre_inverted(true);
        let frames = session.detect_frame_crops_with_ratio(1.5);
        assert_eq!(frames.len(), 4, "Expected 4 frames on pre-inverted V550 strip, got {:?}", frames);

        for f in &frames {
            session.auto_calibrate_crop(f.id).unwrap();
            let preview = session.render_crop_preview(f.id, OutputColorSpace::SRGB).unwrap();
            let mid = ((preview.height / 2) * preview.width + (preview.width / 2)) as usize * 4;
            let r = preview.rgba[mid] as i32;
            let g = preview.rgba[mid + 1] as i32;
            let b = preview.rgba[mid + 2] as i32;
            let spread = (r - g).abs().max((g - b).abs()).max((r - b).abs());
            assert!(
                spread <= 18,
                "Pre-inverted Auto should remove blue cast on neutral ramp, got RGB=({},{},{})",
                r, g, b
            );
        }
    }

    #[test]
    fn raw_tiff_16bit_round_trip_bit_exact() {
        use crate::tiff_io::encode_raw_tiff_16bit;

        let raw = make_synthetic_c41(48, 36);
        for compression in [TiffCompression::None, TiffCompression::Lzw] {
            let bytes = encode_raw_tiff_16bit(&raw, compression).unwrap();
            let (decoded, icc) = decode_tiff_16bit(&bytes).unwrap();
            assert!(icc.is_none(), "Raw archival TIFF must not embed an ICC profile");
            assert_eq!(decoded.width, raw.width);
            assert_eq!(decoded.height, raw.height);
            assert!((decoded.dpi - raw.dpi).abs() < 0.05);
            assert_eq!(decoded.pixels, raw.pixels, "16-bit linear raw samples must round-trip bit-exact");
        }
    }
}
