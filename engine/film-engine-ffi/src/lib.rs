use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::ptr;
use std::slice;

use film_engine::template::expand_naming_template;
use film_engine::tiff_io::decode_tiff_16bit;
use film_engine::types::{
    AdjustmentParams, ChannelLevels, ExportConfig, ExportTemplateContext, FilmBaseSample,
    FilmStockPreset, FilmType, OutputColorSpace, PerChannelLevels, PreviewFrame, RawImage,
    SpotHealOp, TiffCompression,
};
use film_engine::StripSession;

/// Opaque handle to a Rust `StripSession`.
pub struct EngineSession {
    inner: StripSession,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FilmBaseSampleC {
    pub r: f32,
    pub g: f32,
    pub b: f32,
}

impl From<FilmBaseSample> for FilmBaseSampleC {
    fn from(s: FilmBaseSample) -> Self {
        Self {
            r: s.r,
            g: s.g,
            b: s.b,
        }
    }
}

impl From<FilmBaseSampleC> for FilmBaseSample {
    fn from(s: FilmBaseSampleC) -> Self {
        Self {
            r: s.r,
            g: s.g,
            b: s.b,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ChannelLevelsC {
    pub black_point: f32,
    pub white_point: f32,
    pub gamma: f32,
}

impl From<ChannelLevelsC> for ChannelLevels {
    fn from(c: ChannelLevelsC) -> Self {
        Self {
            black_point: c.black_point,
            white_point: c.white_point,
            gamma: c.gamma,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct PerChannelLevelsC {
    pub master: ChannelLevelsC,
    pub red: ChannelLevelsC,
    pub green: ChannelLevelsC,
    pub blue: ChannelLevelsC,
}

impl From<PerChannelLevelsC> for PerChannelLevels {
    fn from(p: PerChannelLevelsC) -> Self {
        Self {
            master: p.master.into(),
            red: p.red.into(),
            green: p.green.into(),
            blue: p.blue.into(),
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct AdjustmentsC {
    pub exposure_ev: f32,
    pub contrast: f32,
    pub warmth: f32,
    pub tint: f32,
    pub levels: PerChannelLevelsC,
    pub has_film_base_override: u8,
    pub film_base_override: FilmBaseSampleC,
    pub auto_dust_enabled: u8,
    pub auto_dust_sensitivity: f32,
    pub chroma_denoise: f32,
    pub luma_denoise: f32,
}

impl AdjustmentsC {
    fn into_params(self, existing_heals: Vec<SpotHealOp>) -> AdjustmentParams {
        AdjustmentParams {
            exposure_ev: self.exposure_ev,
            contrast: self.contrast,
            warmth: self.warmth,
            tint: self.tint,
            levels: self.levels.into(),
            film_base_override: if self.has_film_base_override != 0 {
                Some(self.film_base_override.into())
            } else {
                None
            },
            auto_dust_enabled: self.auto_dust_enabled != 0,
            auto_dust_sensitivity: self.auto_dust_sensitivity,
            chroma_denoise: self.chroma_denoise,
            luma_denoise: self.luma_denoise,
            spot_heals: existing_heals,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct SpotHealOpC {
    pub x: f32,
    pub y: f32,
    pub radius: f32,
}

#[repr(C)]
pub struct PreviewBufferC {
    pub width: u32,
    pub height: u32,
    pub rgba_ptr: *mut u8,
    pub rgba_len: usize,
    pub hist_r: [u32; 256],
    pub hist_g: [u32; 256],
    pub hist_b: [u32; 256],
    pub hist_luma: [u32; 256],
}

#[repr(C)]
pub struct ExportResultC {
    pub count: u32,
    pub paths: *mut *mut c_char,
    pub widths: *mut u32,
    pub heights: *mut u32,
}

unsafe fn cstr_to_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    CStr::from_ptr(ptr).to_string_lossy().into_owned()
}

fn parse_film_type(v: u32) -> FilmType {
    match v {
        1 => FilmType::BlackAndWhiteNegative,
        2 => FilmType::E6Positive,
        _ => FilmType::C41ColorNegative,
    }
}

fn parse_color_space(v: u32) -> OutputColorSpace {
    match v {
        0 => OutputColorSpace::SRGB,
        2 => OutputColorSpace::AdobeRGB,
        _ => OutputColorSpace::DisplayP3,
    }
}

fn parse_compression(v: u32) -> TiffCompression {
    match v {
        0 => TiffCompression::None,
        _ => TiffCompression::Lzw,
    }
}

fn fill_preview_c(frame: PreviewFrame, out: &mut PreviewBufferC) {
    let mut boxed = frame.rgba.into_boxed_slice();
    let ptr = boxed.as_mut_ptr();
    let len = boxed.len();
    std::mem::forget(boxed);

    out.width = frame.width;
    out.height = frame.height;
    out.rgba_ptr = ptr;
    out.rgba_len = len;
    out.hist_r = frame.histogram.red;
    out.hist_g = frame.histogram.green;
    out.hist_b = frame.histogram.blue;
    out.hist_luma = frame.histogram.luma;
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_create(
    pixels: *const u16,
    pixel_count: usize,
    width: u32,
    height: u32,
    dpi: f64,
    scanner_name: *const c_char,
) -> *mut EngineSession {
    if pixels.is_null() || pixel_count == 0 {
        return ptr::null_mut();
    }
    let slice = slice::from_raw_parts(pixels, pixel_count);
    let name = cstr_to_string(scanner_name);
    match RawImage::new(width, height, dpi, slice.to_vec(), name) {
        Ok(raw) => Box::into_raw(Box::new(EngineSession {
            inner: StripSession::new(raw),
        })),
        Err(_) => ptr::null_mut(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_destroy(session: *mut EngineSession) {
    if !session.is_null() {
        drop(Box::from_raw(session));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_set_film_type(
    session: *mut EngineSession,
    film_type: u32,
) {
    if let Some(s) = session.as_mut() {
        s.inner.set_film_type(parse_film_type(film_type));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_set_pre_inverted(
    session: *mut EngineSession,
    pre_inverted: u8,
) {
    if let Some(s) = session.as_mut() {
        s.inner.set_pre_inverted(pre_inverted != 0);
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_set_stock_preset(
    session: *mut EngineSession,
    stock_preset: u32,
) {
    if let Some(s) = session.as_mut() {
        s.inner.set_stock_preset(FilmStockPreset::from_u32(stock_preset));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_get_strip_film_base(
    session: *const EngineSession,
) -> FilmBaseSampleC {
    match session.as_ref() {
        Some(s) => s.inner.strip_film_base().into(),
        None => FilmBaseSample::default().into(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_set_strip_film_base(
    session: *mut EngineSession,
    base: FilmBaseSampleC,
) {
    if let Some(s) = session.as_mut() {
        s.inner.set_strip_film_base(base.into());
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_sample_eyedropper(
    session: *mut EngineSession,
    norm_x: f32,
    norm_y: f32,
    target_crop_id_or_zero: u32,
    out_sample: *mut FilmBaseSampleC,
) -> i32 {
    let Some(s) = session.as_mut() else {
        return -1;
    };
    let target = if target_crop_id_or_zero == 0 {
        None
    } else {
        Some(target_crop_id_or_zero)
    };
    match s.inner.sample_eyedropper(norm_x, norm_y, target) {
        Ok(sample) => {
            if let Some(out) = out_sample.as_mut() {
                *out = sample.into();
            }
            0
        }
        Err(_) => -2,
    }
}

#[repr(C)]
pub struct DetectedCropC {
    pub id: u32,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_detect_frames(
    session: *mut EngineSession,
    along_to_across_ratio: f32,
    out_crops: *mut DetectedCropC,
    max_crops: u32,
) -> i32 {
    let Some(s) = session.as_mut() else {
        return -1;
    };
    let crops = s.inner.detect_frame_crops_with_ratio(along_to_across_ratio);
    let count = crops.len().min(max_crops as usize);
    if !out_crops.is_null() {
        for (i, c) in crops.iter().take(count).enumerate() {
            *out_crops.add(i) = DetectedCropC {
                id: c.id,
                x: c.x,
                y: c.y,
                width: c.width,
                height: c.height,
            };
        }
    }
    count as i32
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_add_crop(
    session: *mut EngineSession,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    label: *const c_char,
) -> u32 {
    let Some(s) = session.as_mut() else {
        return 0;
    };
    s.inner.add_crop(x, y, width, height, cstr_to_string(label))
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_remove_crop(
    session: *mut EngineSession,
    crop_id: u32,
) -> u8 {
    match session.as_mut() {
        Some(s) => u8::from(s.inner.remove_crop(crop_id)),
        None => 0,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_update_crop_geometry(
    session: *mut EngineSession,
    crop_id: u32,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    rotation_quarter_turns: u8,
    straighten_degrees: f32,
    flip_horizontal: u8,
) -> i32 {
    let Some(s) = session.as_mut() else {
        return -1;
    };
    match s.inner.update_crop_geometry(
        crop_id,
        x,
        y,
        width,
        height,
        rotation_quarter_turns,
        straighten_degrees,
        flip_horizontal != 0,
    ) {
        Ok(()) => 0,
        Err(_) => -2,
    }
}

impl From<AdjustmentParams> for AdjustmentsC {
    fn from(adj: AdjustmentParams) -> Self {
        Self {
            exposure_ev: adj.exposure_ev,
            contrast: adj.contrast,
            warmth: adj.warmth,
            tint: adj.tint,
            levels: PerChannelLevelsC {
                master: ChannelLevelsC {
                    black_point: adj.levels.master.black_point,
                    white_point: adj.levels.master.white_point,
                    gamma: adj.levels.master.gamma,
                },
                red: ChannelLevelsC {
                    black_point: adj.levels.red.black_point,
                    white_point: adj.levels.red.white_point,
                    gamma: adj.levels.red.gamma,
                },
                green: ChannelLevelsC {
                    black_point: adj.levels.green.black_point,
                    white_point: adj.levels.green.white_point,
                    gamma: adj.levels.green.gamma,
                },
                blue: ChannelLevelsC {
                    black_point: adj.levels.blue.black_point,
                    white_point: adj.levels.blue.white_point,
                    gamma: adj.levels.blue.gamma,
                },
            },
            has_film_base_override: u8::from(adj.film_base_override.is_some()),
            film_base_override: adj.film_base_override.unwrap_or_default().into(),
            auto_dust_enabled: u8::from(adj.auto_dust_enabled),
            auto_dust_sensitivity: adj.auto_dust_sensitivity,
            chroma_denoise: adj.chroma_denoise,
            luma_denoise: adj.luma_denoise,
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_sample_white_balance(
    session: *mut EngineSession,
    crop_id: u32,
    norm_x: f32,
    norm_y: f32,
    out_adjustments: *mut AdjustmentsC,
) -> i32 {
    let Some(s) = session.as_mut() else {
        return -1;
    };
    match s.inner.sample_white_balance(crop_id, norm_x, norm_y) {
        Ok(adj) => {
            if !out_adjustments.is_null() {
                *out_adjustments = adj.into();
            }
            0
        }
        Err(_) => -2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_update_crop_adjustments(
    session: *mut EngineSession,
    crop_id: u32,
    adj: AdjustmentsC,
) -> i32 {
    let Some(s) = session.as_mut() else {
        return -1;
    };
    let existing_heals = s
        .inner
        .crops()
        .iter()
        .find(|c| c.id == crop_id)
        .map(|c| c.adjustments.spot_heals.clone())
        .unwrap_or_default();
    match s
        .inner
        .update_crop_adjustments(crop_id, adj.into_params(existing_heals))
    {
        Ok(()) => 0,
        Err(_) => -2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_auto_calibrate_crop(
    session: *mut EngineSession,
    crop_id: u32,
    out_adj: *mut AdjustmentsC,
) -> i32 {
    let Some(s) = session.as_mut() else {
        return -1;
    };
    match s.inner.auto_calibrate_crop(crop_id) {
        Ok(adj) => {
            if let Some(out) = out_adj.as_mut() {
                *out = adj.into();
            }
            0
        }
        Err(_) => -2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_add_spot_heal(
    session: *mut EngineSession,
    crop_id: u32,
    op: SpotHealOpC,
) -> i32 {
    let Some(s) = session.as_mut() else {
        return -1;
    };
    match s.inner.add_spot_heal(
        crop_id,
        SpotHealOp {
            x: op.x,
            y: op.y,
            radius: op.radius,
        },
    ) {
        Ok(cnt) => cnt as i32,
        Err(_) => -2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_pop_spot_heal(
    session: *mut EngineSession,
    crop_id: u32,
) -> i32 {
    let Some(s) = session.as_mut() else {
        return -1;
    };
    match s.inner.pop_spot_heal(crop_id) {
        Ok(cnt) => cnt as i32,
        Err(_) => -2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_clear_spot_heals(
    session: *mut EngineSession,
    crop_id: u32,
) -> i32 {
    let Some(s) = session.as_mut() else {
        return -1;
    };
    match s.inner.clear_spot_heals(crop_id) {
        Ok(()) => 0,
        Err(_) => -2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_render_strip_preview(
    session: *const EngineSession,
    optional_adj: *const AdjustmentsC,
    output_color_space: u32,
    out_preview: *mut PreviewBufferC,
) -> i32 {
    let (Some(s), Some(out)) = (session.as_ref(), out_preview.as_mut()) else {
        return -1;
    };
    let adj_opt = optional_adj
        .as_ref()
        .map(|a| a.into_params(Vec::new()));
    let frame = s
        .inner
        .render_strip_preview(adj_opt.as_ref(), parse_color_space(output_color_space));
    fill_preview_c(frame, out);
    0
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_render_crop_preview(
    session: *const EngineSession,
    crop_id: u32,
    output_color_space: u32,
    out_preview: *mut PreviewBufferC,
) -> i32 {
    let (Some(s), Some(out)) = (session.as_ref(), out_preview.as_mut()) else {
        return -1;
    };
    match s
        .inner
        .render_crop_preview(crop_id, parse_color_space(output_color_space))
    {
        Ok(frame) => {
            fill_preview_c(frame, out);
            0
        }
        Err(_) => -2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_free_preview(preview: *mut PreviewBufferC) {
    if let Some(p) = preview.as_mut() {
        if !p.rgba_ptr.is_null() && p.rgba_len > 0 {
            let slice = slice::from_raw_parts_mut(p.rgba_ptr, p.rgba_len);
            drop(Box::from_raw(slice as *mut [u8]));
            p.rgba_ptr = ptr::null_mut();
            p.rgba_len = 0;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_preview_filename(
    tmpl: *const c_char,
    frame_num: u32,
    roll: *const c_char,
    stock: *const c_char,
    scanner: *const c_char,
    date: *const c_char,
) -> *mut c_char {
    let ctx = ExportTemplateContext {
        roll: cstr_to_string(roll),
        stock: cstr_to_string(stock),
        scanner: cstr_to_string(scanner),
        date: cstr_to_string(date),
    };
    let rendered = expand_naming_template(&cstr_to_string(tmpl), frame_num as usize, &ctx);
    CString::new(rendered)
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

#[no_mangle]
pub unsafe extern "C" fn engine_free_string(s: *mut c_char) {
    if !s.is_null() {
        drop(CString::from_raw(s));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_batch_export(
    session: *const EngineSession,
    output_dir: *const c_char,
    naming_template: *const c_char,
    color_space: u32,
    compression: u32,
    roll: *const c_char,
    stock: *const c_char,
    scanner: *const c_char,
    date: *const c_char,
    out_result: *mut ExportResultC,
) -> i32 {
    let (Some(s), Some(out)) = (session.as_ref(), out_result.as_mut()) else {
        return -1;
    };
    let cfg = ExportConfig {
        output_dir: cstr_to_string(output_dir),
        naming_template: cstr_to_string(naming_template),
        color_space: parse_color_space(color_space),
        compression: parse_compression(compression),
        context: ExportTemplateContext {
            roll: cstr_to_string(roll),
            stock: cstr_to_string(stock),
            scanner: cstr_to_string(scanner),
            date: cstr_to_string(date),
        },
    };
    match s.inner.batch_export(&cfg) {
        Ok(files) => {
            let count = files.len();
            let mut paths: Vec<*mut c_char> = Vec::with_capacity(count);
            let mut widths: Vec<u32> = Vec::with_capacity(count);
            let mut heights: Vec<u32> = Vec::with_capacity(count);
            for f in files {
                paths.push(
                    CString::new(f.path)
                        .map(CString::into_raw)
                        .unwrap_or(ptr::null_mut()),
                );
                widths.push(f.width);
                heights.push(f.height);
            }
            let mut paths_box = paths.into_boxed_slice();
            let mut widths_box = widths.into_boxed_slice();
            let mut heights_box = heights.into_boxed_slice();

            out.count = count as u32;
            out.paths = paths_box.as_mut_ptr();
            out.widths = widths_box.as_mut_ptr();
            out.heights = heights_box.as_mut_ptr();

            std::mem::forget(paths_box);
            std::mem::forget(widths_box);
            std::mem::forget(heights_box);
            0
        }
        Err(_) => -2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_free_export_result(result: *mut ExportResultC) {
    if let Some(r) = result.as_mut() {
        let count = r.count as usize;
        if !r.paths.is_null() && count > 0 {
            let paths = slice::from_raw_parts_mut(r.paths, count);
            for &p in paths.iter() {
                if !p.is_null() {
                    drop(CString::from_raw(p));
                }
            }
            drop(Box::from_raw(paths as *mut [*mut c_char]));
        }
        if !r.widths.is_null() && count > 0 {
            let ws = slice::from_raw_parts_mut(r.widths, count);
            drop(Box::from_raw(ws as *mut [u32]));
        }
        if !r.heights.is_null() && count > 0 {
            let hs = slice::from_raw_parts_mut(r.heights, count);
            drop(Box::from_raw(hs as *mut [u32]));
        }
        r.count = 0;
        r.paths = ptr::null_mut();
        r.widths = ptr::null_mut();
        r.heights = ptr::null_mut();
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_session_save_raw_tiff(
    session: *const EngineSession,
    path: *const c_char,
    compression: u32,
) -> i32 {
    let Some(s) = session.as_ref() else {
        return -1;
    };
    let path_str = cstr_to_string(path);
    if path_str.is_empty() {
        return -1;
    }
    match s
        .inner
        .save_raw_tiff(&path_str, parse_compression(compression))
    {
        Ok(()) => 0,
        Err(_) => -2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_decode_tiff_16bit(
    data: *const u8,
    len: usize,
    out_pixels: *mut *mut u16,
    out_pixel_count: *mut usize,
    out_width: *mut u32,
    out_height: *mut u32,
    out_dpi: *mut f64,
) -> i32 {
    if data.is_null() || len == 0 {
        return -1;
    }
    let slice = slice::from_raw_parts(data, len);
    match decode_tiff_16bit(slice) {
        Ok((img, _icc)) => {
            let mut boxed = img.pixels.into_boxed_slice();
            let ptr = boxed.as_mut_ptr();
            let cnt = boxed.len();
            std::mem::forget(boxed);
            if !out_pixels.is_null() {
                *out_pixels = ptr;
            }
            if !out_pixel_count.is_null() {
                *out_pixel_count = cnt;
            }
            if !out_width.is_null() {
                *out_width = img.width;
            }
            if !out_height.is_null() {
                *out_height = img.height;
            }
            if !out_dpi.is_null() {
                *out_dpi = img.dpi;
            }
            0
        }
        Err(_) => -2,
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_free_u16_buffer(ptr: *mut u16, len: usize) {
    if !ptr.is_null() && len > 0 {
        let slice = slice::from_raw_parts_mut(ptr, len);
        drop(Box::from_raw(slice as *mut [u16]));
    }
}
