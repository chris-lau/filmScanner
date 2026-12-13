# FilmScanner

A modular macOS film scanning application engineered with strict separation of concerns across a Swift Hardware Abstraction Layer, a platform-independent Rust imaging engine, and a thin SwiftUI/AppKit interface.

## Features

- **Hardware & File Support**
  - **Plustek OpticFilm 7200** (35mm) via dynamically loaded SANE (`libsane.1.dylib`, 16-bit linear raw acquisition)
  - **Epson Perfection V550** (120 medium-format strips & slides) via macOS `ImageCaptureCore` Transparency Unit
  - **Virtual Film Scanner & Local Files** — deterministic synthetic 120 strips for testing, plus drag-and-drop or `⌘O` loading of local 16-bit `.tif` scans and `.filmscan.json` sidecars
- **Film Processing & Color**
  - Emulsion modes for **C-41 Color Negative**, **B&W Negative**, and **E-6 Positive**
  - Sensitometric film stock presets: `Generic`, `Kodak Gold 200`, `Kodak UltraMax 400`, `Kodak Ektar 100`, `Kodak Portra 400`, `Fuji Superia 400`, and `Ilford HP5 Plus`
  - One-click **Auto** calibration (film-base estimation, exposure, and per-channel R/G/B black/white points), manual **Film Base** eyedropper, **WB Picker**, and **Per-Channel Levels** (Master / R / G / B)
  - Live RGB histogram with shadow/highlight clipping indicators (`⌘J`) and **Before / After** toggle (`⌘\`)
- **Multi-Frame Strip & Retouching Workflow**
  - Automatic frame detection on 120 strips with aspect-ratio presets (`Free`, `6×6`, `6×4.5`, `6×7`, `6×9`, `35mm (3:2)`), **Full Strip / Focused Frame** switching (`⌘F`), rotation/straighten/flip, and per-crop high-res (`2400 DPI`) rescanning
  - Optional **Auto-Dust Pass** and non-destructive **Spot Heal** brush with live cursor ring and undo (`⌘Z`)
- **Non-Destructive Sidecars & Batch Export**
  - **Save (`⌘S`)** writes the 16-bit linear `.raw.tif` alongside a `.filmscan.json` sidecar storing crops, adjustments, `isPreInverted`, and spot heals
  - **Batch Export (`⌘E`)** to **16-bit TIFF** (Uncompressed or LZW with embedded `sRGB`, `Display P3`, or `Adobe RGB` ICC profile), **JPEG (sRGB)**, or **TIFF + JPEG**, with customizable naming templates (`{roll}`, `{frame:02}`, `{stock}`, `{scanner}`, `{date}`)

For the step-by-step scanning workflow, histogram guide, and full keyboard shortcuts reference, see [HELP.md](HELP.md) (also available in-app via the Help menu).

## Getting Started

### Prerequisites
- macOS 14.0+ (Sonoma or later)
- Rust toolchain (`cargo`, e.g. via [rustup.rs](https://rustup.rs))
- Swift 5.9+ (Xcode Command Line Tools via `xcode-select --install`; full Xcode.app is not required)

### Build & Verify
```bash
./scripts/build.sh
```
Runs `cargo test`, builds the release Rust engine (`libfilm_engine_ffi.a`), compiles the Swift packages, and runs `FilmScannerVerify` to verify the HAL and Bridge integration.

### Run or Bundle `.app`
```bash
# Run directly
./macos/.build/debug/FilmScannerApp

# Or create a standalone .app bundle
./scripts/bundle_app.sh          # debug build -> dist/FilmScanner.app
./scripts/bundle_app.sh release  # release build (after `swift build -c release`)
open dist/FilmScanner.app
```

### Optional Hardware Setup
- **Epson Perfection V550 (macOS `ImageCaptureCore`):**
  Install Epson's **ICA Scanner Driver** (or **Epson Scan 2**, which installs `/Library/Image Capture/Devices/EPSON Scanner.app`) from Epson's support site so macOS detects the V550 and its Transparency Unit. Close **Epson Scan 2** and Apple's **Image Capture** before scanning so they do not hold an exclusive USB session.
- **Plustek OpticFilm 7200 (`sane-backends`):**
  `libsane.1.dylib` is loaded dynamically at runtime via `dlopen` (searching `/opt/homebrew/lib`, `/usr/local/lib`, and `/opt/local/lib`), so SANE is not required to build or run the app. Install it when connecting a Plustek 7200:

  ```bash
  brew install sane-backends
  # Or on older Intel macOS systems via MacPorts:
  sudo port install sane-backends -avahi -snmp
  ```

## Architecture & Imaging Pipeline

### 3-Layer Separation
1. **Layer 1 — Hardware Abstraction Layer (`macos/Sources/FilmScannerHAL`)**
   - `Plustek7200SANEDriver`: Dynamically loads `libsane.1.dylib` via `CSaneShim` (`dlopen`), targeting the `genesys` backend for true 16-bit RGB linear acquisition (`custom-gamma = false`, `gamma = 1.0`, `brightness = 0`, `contrast = 0`).
   - `EpsonV550ICADriver`: Uses macOS `ImageCaptureCore` (`ICScannerDevice` + Transparency Unit), linearizing Epson's embedded ICC profile via ColorSync/`TRCLinearizer` (see [Epson Perfection V550 Notes](#epson-perfection-v550-notes)).
   - `VirtualFilmScannerDriver`: Generates deterministic 16-bit linear 120 strips (C-41 with orange mask + dust/scratches, B&W, E-6) and loads local 16-bit TIFFs.
   - All drivers emit the identical canonical `RawScanBuffer` (interleaved `UInt16` linear RGB) with zero dependency on Layer 2 or Layer 3.
2. **Layer 2 — Platform-Independent Engine (`engine/film-engine` + `engine/film-engine-ffi`)**
   - Pure Rust core with zero macOS/UI dependencies and multi-core row parallelism.
   - Holds an immutable full-resolution 16-bit linear scan alongside a ~2048px 16-bit linear proxy for `<16ms` interactive previews.
   - Pipeline: `Crop & Rotate/Straighten` -> `Auto-Dust & Spot-Heal` -> `Film-Base Sampling & Orange Mask Neutralization` -> `Log-Density Inversion (bypassed for E-6 & pre-inverted inputs)` -> `Per-Channel Levels (Master/R/G/B)` -> `Output Color Space (sRGB / Display P3 / Adobe RGB)`.
   - Exposed to Swift via a C ABI (`CFilmEngine`) and safe Swift wrapper (`FilmEngineBridge`, which also handles `.filmscan.json` sidecars).
3. **Layer 3 — macOS UI (`macos/Sources/FilmScannerApp`)**
   - SwiftUI + AppKit interface strictly limited to display and user input (zero image math).
   - Collapsible scanner sidebar (`⌘⌥S`) and inspector (`⌘⌥I`), interactive canvas, live RGB histogram, clipping overlay, and batch export.

### Raw Archive, Sidecars & Color Pipeline

- **Why 16-bit TIFF + `.filmscan.json` (vs. DNG / FFF):**
  - Unlike Bayer-mosaic cameras, film scanners capture full RGB per pixel. A 16-bit linear `.raw.tif` holds the same optical data as a **Linear DNG** or proprietary Hasselblad/Imacon **FFF**, using an open, universal container.
  - Pairing `.raw.tif` with a human-readable `.filmscan.json` sidecar keeps untouched linear sensor data separate from crops, calibration, adjustments, and spot heals (analogous to Linear DNG + XMP).
  - Final exports write **16-bit gamma-encoded TIFF** (with an embedded ICC profile) or **JPEG** for universal compatibility across Lightroom, Photoshop, Capture One, Affinity, and macOS Preview.

- **Polarity & Tone Curve by Stage:**

| Stage | Plustek OpticFilm 7200 (SANE) | Epson Perfection V550 (ICA) |
| :--- | :--- | :--- |
| **1. Driver output** | **Uninverted** (negative) + **Linear** (16-bit) | **Inverted** (positive) + **Gamma-encoded** (8-bit + Epson ICC) |
| **2. Saved `.raw.tif`** | **Uninverted** + **Linear** (16-bit, no ICC; `isPreInverted = false`) | **Inverted** + **Linear** (16-bit, no ICC; Epson ICC gamma stripped; `isPreInverted = true`) |
| **3. Screen preview & Final export** | **Inverted** + **Gamma-encoded** (`film-engine` inverts, applies `.filmscan.json`, and encodes to `OutputColorSpace`) | **Inverted** + **Gamma-encoded** (`film-engine` skips double-inversion, applies `.filmscan.json`, and encodes to `OutputColorSpace`) |

- **Why `.filmscan.json` omits output gamma:**
  - `.filmscan.json` stores **device-independent edits in linear light** (`filmType`, `stockPreset`, `stripFilmBase`, `isPreInverted`, `crops`, `adjustments`, and `spotHeals`). *(The `gamma` field inside `levels` is the creative midtone slider, not display gamma-encoding.)*
  - **Output gamma-encoding (`OutputColorSpace`: `sRGB`, `Display P3`, `Adobe RGB`)** is a display/delivery target rather than a property of the scan. `film-engine` applies it automatically at the end of every live screen preview (default `Display P3`) and export via `encode_to_output_space`—independent of clicking **Auto**, which calibrates per-frame exposure, black/white levels, and color balance.

### Project Layout
```text
.
├── engine/
│   ├── film-engine/          # Pure Rust imaging pipeline, frame detection, healing, TIFF/ICC export
│   └── film-engine-ffi/      # C ABI static library exported to Swift
├── macos/
│   ├── Sources/
│   │   ├── CSaneShim/        # Dynamic loader (dlopen) for libsane.1.dylib
│   │   ├── CFilmEngine/      # C header & module map for film-engine-ffi
│   │   ├── FilmScannerHAL/   # Layer 1: Plustek SANE, Epson ICA, Virtual drivers
│   │   ├── FilmEngineBridge/ # Safe Swift wrapper + .filmscan.json sidecar I/O
│   │   ├── FilmScannerApp/   # Layer 3: SwiftUI/AppKit UI & app resources
│   │   └── FilmScannerVerify/# CLT-compatible HAL & Bridge verification runner
│   └── Tests/                # Swift unit & integration tests
├── scripts/
│   ├── build.sh              # Test & build Rust engine, build Swift packages, run FilmScannerVerify
│   └── bundle_app.sh         # Package dist/FilmScanner.app with Info.plist and AppIcon.icns
└── HELP.md                   # End-to-end scanning guide & keyboard shortcuts
```

## Epson Perfection V550 Notes

Because the V550 connects via Apple's `ImageCaptureCore` (`EPSON ES00EB` / `EPSON Scanner.app`) rather than raw SANE CCD access, `EpsonV550ICADriver` and `film-engine` handle four driver-specific behaviors:

1. **Negative Film mode (`.negativeTransparency`) vs. Slide mode (`.positiveTransparency`):**
   - *Why:* Dense C-41 orange masks block most blue light. In `.positiveTransparency` (Slide mode), the V550 exposes for clear slides and clips shadows inside the driver—crushing 25%–97% of the blue channel to literal `0` before the image reaches our app, causing unrecoverable magenta/purple casts on inversion.
   - *Behavior:* `EpsonV550ICADriver` selects `.negativeTransparency` for negative film (`isNegativeFilm = true`), boosting blue exposure to deliver an unclipped flat positive (`0%` R/G/B clipping) flagged `isPreInverted = true`. `film-engine` skips double-inversion, detects frames against the dark unexposed rebates (`~0.022` linear) and white inverted holder (`~0.96`), and calibrates per-frame linear exposure/levels. Plustek 7200 scans remain `isPreInverted = false` and use the raw log-density inversion pipeline untouched.

2. **8-bit ICA Cap, Banding & Workarounds:**
   - *Driver cap:* Epson's macOS ICA driver only exposes `supportedBitDepths = [1, 8]` across all units (requesting `.depth16Bits` returns `NSNotFound` and falls back to 8-bit). `EpsonV550ICADriver` checks `supportedBitDepths` before setting `bitDepth`.
   - *Why it still holds up (and when banding appears):* Although expanded to a 16-bit linear `.raw.tif` for clean downstream math, the underlying ICA capture has 8-bit (`0–255`) source precision. Because Epson's driver applies orange-mask exposure compensation, negative inversion, and `Gamma 1.80` *before* quantizing to 8-bit, all 256 steps per channel are spent on usable, perceptually spaced tones rather than wasted on the orange mask or linear highlights—so well-exposed negatives with normal adjustments hold up well. **Banding/posterization** mainly appears under heavy shadow lifts, strong contrast stretches, or aggressive grading in smooth gradients (skies, skin tones, deep shadows).
   - *True 16-bit or Digital ICE:* Neither 16-bit depth nor the V550's infrared (Digital ICE) channel is exposed via `ImageCaptureCore` (and open-source SANE on macOS does not natively support the V550's proprietary `epkowa` interpreter). For 48-bit raw scans or hardware Digital ICE on dusty color rolls, scan to TIFF in **Epson Scan 2** (or VueScan) and open it via **Open 16-bit TIFF** (`⌘O` or drag-and-drop).

3. **Transparency Unit (`2.70×9.54 in`) Polling & Coordinates:**
   - Right after `requestOpenSession()`, `availableFunctionalUnitTypes` may not yet include the TPU and `physicalSize` can momentarily report `0×0`. `EpsonV550ICADriver` polls until the target TPU is available with non-zero `physicalSize` so Prescan never silently falls back to the `8.50×11.70 in` flatbed (which would misalign `Scan Crop` coordinates).
   - `ICScannerFunctionalUnit.scanArea` (with default `ICEXIFOrientation1`) uses a **top-left** origin (`y = 0` at the top of the TPU), matching `ScanRegionMM`.

4. **Embedded ICC Linearization (Why Epson's Gamma Is Stripped from `.raw.tif`):**
   - Epson ICA tags TIFFs with a `Scanner RGB Profile` (`Gamma 1.80`). `EpsonV550ICADriver` renders ICC-tagged scans directly into `CGColorSpace.linearSRGB` via ColorSync (with a `TRCLinearizer` fallback) so per-channel curves, primaries, and white-point adaptation are linearized accurately before saving `.raw.tif`:
     1. **Prevents double-gamma:** `film-engine` always applies the target output gamma (`sRGB`, `Display P3`, or `Adobe RGB`) on preview/export; leaving `Gamma 1.80` baked in would apply a second curve and wash out the image.
     2. **Physically accurate edits:** Exposure (`+1 EV` = 2× light), white balance, and levels math behave predictably in linear light without distorting midtones or saturation.
     3. **Uniform HAL contract:** Every Layer 1 driver delivers the same 16-bit **linear** `RawScanBuffer` to Layer 2, keeping `film-engine` free of scanner-specific ICC/gamma workarounds.

## License

FilmScanner is licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE) for details.

*All hardware and film stock names (including Epson, Plustek, Kodak, Fujifilm, and Ilford) are trademarks of their respective owners. This project is independent and is not affiliated with or endorsed by any scanner or film manufacturer.*
