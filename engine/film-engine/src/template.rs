use crate::types::ExportTemplateContext;

/// Expands a batch export naming template into a sanitized `.tif` filename.
///
/// Supported tokens:
/// - `{roll}` -> roll identifier
/// - `{frame}` -> 1-based frame index
/// - `{frame:02}`, `{frame:03}`, `{frame:04}` -> zero-padded 1-based frame index
/// - `{stock}` -> film stock name
/// - `{scanner}` -> scanner model name
/// - `{date}` -> date string (e.g. YYYY-MM-DD)
pub fn expand_naming_template(
    template: &str,
    frame_number: usize,
    ctx: &ExportTemplateContext,
) -> String {
    let mut out = if template.trim().is_empty() {
        "{roll}_{frame:02}_{stock}".to_string()
    } else {
        template.to_string()
    };

    out = out.replace("{roll}", &sanitize_token(&ctx.roll, "Roll"));
    out = out.replace("{stock}", &sanitize_token(&ctx.stock, "Film"));
    out = out.replace("{scanner}", &sanitize_token(&ctx.scanner, "Scanner"));
    out = out.replace("{date}", &sanitize_token(&ctx.date, "Date"));
    out = out.replace("{frame:04}", &format!("{:04}", frame_number));
    out = out.replace("{frame:03}", &format!("{:03}", frame_number));
    out = out.replace("{frame:02}", &format!("{:02}", frame_number));
    out = out.replace("{frame}", &frame_number.to_string());

    let cleaned = sanitize_filename(&out);
    if cleaned.to_lowercase().ends_with(".tif") || cleaned.to_lowercase().ends_with(".tiff") {
        cleaned
    } else {
        format!("{}.tif", cleaned)
    }
}

fn sanitize_token(s: &str, fallback: &str) -> String {
    let trimmed = s.trim();
    if trimmed.is_empty() {
        return fallback.to_string();
    }
    trimmed
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else if c.is_whitespace() {
                '_'
            } else {
                '-'
            }
        })
        .collect()
}

fn sanitize_filename(s: &str) -> String {
    let mut res: String = s
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.') {
                c
            } else {
                '_'
            }
        })
        .collect();
    while res.starts_with('.') {
        res.remove(0);
    }
    if res.is_empty() {
        "scan".to_string()
    } else {
        res
    }
}
