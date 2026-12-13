use crate::parallel::parallel_for_rows;
use crate::types::SpotHealOp;

/// Apply optional automated dust & scratch removal in linear RGB f32 space.
/// Detects sharp local outliers (dark dust specks on negatives/positives or bright scratches)
/// by comparing each pixel against a 5x5 local median and blending detected outliers with the median.
pub fn apply_auto_dust(buf: &mut [f32], width: u32, height: u32, sensitivity: f32) {
    let w = width as usize;
    let h = height as usize;
    if w < 5 || h < 5 {
        return;
    }
    let sens = sensitivity.clamp(0.0, 1.0);
    // Relative/log-density outlier threshold: higher sensitivity -> lower relative threshold
    let rel_threshold = 0.10 + (1.0 - sens) * 0.40;
    let abs_floor = 0.003;
    let src = buf.to_vec();
    let row_stride = w * 3;

    parallel_for_rows(buf, row_stride, |y, dst_row| {
        if y < 2 || y + 2 >= h {
            return;
        }
        let mut r_win = [0.0f32; 9];
        let mut g_win = [0.0f32; 9];
        let mut b_win = [0.0f32; 9];

        for x in 2..(w - 2) {
            // Sample 8-ring at distance 2 plus 1-ring neighbor (rejecting center 1-2px dust)
            let offsets: [(isize, isize); 9] = [
                (-2, -2),
                (0, -2),
                (2, -2),
                (-2, 0),
                (2, 0),
                (-2, 2),
                (0, 2),
                (2, 2),
                (0, -1),
            ];
            for (k, (dx, dy)) in offsets.iter().enumerate() {
                let sx = (x as isize + dx) as usize;
                let sy = (y as isize + dy) as usize;
                let idx = (sy * w + sx) * 3;
                r_win[k] = src[idx];
                g_win[k] = src[idx + 1];
                b_win[k] = src[idx + 2];
            }
            let mr = median9(&mut r_win);
            let mg = median9(&mut g_win);
            let mb = median9(&mut b_win);

            let c_idx = (y * w + x) * 3;
            let cr = src[c_idx];
            let cg = src[c_idx + 1];
            let cb = src[c_idx + 2];

            // Relative deviation in linear transmittance (works across dense & thin film regions)
            let rel_r = (cr - mr).abs() / mr.max(0.015);
            let rel_g = (cg - mg).abs() / mg.max(0.015);
            let rel_b = (cb - mb).abs() / mb.max(0.015);
            let rel_diff = rel_r.max(rel_g).max(rel_b);
            let abs_diff = (cr - mr).abs().max((cg - mg).abs()).max((cb - mb).abs());

            // Local relative spread so we preserve real high-contrast edges
            let rel_spread = ((r_win[7] - r_win[1]) / mr.max(0.015))
                .max((g_win[7] - g_win[1]) / mg.max(0.015))
                .max((b_win[7] - b_win[1]) / mb.max(0.015));

            if abs_diff > abs_floor && rel_diff > rel_threshold && rel_diff > rel_spread * 1.45 {
                let alpha = ((rel_diff - rel_threshold) / (rel_threshold * 0.25)).clamp(0.0, 1.0);
                let o = x * 3;
                dst_row[o] = cr * (1.0 - alpha) + mr * alpha;
                dst_row[o + 1] = cg * (1.0 - alpha) + mg * alpha;
                dst_row[o + 2] = cb * (1.0 - alpha) + mb * alpha;
            }
        }
    });
}

