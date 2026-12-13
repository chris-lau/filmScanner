import SwiftUI

/// Built-in Quick Reference window opened from Help -> FilmScanner Quick Reference (⌘?).
struct HelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("FilmScanner Quick Reference")
                        .font(.title2.bold())
                    Text("Step-by-step scanning, color-accurate negative inversion, and shortcuts.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Divider()

                // 1. End-to-End Workflow
                helpSection("Step-by-Step Workflow") {
                    bullet("**1. Select Film & Scan (Left Sidebar):** Pick **Film Type** (`C-41`, `B&W`, `E-6`) and **Stock Preset** first. On 35mm click **Scan Frame** (3600 DPI); on 120 click **Prescan Strip** (600 DPI) → adjust crops → double-click a frame → **Scan Crop** (2400 DPI) or **Scan & Export All**. Or drag & drop a `.tif` / `.filmscan.json` onto the window.")
                    bullet("**2. Auto Calibrate (Top of Adjust Tab):** Click **Auto** right below the Histogram. It estimates Film Base, sets **Exposure**, and calibrates **R/G/B** levels while leaving **Master** clean (`0.0 / 1.0 / 1.0`). *(Optional: click **Pick Base (⌃4)** in Film Base to sample a clear border manually.)*")
                    bullet("**3. Exposure, Color & Luminosity:** Tweak **Exposure** and **Contrast**, or use **WB Picker (⌃2)** / **Warmth & Tint** for lighting casts. Stay on **Master** in Per-Channel Levels (`Black Pt`, `Gamma`, `White Pt`) to adjust luminosity without shifting film colors; only use **R/G/B** for stubborn shadow/highlight casts.")
                    bullet("**4. Dust Healing:** Enter **Focused Frame (⌘F)**, zoom to **1:1 (⌘1)**, select **Spot Heal (⌃3)**, size the brush in the bottom HUD, and click dust specks (**⌘Z** to undo).")
                    bullet("**5. Compare, Save & Export:** Press **⌘\\** anytime for **Before / After**. Press **⌘S** to save raw + `.filmscan.json` sidecar, or **⌘E** to export finished TIFF/JPEG files (green `2400` frames automatically export at full high-res).")
                }

                Divider()

                // 2. Reading the Histogram (While Adjusting)
                helpSection("Reading the Histogram & Clipping (While Adjusting)") {
                    Text("Watch the two dots in the top corners of the Histogram as you adjust (click either dot or press ⌘J for the Clipping Overlay):")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    HStack(alignment: .top, spacing: 10) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 9, height: 9)
                            .padding(.top, 4)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Top-right orange dot — Highlights clipping")
                                .font(.callout.bold())
                            Text("Raise Master → White Pt toward 1.000, or lower Exposure and nudge Master → Gamma up to keep midtones bright.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(alignment: .top, spacing: 10) {
                        Circle()
                            .fill(Color.cyan)
                            .frame(width: 9, height: 9)
                            .padding(.top, 4)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Top-left cyan dot — Shadows clipping")
                                .font(.callout.bold())
                            Text("Keep crop inside the black film border. Lower Master → Black Pt toward 0.000, or raise Master → Gamma / lower Contrast slightly.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text("Tip: Drag Exposure down (for bright sky) or up (for shadows). If texture reappears, the detail is still on the negative.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                }

                Divider()

                // 3. Keyboard Shortcuts & Mouse Tricks
                helpSection("Keyboard Shortcuts & Tricks") {
                    VStack(spacing: 5) {
                        shortcutRow("⌘O", "Open Scan (.tif / .filmscan.json)")
                        shortcutRow("⌘S", "Save Raw 16-bit TIFF + .filmscan.json sidecar")
                        shortcutRow("⌘E", "Export Frames")
                        shortcutRow("⌘F", "Toggle Full Strip / Focused Frame")
                        shortcutRow("⌘\\", "Toggle Before / After comparison")
                        shortcutRow("⌘J", "Toggle Clipping Overlay (Blue = Shadows, Red = Highlights)")
                        shortcutRow("⌘⌥S / ⌘⌥I", "Toggle Left Sidebar / Right Inspector")
                        shortcutRow("⌘- / ⌘+", "Zoom Out / Zoom In")
                        shortcutRow("⌘0 / ⌘1", "Fit to Window / 100% (1:1 pixels)")
                        shortcutRow("⌥[ / ⌥]", "Previous / Next Frame on strip")
                        shortcutRow("⌘[ / ⌘]", "Rotate Selected Frame 90° CCW / CW")
                        shortcutRow("⌘⌫", "Delete Selected Frame")
                        shortcutRow("⌃1 / ⌃2 / ⌃3", "Tools: Crop / WB Picker / Spot Heal")
                        shortcutRow("⌃4", "Pick Film Base (C-41 / B&W border eyedropper)")
                        shortcutRow("⌘Z", "Undo last Spot Heal (when Spot Heal active)")
                        shortcutRow("← / →", "Nudge focused slider (hold Shift for 5× step)")
                        shortcutRow("↑ / ↓", "Move focus between sliders")
                        shortcutRow("Double-click", "Crop box → Focus Frame  |  Slider title → Reset slider")
                    }
                }
            }
            .padding(20)
        }
        .frame(minWidth: 500, idealWidth: 540, minHeight: 520, idealHeight: 640)
    }

    @ViewBuilder
    private func helpSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            content()
        }
    }

    private func bullet(_ markdown: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Text("•")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text(markdown)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func shortcutRow(_ keys: String, _ description: String) -> some View {
        HStack(spacing: 10) {
            Text(keys)
                .font(.caption.monospaced().bold())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .frame(minWidth: 88, alignment: .center)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.12), lineWidth: 0.75))
            Text(description)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }
}
