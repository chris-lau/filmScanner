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
  - **Save (`⌘S`)** writes the un-inverted 16-bit `.raw.tif` alongside a `.filmscan.json` sidecar storing crops, adjustments, and spot heals
  - **Batch Export (`⌘E`)** to **16-bit TIFF** (Uncompressed or LZW with embedded `sRGB`, `Display P3`, or `Adobe RGB` ICC profile), **JPEG (sRGB)**, or **TIFF + JPEG**, with customizable naming templates (`{roll}`, `{frame:02}`, `{stock}`, `{scanner}`, `{date}`)

For the step-by-step scanning workflow, histogram guide, and full keyboard shortcuts reference, see [HELP.md](HELP.md) (also available in-app via the Help menu).

## Architecture

1. **Layer 1 — Hardware Abstraction Layer (`macos/Sources/FilmScannerHAL`)**
   - `Plustek7200SANEDriver`: Dynamically loads `libsane.1.dylib` via `CSaneShim` (`dlopen`), targeting the `genesys` backend for the Plustek OpticFilm 7200 with 16-bit RGB linear acquisition (`custom-gamma = false`, `gamma = 1.0`, `brightness = 0`, `contrast = 0`).
   - `EpsonV550ICADriver`: Uses macOS `ImageCaptureCore` (`ICScannerDevice` + Transparency Unit), converting Epson's embedded ICC profile directly to linear sRGB via ColorSync (with a `TRCLinearizer` fallback). Uses `.negativeTransparency` for negative film (emitting `isPreInverted = true` linear positive data) and `.positiveTransparency` for E-6 slides.
   - `VirtualFilmScannerDriver`: Generates deterministic 16-bit linear 120 medium-format strips (C-41 with orange mask + dust/scratches, B&W, E-6) and supports loading local 16-bit TIFF files.
   - All drivers emit the identical canonical `RawScanBuffer` (interleaved `UInt16` linear RGB) and have zero dependency on Layer 2 or Layer 3.

2. **Layer 2 — Platform-Independent Processing Engine (`engine/film-engine` + `engine/film-engine-ffi`)**
   - Pure Rust core with zero macOS or UI dependencies and multi-core row parallelism.
   - Maintains an immutable full-resolution 16-bit linear scan alongside a ~2048px 16-bit linear proxy for interactive `<16ms` preview updates.
   - Pipeline: Crop & Rotate/Straighten -> Optional Auto-Dust & Non-Destructive Spot-Heal -> Film-Base Sampling & C-41 Orange Mask Neutralization -> Logarithmic Density Inversion (bypassed for E-6 and pre-inverted inputs) -> Per-Channel Levels (Master/R/G/B) -> Output Color Space (`sRGB`, `Display P3`, `Adobe RGB`).
   - Exposed to Swift via a C ABI (`CFilmEngine`) and safe Swift wrapper (`FilmEngineBridge`, which also handles `.filmscan.json` sidecar persistence).

3. **Layer 3 — macOS User Interface (`macos/Sources/FilmScannerApp`)**
   - SwiftUI + AppKit interface strictly isolated to display and user input (zero image math).
   - Collapsible scanner sidebar (`⌘⌥S`) and inspector (`⌘⌥I`), interactive preview canvas, live RGB histogram, clipping overlay, and batch export.

## Project Layout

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

## Build, Bundle & Run