/// Apply non-destructive manual spot-heal operations in normalized crop coordinates.
/// Uses annular boundary sampling with smooth cosine-feathered radial inpainting so the healed
/// region matches surrounding texture/luminance seamlessly at both proxy and full resolution.
pub fn apply_spot_heals(buf: &mut [f32], width: u32, height: u32, ops: &[SpotHealOp]) {
    if ops.is_empty() || width < 4 || height < 4 {
        return;
    }
    let w = width as i32;
    let h = height as i32;
    let longest = width.max(height) as f32;

    for op in ops {
        let cx = op.x.clamp(0.0, 1.0) * (width - 1) as f32;
        let cy = op.y.clamp(0.0, 1.0) * (height - 1) as f32;
        let r = (op.radius.clamp(0.001, 0.25) * longest).max(2.0);
        let r_ceil = r.ceil() as i32;

        let x0 = (cx.floor() as i32 - r_ceil).max(0);
        let x1 = (cx.ceil() as i32 + r_ceil).min(w - 1);
        let y0 = (cy.floor() as i32 - r_ceil).max(0);
        let y1 = (cy.ceil() as i32 + r_ceil).min(h - 1);

        // Snapshot local neighborhood including outer boundary ring for clean sampling
        let ring_pad = (r_ceil + 4).min(64);
        let sx0 = (x0 - ring_pad).max(0);
        let sx1 = (x1 + ring_pad).min(w - 1);
        let sy0 = (y0 - ring_pad).max(0);
        let sy1 = (y1 + ring_pad).min(h - 1);
        let sw = (sx1 - sx0 + 1) as usize;
        let sh = (sy1 - sy0 + 1) as usize;

        let mut patch = vec![0.0f32; sw * sh * 3];
        for py in 0..sh {
            let gy = (sy0 + py as i32) as usize;
            let src_start = (gy * (width as usize) + (sx0 as usize)) * 3;
            let dst_start = py * sw * 3;
            patch[dst_start..dst_start + sw * 3]
                .copy_from_slice(&buf[src_start..src_start + sw * 3]);
        }

        let sample_patch = |gx: f32, gy: f32| -> [f32; 3] {
            let ix = gx.round().clamp(sx0 as f32, sx1 as f32) as i32 - sx0;
            let iy = gy.round().clamp(sy0 as f32, sy1 as f32) as i32 - sy0;
            let idx = ((iy as usize) * sw + (ix as usize)) * 3;
            [patch[idx], patch[idx + 1], patch[idx + 2]]
        };

        // For each pixel inside the heal disk, interpolate from 8 boundary ring samples
        // weighted by inverse distance (harmonic-like smooth fill) and feather near edge.
        let ring_r = r + 2.5;
        let mut ring_pts = [([0.0f32; 2], [0.0f32; 3]); 16];
        for (i, slot) in ring_pts.iter_mut().enumerate() {
            let angle = (i as f32) * std::f32::consts::TAU / 16.0;
            let rx = (cx + angle.cos() * ring_r).clamp(sx0 as f32, sx1 as f32);
            let ry = (cy + angle.sin() * ring_r).clamp(sy0 as f32, sy1 as f32);
            *slot = ([rx, ry], sample_patch(rx, ry));
        }

        for py in y0..=y1 {
            for px in x0..=x1 {
                let dx = px as f32 - cx;
                let dy = py as f32 - cy;
                let dist = (dx * dx + dy * dy).sqrt();
                if dist > r {
                    continue;
                }

                // Inverse-distance weighted interpolation from boundary ring
                let mut acc = [0.0f32; 3];
                let mut w_sum = 0.0f32;
                for (pt, col) in &ring_pts {
                    let rdx = px as f32 - pt[0];
                    let rdy = py as f32 - pt[1];
                    let d2 = rdx * rdx + rdy * rdy + 1.0;
                    let weight = 1.0 / d2;
                    acc[0] += col[0] * weight;
                    acc[1] += col[1] * weight;
                    acc[2] += col[2] * weight;
                    w_sum += weight;
                }
                let fill = [acc[0] / w_sum, acc[1] / w_sum, acc[2] / w_sum];

                // Smooth cosine feather over outer 25% of radius
                let norm = dist / r;
                let blend = if norm < 0.75 {
                    1.0
                } else {
                    let t = (norm - 0.75) / 0.25;
                    0.5 * (1.0 + (t * std::f32::consts::PI).cos())
                };

                let dst_idx = ((py as usize) * (width as usize) + (px as usize)) * 3;
                buf[dst_idx] = buf[dst_idx] * (1.0 - blend) + fill[0] * blend;
                buf[dst_idx + 1] = buf[dst_idx + 1] * (1.0 - blend) + fill[1] * blend;
                buf[dst_idx + 2] = buf[dst_idx + 2] * (1.0 - blend) + fill[2] * blend;
            }
        }
    }
}

#[inline]
fn median9(v: &mut [f32; 9]) -> f32 {
    v.sort_unstable_by(|a, b| a.total_cmp(b));
    v[4]
}

