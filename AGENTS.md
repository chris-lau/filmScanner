---
description: FilmScanner architecture, diagnostics-first debugging, and scanner HAL invariants
---

# FilmScanner Workspace Rules

## 1. Strict 3-Layer Separation
- **Layer 1 (`macos/Sources/FilmScannerHAL`)**: Hardware acquisition and driver linearization only. Zero film-inversion or UI dependencies.
- **Layer 2 (`engine/film-engine` + `film-engine-ffi`)**: Platform-independent Rust image math, frame detection, `Auto` calibration, healing, and 16-bit TIFF export.
- **Layer 3 (`macos/Sources/FilmScannerApp`)**: Display and user input only; no image math.

## 2. Measure Before Tuning Shared Algorithms
- **Never** adjust shared `film-engine` color or `Auto` heuristics (`auto_calibrate_crop`, `transform_pixel_linear`) to compensate for unexplained scanner output.
- First inspect the raw acquired TIFF/buffer bytes (`p02/p50/p98`, zero-clipping `%`), embedded ICC profile, and `ImageCaptureCore` / SANE unit capabilities.
- **Protect Plustek OpticFilm 7200:** Keep driver-specific workarounds (such as `isPreInverted` handling) isolated so the raw 16-bit SANE `C41ColorNegative` pipeline is never altered or regressed.

## 3. Epson V550 ImageCaptureCore (`EPSON ES00EB`) Invariants
- Epson's macOS ICA driver only exposes `supportedBitDepths = [1, 8]` (do not force `.depth16Bits` blindly; check `supportedBitDepths` first).
- Use `.negativeTransparency` (`isPreInverted = true`) for negative film—`.positiveTransparency` clips dense C-41 Blue channels to `0/255`—and use `.positiveTransparency` only for E-6 slides.
- Wait for the target transparency unit to appear in `availableFunctionalUnitTypes` and for `unit.physicalSize > 0` before calling `requestScan()`.
- `ICScannerFunctionalUnit.scanArea` with `ICEXIFOrientation1` uses **top-left** origin (`y = 0` at top), matching `ScanRegionMM`.
