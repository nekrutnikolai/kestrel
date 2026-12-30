# Kestrel — macOS HIG & UX Design

Kestrel is designed to feel like a first-party Apple pro utility—calm, dark-neutral around photography, keyboard-driven, and strictly aligned with [Apple's Human Interface Guidelines for macOS](https://developer.apple.com/design/human-interface-guidelines).

---

## 1. Core Design Principles

1. **Group-First, Not Grid-First:** Open a 600-photo shoot and see ~45 digestible *groups* instead of 600 repetitive thumbnails.
2. **Zero-Friction Triage:** You should be able to cull an entire wildlife shoot with one hand on the keyboard and zero modal interruptions.
3. **Color-Neutral Canvas:** Use macOS system materials (vibrant translucent sidebar/toolbar) paired with a neutral-gray, Display P3 color-managed Metal viewport so UI chrome never biases exposure or white-balance judgment.
4. **Non-Destructive Confidence:** Rejects are flagged (dimmed/hidden), never silently deleted; focus stacks and panoramas always preserve their source brackets.

---

## 2. Main Window Layout (`NavigationSplitView`)

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ ● ● ●  [Source: SD Card ▾]   [Mode: Triage | Compare | Stack | Pano]  [Send] │  ← Unified Toolbar
├─────────────────┬───────────────────────────────────────┬────────────────────┤
│ SMART GROUPS    │                                       │ INSPECTOR          │
│ ▸ All Groups 42 │                                       │                    │
│ ▸ Bursts     18 │                                       │ 🦅 American Kestrel │
│ ▸ Focus (4)   4 │         120Hz Metal Viewport          │ Falco sparverius   │
│ ▸ Panoramas   3 │      (Display P3 Color Managed)       │ 94% Offline (ANE)  │
│ ▸ Singles    17 │                                       │ [Verify Online]    │
│                 │       [Focus Peaking] [100%]          │                    │
│ WILDLIFE        │                                       │ GROUP ACTION       │
│ ▸ Birds      14 │                                       │ Burst · 9 frames   │
│ ▸ Mammals     5 │                                       │ Best: Frame #4 ★   │
│ ▸ Insects     3 │                                       │ Sharpness: 92/100  │
│                 ├───────────────────────────────────────┤                    │
│ APPLE PHOTOS    │ [1] [2] [3] [★4] [5] [6] [7] [8] [9] │ EXIF               │
│ ▸ Recent Import │  ──  ──  ──  ═══  ──  ──  ──  ──  ──  │ 400mm · f/5.6      │
│ ▸ Wildlife Alb. │  ← Burst Filmstrip + Sharpness Bars   │ 1/2000s · ISO 800  │
└─────────────────┴───────────────────────────────────────┴────────────────────┘
```

### Column 1 — Source & Smart Groups Sidebar
- **Source Switcher** in toolbar: Switch between open **Folders / Mounted SD Cards** and **Apple Photos Albums**.
- **Smart Piles:** Auto-populated counts for *Bursts to Cull*, *Focus Stack Candidates*, *Panorama Candidates*, *Singles*, and *Picked / Ready to Send*.
- **Wildlife Taxa:** Auto-grouped species tree (*American Kestrel (12)*, *Mule Deer (5)*, *Unidentified (2)*) using SF Symbols + clean badges.

### Column 2 — Metal-Backed Stage + Group Filmstrip
Adapts cleanly to the active group type:
- **Burst Triage Mode:**
  - Large GPU-accelerated viewport with instant switching between frames in the burst.
  - **Bottom Filmstrip:** Shows every frame in the burst with a mini subject-sharpness bar and a gold star on Kestrel's auto-recommended keeper.
  - **Synced 100% Compare (`C`):** Splits the canvas into 2-up (or 4-up) locked-pan/locked-zoom loupes automatically centered on the **detected animal/eye bounding box**—so comparing eye sharpness across 3 near-identical frames takes one keypress.
- **Focus Stack Mode:**
  - Live slice scrubber + optional **Focus-Peaking Heatmap** (`F`) showing which areas of each slice are tack-sharp.
  - Checkboxes on filmstrip slices to exclude wind-blurred frames.
  - One-click **Merge Focus Stack** → displays interactive **Before / After Split Divider** and optional **Depth/Source Map** view.
- **Panorama Mode:**
  - Auto-ordered strip preview with overlap indicators.
  - One-click **Stitch Panorama** → interactive **Horizon Level** slider, **Projection Picker** (*Auto / Planar / Cylindrical / Spherical*), and **Auto-Crop** toggle.

### Column 3 — Collapsible Context Inspector (`⌘⌥I`)
- **Wildlife Species Card:** Top-3 offline ANE predictions, confidence meter, taxonomic badge, one-click **"Accept ID"** (optionally apply to whole burst), manual search override, and explicit **"Verify Online"** button (when enabled).
- **Quality & Focus Card:** Subject sharpness score, exposure histogram (RGB luminance rendered on Metal/SwiftUI Canvas), highlight/shadow clipping indicators.
- **EXIF & Optics Card:** Camera, lens, focal length, shutter, aperture, ISO, capture timestamp, and GPS mini-map.

---

## 3. Keyboard-First Culling Workflow

Every common action is bound to standard macOS / photography muscle memory and mirrored in the Menu Bar so shortcuts are always discoverable:

| Shortcut | Action |
| --- | --- |
| `←` / `→` | Previous / next frame inside current group |
| `↑` / `↓` or `Tab` / `⇧Tab` | Previous / next group |
| `P` or `Space` | Toggle **Pick** (keeper) on current frame |
| `X` | Toggle **Reject** on current frame |
| `Return` | **Commit Group** (accept pick & advance immediately to next unreviewed group) |
| `C` | Toggle **2-Up Synced 100% Compare** (auto-centered on detected subject) |
| `Z` | Toggle **Fit ↔ 100% Loupe** (centers on subject/eye if detected) |
| `F` | Toggle **Focus-Peaking / Sharpness Heatmap** overlay |
| `B` | Jump directly to **Best Auto-Ranked Frame** in current burst |
| `⌘M` | Run primary group merge (**Merge Focus Stack** or **Stitch Panorama**) |
| `⌘I` | Trigger **Wildlife Species ID** / focus species confirmation |
| `⌘⇧E` | **Send Picks & Masters to Apple Photos** (or Export to Disk) |
| `⌘Z` / `⌘⇧Z` | Full Undo / Redo across picks, rejects, group splits/merges, and species tags |

---

## 4. macOS Menu Bar, Toolbars & Settings

- **Native Menu Bar:** `File` (Open Folder, Open SD Card, Connect Apple Photos, Import Picks to Photos, Export Masters), `Edit` (Undo/Redo, Pick/Reject, Group/Ungroup), `View` (Loupe, Compare, Focus Peaking, Clipping Warnings, Toggle Sidebar/Inspector), `Process` (Focus Stack, Stitch Panorama, Identify Wildlife, Verify Online), `Window`, `Help`.
- **Standard macOS `Settings` Window (`⌘,`):**
  1. **General:** Default source behavior, auto-advance on pick, confirmation rules.
  2. **RAW & Performance:** Preview vs. full RAW loupe preference, export format defaults (16-bit TIFF / 10-bit HEIF / JPEG), Metal cache size limit, background indexing thermal policy.
  3. **Apple Photos:** Default destination album naming, whether to import RAW + merged masters or masters only, tag/caption mapping, optional post-import source archive folder.
  4. **Wildlife ID & Privacy:** Manage downloaded offline Core ML species packs (with automatic E5 compiled-cache cleanup), enable/disable offline geo-prior, explicit opt-in toggle for online lookup, provider selection (candidate-grounded BYO Vision-LLM key in macOS Keychain / BYO Pl@ntNet API for flora; read-only iNaturalist `/v1/taxa` reference links), and coordinate fuzzing setting.

---

## 5. Accessibility & Polish

- **VoiceOver:** Every burst score, sharpness badge, focus-stack candidate, and species prediction exposes descriptive accessibility labels and values.
- **Dynamic Type & Reduced Motion:** Respects macOS font scaling in sidebar/inspector and disables zoom/crossfade animations when `accessibilityDisplayShouldReduceMotion` is enabled.
- **Drag & Drop:** Drag any folder, SD card volume, or selection of RAW files onto the Kestrel dock icon or window to begin instant triage; drag a keeper or merged panorama out of Kestrel straight into Finder, Mail, or another app.
- **Native Progress & Cancellation:** Long GPU operations (e.g., 25-frame 60 MP focus stack) surface a non-blocking toolbar progress popover with live stage labels (*Decoding RAWs → Aligning → Pyramid Fusion → Saving*) and clean cancellation.

---

## 6. Apple Photos & Pixelmator Pro Minimalist Design Contract

To keep Kestrel feeling like a lightweight, fast native macOS creative instrument rather than a cluttered multi-panel dashboard:

1. **Canvas-First Cold Launch:** Open directly to the Sidebar + Display P3 Metal Canvas (2-column) in `< 100 ms` with the Info Inspector collapsed by default (`I` or `⌥⌘I` opens it on demand) and zero splash/loading windows.
2. **One Home Per Control:** Group filtering lives once in the toolbar filter menu (with filled icon state when active); viewport zoom and peaking live on the toolbar/keyboard (`Space`/`Z`, `F`) paired with a whisper-quiet Pixelmator-style bottom-center floating HUD pill rather than duplicated form rows; the bottom filmstrip auto-collapses on 1-frame Singles to maximize vertical canvas space.
3. **Continuous One-Handed Culling Rhythm:** Window-level non-text key monitoring ensures `←`/`→`, `↑`/`↓`, `P`, `X`, `U`, `Space`, `Z`, `F`, and `I` work reliably even after clicking thumbnails or sidebar rows, and `←`/`→` steps seamlessly across group boundaries so you can cull an entire shoot continuously.
4. **Zero Telemetry Jargon:** Never flash bit-depth/pipeline badges (like `"16-bit GPU RAW"`) on photo navigation—show progress pills only for genuine iCloud network transfers.
5. **Contextual Phase 1–4 Workflows (No Mode Wizards):** Burst Compare (`C` 2-up locked-pan/zoom), Focus Stack (`[Merge Stack]`), Panorama (`[Stitch]`), and Species ID (quiet header in Info Inspector with 1-click popover for alternates & opt-in online verify) activate contextually on the selected group inside the same single canvas.