/// Smooths chrominance (Cb, Cr) using a fast separable radius-6 (13x13) box filter while
/// preserving luminance (Y) 100% untouched, reducing blotchy RGB sensor color noise without
/// blurring film grain or edges.
pub fn apply_chroma_denoise(buf: &mut [f32], width: u32, height: u32, strength: f32) {
    let s = strength.clamp(0.0, 1.0);
    if s <= 0.001 || width < 3 || height < 3 {
        return;
    }

    let w = width as usize;
    let h = height as usize;
    let n = w * h;
    let radius: usize = 6;

    // Convert RGB -> Y, Cb, Cr (Rec. 709)
    let mut y_chan = vec![0.0f32; n];
    let mut cb_chan = vec![0.0f32; n];
    let mut cr_chan = vec![0.0f32; n];

    for i in 0..n {
        let idx = i * 3;
        let r = buf[idx];
        let g = buf[idx + 1];
        let b = buf[idx + 2];
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        y_chan[i] = y;
        cb_chan[i] = b - y;
        cr_chan[i] = r - y;
    }

    // Horizontal pass -> temp_cb, temp_cr
    let mut tmp_cb = vec![0.0f32; n];
    let mut tmp_cr = vec![0.0f32; n];
    for y in 0..h {
        let row = y * w;
        for x in 0..w {
            let x0 = x.saturating_sub(radius);
            let x1 = (x + radius).min(w - 1);
            let mut sum_cb = 0.0f32;
            let mut sum_cr = 0.0f32;
            for sx in x0..=x1 {
                sum_cb += cb_chan[row + sx];
                sum_cr += cr_chan[row + sx];
            }
            let cnt = (x1 - x0 + 1) as f32;
            tmp_cb[row + x] = sum_cb / cnt;
            tmp_cr[row + x] = sum_cr / cnt;
        }
    }

    // Vertical pass + reconstruct RGB preserving exact luminance Y
    let row_stride = w * 3;
    parallel_for_rows(buf, row_stride, |y, dst_row| {
        let y0 = y.saturating_sub(radius);
        let y1 = (y + radius).min(h - 1);
        let cnt = (y1 - y0 + 1) as f32;

        for x in 0..w {
            let mut sum_cb = 0.0f32;
            let mut sum_cr = 0.0f32;
            for sy in y0..=y1 {
                let k = sy * w + x;
                sum_cb += tmp_cb[k];
                sum_cr += tmp_cr[k];
            }

            let center = y * w + x;
            let luma = y_chan[center];
            let cb = cb_chan[center] * (1.0 - s) + (sum_cb / cnt) * s;
            let cr = cr_chan[center] * (1.0 - s) + (sum_cr / cnt) * s;

            let r = (luma + cr).clamp(0.0, 1.0);
            let b = (luma + cb).clamp(0.0, 1.0);
            let g = ((luma - 0.2126 * r - 0.0722 * b) / 0.7152).clamp(0.0, 1.0);

            let o = x * 3;
            dst_row[o] = r;
            dst_row[o + 1] = g;
            dst_row[o + 2] = b;
        }
    });
}

/// Edge-preserving 5x5 bilateral filter on luminance (Y) while leaving chrominance (Cb, Cr)
/// strictly untouched. Smooths flat-area grain/read noise while keeping sharp edges crisp.
pub fn apply_luma_denoise(buf: &mut [f32], width: u32, height: u32, strength: f32) {
    let s = strength.clamp(0.0, 1.0);
    if s <= 0.001 || width < 3 || height < 3 {
        return;
    }

    let w = width as usize;
    let h = height as usize;
    let n = w * h;

    let mut y_chan = vec![0.0f32; n];
    let mut cb_chan = vec![0.0f32; n];
    let mut cr_chan = vec![0.0f32; n];

    for i in 0..n {
        let idx = i * 3;
        let r = buf[idx];
        let g = buf[idx + 1];
        let b = buf[idx + 2];
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        y_chan[i] = y;
        cb_chan[i] = b - y;
        cr_chan[i] = r - y;
    }

    let sigma_s2 = 2.0 * 1.5_f32 * 1.5_f32;
    let sigma_r = 0.03 + 0.07 * s;
    let sigma_r2 = 2.0 * sigma_r * sigma_r;
    let row_stride = w * 3;

    parallel_for_rows(buf, row_stride, |y, dst_row| {
        let y0 = y.saturating_sub(2);
        let y1 = (y + 2).min(h - 1);

        for x in 0..w {
            let x0 = x.saturating_sub(2);
            let x1 = (x + 2).min(w - 1);
            let center = y * w + x;
            let yc = y_chan[center];

            let mut sum_w = 0.0f32;
            let mut sum_y = 0.0f32;

            for sy in y0..=y1 {
                let dy = (sy as isize - y as isize) as f32;
                let row_off = sy * w;
                for sx in x0..=x1 {
                    let dx = (sx as isize - x as isize) as f32;
                    let yn = y_chan[row_off + sx];
                    let dr = yn - yc;
                    let weight = (-((dx * dx + dy * dy) / sigma_s2 + (dr * dr) / sigma_r2)).exp();
                    sum_w += weight;
                    sum_y += weight * yn;
                }
            }

            let y_filt = if sum_w > 0.0 { sum_y / sum_w } else { yc };
            let y_out = yc * (1.0 - s) + y_filt * s;

            let cb = cb_chan[center];
            let cr = cr_chan[center];
            let r = (y_out + cr).clamp(0.0, 1.0);
            let b = (y_out + cb).clamp(0.0, 1.0);
            let g = ((y_out - 0.2126 * r - 0.0722 * b) / 0.7152).clamp(0.0, 1.0);

            let o = x * 3;
            dst_row[o] = r;
            dst_row[o + 1] = g;
            dst_row[o + 2] = b;
        }
    });
}
