# FilmScanner Quick Reference

A practical step-by-step guide for scanning, adjusting, and exporting film while preserving original film color.

---

## 1. End-to-End Workflow

### Step 1 — Select Film & Scan (Left Sidebar)
1. Choose your **Film Type** (`C-41`, `B&W`, or `E-6`) and **Stock Preset** first — this sets the right scanner mode and inversion curve.
2. Acquire your scan:
   - **35mm (Plustek 7200):** Click **Scan Frame** (3600 DPI 16-bit linear raw). When finished with the frame, advance the holder and click **Next Frame**.
   - **120 Strip (Epson V550):** Click **Prescan Strip** (600 DPI overview; frames are auto-detected). Adjust crop boxes (or pick an aspect ratio in the bottom HUD and click **Detect Frames**), **double-click** a frame to focus, then click **Scan Crop** (2400 DPI, green `2400` badge) or **Scan & Export All**.
   - **Existing File:** Drag and drop any `.tif` or `.filmscan.json` onto the window, or press **`⌘O`**.

### Step 2 — Auto Calibrate (Top of Adjust Tab)
- Click **Auto** right below the Histogram for a clean starting point. **Auto** calibrates all three stages at once:
  - Estimates the **Film Base** (if not manually picked)
  - Sets **Exposure** for balanced midtones without blowing out highlights
  - Sets **R / G / B** `Black Pt` & `White Pt` to remove color casts, while leaving **Master** levels clean (`0.0 / 1.0 / 1.0`)
- *(Optional, C-41 & B&W only)* If you want to sample the orange mask yourself, click **Pick Base** (`⌃4`) in the **Film Base** section and click an unexposed film border once.
- On multi-frame strips, **Apply All** copies the current frame's adjustments to every frame; **Reset All** resets the current frame.

### Step 3 — Fine-Tune Exposure, Color & Luminosity
- **Overall brightness & contrast:** Adjust **Exposure** and **Contrast**.
- **Color balance:** If scene lighting has a color cast, click **WB Picker** (`⌃2`) on a neutral gray/white object, or gently nudge **Warmth** / **Tint**.
- **Fine luminosity (`Per-Channel Levels`):** Stay on **Master** (`Black Pt`, `Gamma`, `White Pt`) so R, G, and B scale together without shifting original film colors. Only switch to **R / G / B** if a color cast remains specifically in the shadows or highlights.
- **Watch the Histogram while adjusting** (see Section 2 below) and press **`⌘\`** anytime for **Before / After**.

### Step 4 — Dust & Scratch Healing
1. Switch to **Focused Frame** (`⌘F`) and zoom to **1:1** (`⌘1`).
2. Select **Spot Heal** (`⌃3`) — a live brush ring shows the exact size under your cursor.
3. Adjust **Brush** size in the bottom HUD and click dust specks to heal (`⌘Z` to undo).
4. For dusty strips, toggle **Auto-Dust Pass** in the inspector before manual touch-ups.

### Step 5 — Save or Export
- **Save (`⌘S`):** Saves the un-inverted 16-bit `.raw.tif` + `.filmscan.json` sidecar in `Raw/`. Re-opening either file restores all crops, adjustments, and spot heals non-destructively. Subsequent saves only update the tiny `.filmscan.json`.
- **Batch Export (`⌘E`):** Exports finished frames as `16-bit TIFF`, `JPEG (sRGB)`, or `TIFF + JPEG`. Frames with a green `2400` badge automatically export from their high-res scan. Click any exported filename (or **Finder**) to reveal it in Finder.

---

## 2. Reading the Histogram & Clipping Dots (While Adjusting)

The **Histogram** at the top of the Adjust tab is a live gauge — watch the two small dots in its top corners (click either dot or press **`⌘J`** to toggle the **Clipping Overlay**: blue = shadows, red = highlights):

- **Top-right dot turns orange** (highlights clipping to pure white):
  1. If **Master → White Pt** is below `1.000`, raise it toward `1.000`.
  2. Lower **Exposure** until the spike pulls off the right wall, then raise **Master → Gamma** slightly to keep midtones bright.
- **Top-left dot turns cyan** (shadows clipping to pure black):
  1. Make sure your crop box doesn't include the black film holder/rebate.
  2. If **Master → Black Pt** is above `0.000`, lower it toward `0.000`.
  3. Raise **Master → Gamma** slightly (or lower **Contrast** slightly to `0.85–0.95`).

**Is the detail lost or recoverable?**  
Temporarily drag **Exposure** down (for bright sky) or up (for dark shadows). If texture reappears, the detail is still on the negative. If it turns flat gray or featureless black, it was lost at capture.

---

## 3. Slider Tricks & Keyboard Shortcuts

- **Double-click any slider title** to reset just that slider to its default.
- **Click a slider** to focus it, then use **`←` / `→`** for fine steps (`Shift` for 5×), and **`↑` / `↓`** to move between sliders.
- A **small colored dot** next to a slider title means it has been moved off its default value.

| Shortcut | Action |
| :--- | :--- |
| `⌘O` | Open Scan (`.tif` / `.filmscan.json`) |
| `⌘S` | Save Raw + Adjustments sidecar |
| `⌘E` | Export Frames |
| `⌘F` | Toggle Full Strip / Focused Frame |
| `⌘\` | Toggle Before / After (Original vs. Adjusted) |
| `⌘J` | Toggle Clipping Overlay (Blue = Shadows, Red = Highlights) |
| `⌘⌥S` / `⌘⌥I` | Toggle Left Sidebar / Right Inspector |
| `⌘-` / `⌘+` | Zoom Out / Zoom In |
| `⌘0` | Fit to Window |
| `⌘1` | Zoom 100% (1:1 pixels) |
| `⌥[` / `⌥]` | Previous / Next Frame on strip |
| `⌘[` / `⌘]` | Rotate Selected Frame 90° CCW / CW |
| `⌘⌫` | Delete Selected Frame |
| `⌃1` / `⌃2` / `⌃3` | Switch Tool: Crop / WB Picker / Spot Heal |
| `⌃4` | Pick Film Base (C-41 / B&W border eyedropper) |
| `⌘Z` | Undo last Spot Heal (when Spot Heal is active) |
| `←` / `→` (`Shift`) | Nudge focused slider fine / 5× coarse |
| `↑` / `↓` | Move focus to previous / next slider |
| Double-click crop | Enter Focused Frame on that crop |
| Double-click slider label | Reset that single slider |
