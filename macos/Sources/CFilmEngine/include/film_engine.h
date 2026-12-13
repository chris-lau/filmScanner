#ifndef FILM_ENGINE_H
#define FILM_ENGINE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct EngineSession EngineSession;

typedef struct {
    float r;
    float g;
    float b;
} FilmBaseSampleC;

typedef struct {
    float black_point;
    float white_point;
    float gamma;
} ChannelLevelsC;

typedef struct {
    ChannelLevelsC master;
    ChannelLevelsC red;
    ChannelLevelsC green;
    ChannelLevelsC blue;
} PerChannelLevelsC;

typedef struct {
    float exposure_ev;
    float contrast;
    float warmth;
    float tint;
    PerChannelLevelsC levels;
    uint8_t has_film_base_override;
    FilmBaseSampleC film_base_override;
    uint8_t auto_dust_enabled;
    float auto_dust_sensitivity;
    float chroma_denoise;
    float luma_denoise;
} AdjustmentsC;

typedef struct {
    float x;
    float y;
    float radius;
} SpotHealOpC;

typedef struct {
    uint32_t width;
    uint32_t height;
    uint8_t *rgba_ptr;
    size_t rgba_len;
    uint32_t hist_r[256];
    uint32_t hist_g[256];
    uint32_t hist_b[256];
    uint32_t hist_luma[256];
} PreviewBufferC;

typedef struct {
    uint32_t count;
    char **paths;
    uint32_t *widths;
    uint32_t *heights;
} ExportResultC;

EngineSession *engine_session_create(
    const uint16_t *pixels,
    size_t pixel_count,
    uint32_t width,
    uint32_t height,
    double dpi,
    const char *scanner_name
);

void engine_session_destroy(EngineSession *session);

void engine_session_set_film_type(EngineSession *session, uint32_t film_type);

void engine_session_set_pre_inverted(EngineSession *session, uint8_t pre_inverted);

void engine_session_set_stock_preset(EngineSession *session, uint32_t stock_preset);

FilmBaseSampleC engine_session_get_strip_film_base(const EngineSession *session);

void engine_session_set_strip_film_base(EngineSession *session, FilmBaseSampleC base);

int32_t engine_session_sample_eyedropper(
    EngineSession *session,
    float norm_x,
    float norm_y,
    uint32_t target_crop_id_or_zero,
    FilmBaseSampleC *out_sample
);

typedef struct {
    uint32_t id;
    float x;
    float y;
    float width;
    float height;
} DetectedCropC;

int32_t engine_session_detect_frames(
    EngineSession *session,
    float along_to_across_ratio,
    DetectedCropC *out_crops,
    uint32_t max_crops
);

uint32_t engine_session_add_crop(
    EngineSession *session,
    float x,
    float y,
    float width,
    float height,
    const char *label
);

uint8_t engine_session_remove_crop(EngineSession *session, uint32_t crop_id);

int32_t engine_session_update_crop_geometry(
    EngineSession *session,
    uint32_t crop_id,
    float x,
    float y,
    float width,
    float height,
    uint8_t rotation_quarter_turns,
    float straighten_degrees,
    uint8_t flip_horizontal
);

int32_t engine_session_sample_white_balance(
    EngineSession *session,
    uint32_t crop_id,
    float norm_x,
    float norm_y,
    AdjustmentsC *out_adjustments
);

int32_t engine_session_update_crop_adjustments(
    EngineSession *session,
    uint32_t crop_id,
    AdjustmentsC adj
);

int32_t engine_session_auto_calibrate_crop(
    EngineSession *session,
    uint32_t crop_id,
    AdjustmentsC *out_adj
);

int32_t engine_session_add_spot_heal(
    EngineSession *session,
    uint32_t crop_id,
    SpotHealOpC op
);

int32_t engine_session_pop_spot_heal(EngineSession *session, uint32_t crop_id);

int32_t engine_session_clear_spot_heals(EngineSession *session, uint32_t crop_id);

int32_t engine_session_render_strip_preview(
    const EngineSession *session,
    const AdjustmentsC *optional_adj,
    uint32_t output_color_space,
    PreviewBufferC *out_preview
);

int32_t engine_session_render_crop_preview(
    const EngineSession *session,
    uint32_t crop_id,
    uint32_t output_color_space,
    PreviewBufferC *out_preview
);

void engine_free_preview(PreviewBufferC *preview);

char *engine_preview_filename(
    const char *tmpl,
    uint32_t frame_num,
    const char *roll,
    const char *stock,
    const char *scanner,
    const char *date
);

void engine_free_string(char *s);

int32_t engine_session_batch_export(
    const EngineSession *session,
    const char *output_dir,
    const char *naming_template,
    uint32_t color_space,
    uint32_t compression,
    const char *roll,
    const char *stock,
    const char *scanner,
    const char *date,
    ExportResultC *out_result
);

void engine_free_export_result(ExportResultC *result);

int32_t engine_session_save_raw_tiff(
    const EngineSession *session,
    const char *path,
    uint32_t compression
);

int32_t engine_decode_tiff_16bit(
    const uint8_t *data,
    size_t len,
    uint16_t **out_pixels,
    size_t *out_pixel_count,
    uint32_t *out_width,
    uint32_t *out_height,
    double *out_dpi
);

void engine_free_u16_buffer(uint16_t *ptr, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* FILM_ENGINE_H */