### Prerequisites
- macOS 14.0+ (Sonoma or later)
- Rust toolchain (`cargo`, e.g. via [rustup.rs](https://rustup.rs))
- Swift 5.9+ (Xcode Command Line Tools via `xcode-select --install`; full Xcode.app is not required)

### Build & Verify
```bash
./scripts/build.sh
```
This runs `cargo test`, builds the release Rust engine (`libfilm_engine_ffi.a`), compiles the Swift packages, and runs `FilmScannerVerify` to verify the HAL and Bridge integration.

### Run Directly
```bash
./macos/.build/debug/FilmScannerApp
```

### Create a Standalone `.app` Bundle
```bash
./scripts/bundle_app.sh          # bundles debug build into dist/FilmScanner.app
# or:
./scripts/bundle_app.sh release  # bundles release build (after `swift build -c release`)

open dist/FilmScanner.app
```

### Optional Hardware Setup

- **Epson Perfection V550 (macOS `ImageCaptureCore`):**
  Install Epson's **ICA Scanner Driver** (or **Epson Scan 2**, which installs `/Library/Image Capture/Devices/EPSON Scanner.app`) from Epson's support site so macOS can detect the V550 and its Transparency Unit. Make sure **Epson Scan 2** and Apple's **Image Capture** are closed before scanning in FilmScanner so they do not hold an exclusive USB session.

- **Plustek OpticFilm 7200 (`sane-backends`):**
  `libsane.1.dylib` is loaded dynamically at runtime via `dlopen` (searching `/opt/homebrew/lib`, `/usr/local/lib`, and `/opt/local/lib`), so `sane-backends` is not required to build or run the app. When connecting a Plustek OpticFilm 7200, install SANE via Homebrew or MacPorts:

  ```bash
  brew install sane-backends
  # Or on older Intel macOS systems via MacPorts:
  sudo port install sane-backends -avahi -snmp
  ```

## Epson Perfection V550 Notes

Because the Epson Perfection V550 connects through Apple's `ImageCaptureCore` (`EPSON ES00EB` / `EPSON Scanner.app`) rather than raw SANE CCD access, it has several hardware/driver quirks that `EpsonV550ICADriver` and `film-engine` handle specifically:

1. **Always use Negative Film mode (`.negativeTransparency`) for C-41 / B&W negatives — not Slide mode (`.positiveTransparency`):**
   - *Why:* Color negative film has a heavy orange mask that blocks most blue light, especially in bright sunlit scenes where the negative is dark/dense. In `.positiveTransparency` (Slide mode), the V550 exposes for bright, clear slides without an orange mask and applies shadow black-point clipping inside the driver — erasing up to 25%–97% of the blue channel to literal `0` before the image even reaches our app. Inverting `0` blue produces maximum blue, flooding dense frames with unrecoverable magenta/purple casts.
   - *What our app does:* `EpsonV550ICADriver` selects `.negativeTransparency` whenever negative film is chosen (`isNegativeFilm = true`), which tells the scanner hardware to boost blue exposure for the orange mask and deliver an unclipped, flat positive (`0%` black/white clipping across R, G, and B). It flags the buffer with `isPreInverted = true` so `film-engine` skips double-inversion, automatically detects frames against the dark unexposed rebates (`~0.022` linear) and white inverted holder (`~0.96`), and runs per-frame linear exposure + per-channel levels & midtone gamma calibration. Plustek OpticFilm 7200 scans remain `isPreInverted = false` and use the raw-negative log-density inversion pipeline untouched.

2. **macOS Image Capture is capped at 8-bit on the V550:**
   - Epson's macOS ICA driver only exposes `supportedBitDepths = [1, 8]` across Flatbed, Positive Transparency, and Negative Transparency (setting `.depth16Bits` produces `NSNotFound` and falls back to 8-bit). `EpsonV550ICADriver` checks `supportedBitDepths` before setting `bitDepth` so it cleanly selects 16-bit if a scanner supports it and 8-bit otherwise.
   - *Workaround for true 16-bit/channel or Digital ICE:* `ImageCaptureCore` does not expose 16-bit depth or the V550's infrared (Digital ICE) channel. If you need 48-bit (16-bit/channel) raw scans or hardware Digital ICE on dusty color rolls, scan to TIFF in **Epson Scan 2** and open the file with **Open 16-bit TIFF** (`⌘O` or drag-and-drop).

3. **Wait for the Transparency Unit (`2.70×9.54 in`) before scanning:**
   - Right after `requestOpenSession()`, `availableFunctionalUnitTypes` may not yet include the TPU and `physicalSize` can momentarily report `0×0`. `EpsonV550ICADriver` polls until the requested TPU unit is available and has non-zero `physicalSize` so Prescan never silently falls back to the `8.50×11.70 in` flatbed (which would misalign subsequent `Scan Crop` coordinates).
   - `ICScannerFunctionalUnit.scanArea` (with default `ICEXIFOrientation1`) uses a **top-left** origin (`y = 0` at the top of the TPU), matching `ScanRegionMM`.

4. **Embedded ICC Profile Linearization:**
   - Epson ICA tags TIFFs with a `Scanner RGB Profile` (`Gamma 1.80`). `EpsonV550ICADriver` renders ICC-tagged scans directly into `CGColorSpace.linearSRGB` via ColorSync so per-channel curves, primaries, and white-point adaptation are linearized accurately.

## License

FilmScanner is licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE) for details.

*All hardware and film stock names (including Epson, Plustek, Kodak, Fujifilm, and Ilford) are trademarks of their respective owners. This project is independent and is not affiliated with or endorsed by any scanner or film manufacturer.*

