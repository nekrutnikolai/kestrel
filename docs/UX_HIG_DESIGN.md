# Kestrel — macOS HIG & UX Design

Kestrel is designed to feel like a first-party Apple pro utility—calm, dark-neutral around photography, keyboard-driven, and strictly aligned with [Apple's Human Interface Guidelines for macOS](https://developer.apple.com/design/human-interface-guidelines).

---

## 1. Core Design Principles

1. **Group-First, Not Grid-First:** Open a 600-photo shoot and see ~45 digestible *groups* instead of 600 repetitive thumbnails.
2. **Zero-Friction Triage:** You should be able to cull an entire wildlife shoot with one hand on the keyboard and zero modal interruptions.
3. **Color-Neutral Canvas:** Use macOS system materials (vibrant translucent sidebar/toolbar) paired with a neutral-gray, Display P3 color-managed Metal viewport so UI chrome never biases exposure or white-balance judgment.
4. **Non-Destructive Confidence:** Rejects are flagged (dimmed/hidden), never silently deleted; focus stacks and panoramas always preserve their source brackets.

---

## 2. Main Window Layout (`NavigationSplitView` + 3-View Workspace Switcher)

A centered Apple Photos–style segmented control in the unified toolbar switches the main detail area seamlessly between three views (`⌘1` **Gallery**, `⌘2` **Loupe**, `⌘3` **Insights**; `G` toggles Gallery ↔ Loupe at any time):

```text
┌────────────────────────────────────────────────────────────────────────────────────────┐
│ ● ● ●  All Photos             [ Gallery | Loupe | Insights ]    [✨] [⌘F Search…] [⬆][I]│
│        248 Photos · 42 Groups                                                          │
├──────────────────┬────────────────────────────────────────────────┬────────────────────┤
│ APPLE PHOTOS     │                                                │ INFO INSPECTOR (I) │
│ ▸ All Photos     │                                                │ (Collapsed default)│
│ ▸ Favorites      │            120Hz Metal Viewport                │                    │
│ ▸ RAW            │         or Group-First Gallery Grid            │ 🦅 American Kestrel │
│                  │         or Sightings Map & Insights            │ Falco sparverius   │
│ MEDIA GROUPS     │                                                │                    │
│ ▸ Favorites   ♥  │            [ 100% · Fit · Peaking ]            │ SONY A1 · 200-600G │
│ ▸ Rejected    ✕  │────────────────────────────────────────────────│ 600mm f/5.6 1/2000 │
│ ▸ Staged Trash 2 │  [★1] [ 2 ] [ 3 ] [ 4 ]  ← Burst Filmstrip     │ [♥] [Pick|Reject]  │
│                  │   ═══  ───   ───   ───     + Sharpness Bars    │ [Move to Trash]    │
│ FOLDERS      [+] │                                                │                    │
│ ▸ Bosque Shoot   │                                                │                    │
└──────────────────┴────────────────────────────────────────────────┴────────────────────┘
```

### Column 1 — Clean, Fixed-Size Library Sidebar (Zero Per-Photo or Taxonomic Wall Clutter)
- **Apple Photos Albums:** Defaults to **`All Photos`** (full library, newest-first progressive background scoring) alongside user albums and smart collections. Clicking the active album or **`All Photos`** in `Insights` (`⌘3`) resets any active drill-down filter to show whole-library analytics.
- **Media Groups:** Quick triage filters for **`Favorites`** (`♥`), **`Rejected`** (`✕`), and contextual **`Staged Trash`** (appears automatically when `>= 1` Apple Photos deletion is staged—keeping the top window toolbar completely clutter-free—with a review popover offering per-item **`Restore`**, **`Restore All`**, and single-batch **`Empty…`** / `⇧⌘⌫`).
- **Folders (`+`):** Header **`+`** button opens a local RAW shoot folder or SD card (`⌘O`), followed by recent local directories.
- **Intentionally Excluded from Sidebar:** Individual photo/group rows and raw Latin taxonomic family walls (`-idae` / `-aceae`) are excluded from the sidebar so it stays compact and predictable at 100,000+ photo scale. Taxonomic exploration lives in **`⌘F` Toolbar Search** (`"bird"`, `"plant"`, `"owl"`, `"Falconidae"`) and **`Insights` (`⌘3`)** (`Species | Families` toggle).

### Decluttered Apple Photos–Style Top Window Toolbar
- **Truly Centered Workspace Switcher & Simplified Subtitle:** Removing `Open Folder` (moved to Sidebar `Folders +`), `Staged Trash` (moved to Sidebar `Media Groups`), and `Focus Peaking` / `1:1 Zoom` (available on the Loupe floating HUD and `F` / `Space` / `Z` shortcuts) lets **`Gallery` (`⌘1`) | `Loupe` (`⌘2`) | `Insights` (`⌘3`)** sit cleanly centered, paired with a calm two-part window subtitle (`"248 Photos · 42 Groups"`).
- **Single Unified Activity Ring (`UnifiedActivityToolbarView`):** Consolidates Wildlife Identification and Sequential Background Focus Stack / Panorama Merges into one compact toolbar control with zero idle text bloat:
  - **Idle:** A single crisp `sparkles` icon button (accessibility label **`"Identify Wildlife"`**) that launches an offline BioCLIP 2.5 Neural Engine scan across unscanned sightings on click.
  - **Active (Wildlife Scan and/or Background Merges):** Morphs smoothly in place into a `16×16` determinate circular progress ring with short live status/ETA (`~35s left`, `Stacking 14 · 62%`). Clicking opens one unified activity popover showing the active Wildlife Scan progress bar, item count, and **Stop** button alongside the sequential Focus Stack / Panorama merge queue (thumbnail, stage label, **`View`**, **`Cancel`**, queued items, and recently completed **`View Result`** entries). When a background merge finishes while you are viewing another photo or tab, a brief `.ultraThinMaterial` floating completion capsule with a one-click **`View`** button appears cleanly at the bottom of `Gallery`, `Loupe`, or `Insights`.
- **Unclipped Concise Search (`⌘F`):** Native toolbar search field with concise **`"Search…"`** placeholder so text never clips on 13–14″ displays, supporting natural biological kinds (`"bird"`, `"plant"`, `"animal"`, `"insect"`), vernacular wildlife groups (`"owl"`, `"raptor"`, `"duck"`, `"cactus"`), coarse Apple Vision scene tags (`"flower"`, `"mountain"`, `"sunset"`), EXIF optics (`"600mm"`, `"Sony"`), and triage state (`"favorite"`, `"picked"`), complete with live quick-filter suggestion chips.
- **Instant Staged Apple Photos Deletion (Sidebar `Media Groups → Staged Trash`):** Because macOS PhotoKit displays a system TCC confirmation dialog on every `PHAssetChangeRequest.deleteAssets` call, Kestrel stages Apple Photos deletions instantaneously by default (configurable in **`Settings (⌘,) → Deletion & Trash`**) so you can cull hundreds of frames with zero modal popups. Deleted photos hide immediately across **Gallery**, **Loupe**, and **Insights**, persist safely in SQLite `SidecarCatalog` across album switches and restarts, and support full **`⌘Z` / `⌃Z` Undo** and **`⇧⌘Z` / `⌃Y` Redo**. Committing via Sidebar **`Staged Trash → Empty…`** or **`⇧⌘⌫`** sends all staged deletions to Apple Photos *Recently Deleted* in **one single macOS confirmation**; quitting (**`⌘Q`**) while deletions remain staged presents a clean three-option macOS confirmation (**`Delete from Photos & Quit`**, **`Keep Staged & Quit`**, or **`Cancel`**).

### Column 2 — Metal-Backed Stage + Group Filmstrip
Adapts cleanly to the active group type and supports **cursor-anchored zoom & zero-copy APFS `clonefile` PhotoKit RAW loading**: trackpad pinch magnification, `⌥`/`⌘`-scroll wheel zoom, and double-click `1:1` inspection all anchor smoothly onto the pointer location on both RAW and merged Focus Stack / Panorama canvases, while high-zoom RAW upgrades stage full-resolution PhotoKit originals via zero-copy APFS `clonefile` for fast, pixelation-free eye inspection.
- **Burst Triage Mode:**
  - Large GPU-accelerated viewport with instant switching between frames in the burst.
  - **1-Click Burst Culling (`Keep Only This` / `Keep Only Winner` / `⌥⌫`):** Once you spot the keeper in the Loupe Burst HUD (or via **`Keep Only Winner`** in the 2-Up Synced Compare bar, **`Keep Only Current Frame (⌥⌫)`** in any multi-frame group's `⋯` menu, or `⌥⌫`), one click marks that frame **Picked**, collapses the burst cleanly, exits Compare Mode if active, and reversibly moves all remaining frames in the group to **Apple Photos *Recently Deleted*** or **macOS *Trash***.
  - **Bottom Filmstrip:** Shows every frame in the burst with a mini subject-sharpness bar, a gold star on Kestrel's auto-recommended keeper, and native macOS multi-selection (`⌘-Click` non-contiguous toggle, `⇧-Click` / `⇧-Arrow` contiguous range, `⌘A` select all frames in group). Selecting `> 1` frames reveals top-leading accent checkmarks, a multi-select context menu (**`Delete N Selected Photos…`** / **`Deselect Others`**), and a compact leading `.ultraThinMaterial` batch-selection pill (**`N Selected · Delete · ×`**) that never obscures thumbnails.
  - **Synced 100% Compare (`C`):** Splits the canvas into 2-up locked-pan/locked-zoom loupes automatically centered on the **detected animal/eye bounding box**—so comparing eye sharpness across near-identical frames takes one keypress, with a **`Keep Only Winner`** action right in the Compare bar. Switching to another group automatically exits Compare Mode and clears the pinned candidate so Group A's candidate never leaks into Group B.
- **Focus Stack Mode (Burst-First Policy, Zero Slider Bloat):**
  - Promoted only when `>= 3` locked frames (`< 1.5%` translation) demonstrate global sharpness stability and a true bidirectional spatial focus-plane sweep across depth zones; all other sequences remain `.burst` by default.
  - Live slice scrubber + optional **Focus-Peaking Heatmap** (`F`) showing which areas of each slice are tack-sharp, plus a 1-click **`Not a Stack`** Loupe HUD override that reverts the group to `.burst`, locks `groupKindOverride` in SQLite, and logs structured feedback (and **`Keep Only Current Frame (⌥⌫)`** in the `⋯` menu if you decide to keep a single frame instead of merging).
  - Checkboxes on filmstrip slices to exclude wind-blurred frames, plus a clean 2-option **`Natural` | `Detailed`** fusion toggle (no technical tuning sliders):
    - **`Natural`** *(Guided-Filter Depth Map)*: Smooth continuous depth surface preserving exact single-slice color and noise-free creamy bokeh.
    - **`Detailed`** *(Edge-Aware Extended-Linear Pyramid)*: Symmetric running-max softmax with automatic MAD bokeh noise gating for tack-sharp intersecting bristles, feathers, and complex 3D macro.
  - One-click **Merge Focus Stack** → runs non-blocking in the sequential background queue (surfaced via the unified toolbar Activity Ring, Gallery tile mini progress ring, and floating **`View`** completion pill), using `1280 px` 6-DOF alignment and `autoreleasepool`-bounded streaming **`< 1.2 GB`** peak memory even across 120-slice RAW stacks (see [COMPUTATIONAL_PHOTOGRAPHY_RESEARCH.md](COMPUTATIONAL_PHOTOGRAPHY_RESEARCH.md)), and displays an interactive **Before / After Split Divider**, optional **Source Map** view, cursor-anchored zoom, and **two-finger trackpad pan** while zoomed.
- **Panorama Mode (Burst-First Policy):**
  - Promoted only when `>= 3` frames at `<= 105 mm` focal length exhibit deliberate sweep cadence (`>= 0.38 s` step / `>= 0.48 s` median cadence, preventing `400 mm`–`600 mm` telephoto wildlife panning bursts or 2-frame pairs from misclassifying) and monotonic translational overlap with verified rigid scene agreement.
  - Auto-ordered strip preview with overlap indicators, plus a 1-click **`Not a Pano`** Loupe HUD button and **`Convert All Panoramas in View to Bursts`** bulk action that lock persistent SQLite `groupKindOverride = .burst` overrides and record structured `.groupKind` feedback.
  - One-click **Stitch Panorama** → queues cleanly behind any active background merge in a **16-bit extended-linear Display P3** Metal pipeline featuring APS-C/MFT/portrait 35 mm–equivalent focal math, **3D $SO(3)$ rotation bundle adjustment & automatic horizon wave straightening**, radial vignette compensation, and multi-label **Graph-Cut** seam routing (see [COMPUTATIONAL_PHOTOGRAPHY_RESEARCH.md](COMPUTATIONAL_PHOTOGRAPHY_RESEARCH.md)). Presents interactive **Horizon Level** slider, **Projection Picker** (*Auto / Planar / Cylindrical / Spherical*), **Auto-Crop** toggle, **`Boundary Warp`** slider (`0–100%`), an interactive **`Result` | `Alignment`** toggle visualizing warped frame footprints, Graph-Cut seams, and matched RANSAC inlier features directly on the canvas, cursor-anchored zoom, and **two-finger trackpad pan** while zoomed.

### Column 3 — Collapsible Context Inspector (`I` / `⌥⌘I`)
Starts collapsed by default and **automatically collapses whenever entering Gallery (`⌘1` / `G`)** so the photo grid always claims maximum canvas space.
- **Wildlife Species Card & Misidentification Feedback:** Clicking an identified **Wildlife Species** card inside the Info Inspector in **Loupe** toggles a zoom/pan-locked **Animal Bounding-Box & Species Name Callout** directly on the photo (with on-demand subject detection for older catalog records and clean `Escape` dismissal). A trailing options button opens the popover for top-3 offline ANE predictions, confidence meter, taxonomic badge, one-click **"Apply to Burst"**, **`Flag Misidentified`** / **`Correct Species Name…`** (persisting `.wildlifeSpecies` feedback into `SidecarCatalog`), and explicit **"Verify Online"** (when enabled).
- **Quality & Focus Card:** Subject sharpness score, exposure histogram (RGB luminance rendered on Metal/SwiftUI Canvas), highlight/shadow clipping indicators.
- **EXIF & Optics Card:** Camera, lens, focal length, shutter, aperture, ISO, capture timestamp, and GPS mini-map.

---

## 3. Keyboard-First Culling Workflow

Every common action is bound to standard macOS / photography muscle memory and mirrored in the Menu Bar so shortcuts are always discoverable:

| Shortcut | Action |
| --- | --- |
| `⌘1` / `⌘2` / `⌘3` | Switch between **Gallery** (auto-collapses Info Inspector `I` to maximize grid space), **Loupe**, and **Insights** (`G` toggles Gallery ↔ Loupe) |
| `⌘F` | Focus toolbar **Search** (all single-key triage and bare `⌫` shortcuts are suppressed while search holds focus) |
| `←` / `→` | Step previous / next photo freely backward and forward across group boundaries in Loupe (entering Loupe automatically releases `⌘F` search text focus so arrow keys never stall on the toolbar search field) |
| `↑` / `↓` or `Tab` / `⇧Tab` | Previous / next group |
| `P` / `X` / `U` | Toggle **Pick** (keeper), **Reject**, or **Unflag** on current frame |
| `.` | Toggle **Favorite** (`♥`, synced live to Apple Photos `PHAsset.isFavorite`) |
| `Return` | Open selected group in **Loupe** (Gallery) or **Commit Group** (Compare) |
| `C` | Toggle **2-Up Synced 100% Compare** (auto-centered on detected subject; includes **`Keep Only Winner`**; switching groups automatically exits Compare and clears the pinned candidate) |
| `⌥⌫` / `⌥⌦` | **Keep Only This / Keep Only Winner** — marks the active frame (or Compare winner) **Picked** and reversibly moves every other frame in the group to **Apple Photos *Recently Deleted*** or **macOS *Trash*** (also in the Loupe Burst HUD and multi-frame `⋯` group actions menu) |
| `Space` or `Z` | Toggle **Fit ↔ 100% Loupe** (pinch, `⌥`/`⌘`-scroll, and double-click `1:1` zoom anchor directly onto the mouse cursor; supports two-finger trackpad scroll panning and click-drag panning while zoomed on both RAW and merged master canvases) |
| `F` | Toggle **Focus-Peaking / Sharpness Heatmap** overlay |
| `I` or `⌥⌘I` | Toggle collapsible **Info Inspector** (click identified **Wildlife Species** card in Loupe to toggle the zoom/pan-locked **Animal Bounding-Box & Species Name Callout** on the photo; `Esc` dismisses) |
| `⌘-Click` / `⇧-Click` / `⇧-Arrow` | Multi-select non-contiguous (`⌘-Click`) or contiguous range (`⇧-Click` / `⇧-Arrow`) groups in **Gallery** or frames in the **Loupe Filmstrip** (reveals accent checkmarks, batch context menu, and floating batch **Delete** pill only while `> 1` items are selected) |
| `⌘A` | Select all visible groups in **Gallery** or all frames in the active **Loupe Filmstrip** (`Esc` or clicking empty canvas clears multi-selection) |
| `⌫` (`Delete`) or `⌘⌫` | Stage selected Apple Photos photo(s) (Loupe / Filmstrip multi-selection) or group(s) (Gallery multi-selection) into **Staged Trash** instantly with zero TCC popups (or move local files to **macOS Finder Trash**); `⇧⌫` deletes all Rejected; safely guarded while `⌘F` search or modals hold focus |
| `⇧⌘⌫` | **Empty Staged Trash** — commit all staged Apple Photos deletions to Apple Photos *Recently Deleted* in one single macOS confirmation prompt (also via Sidebar **`Media Groups → Staged Trash`** or the **`⌘Q`** quit guard) |
| `B` | Jump directly to **Best Auto-Ranked Frame** in current burst |
| `⌘M` | Run primary group merge (**Merge Focus Stack** or **Stitch Panorama**) |
| `⌘I` | Trigger **Wildlife Species ID** / focus species confirmation |
| `⌘⇧E` | **Send Picks & Masters to Apple Photos** (or Export to Disk) |
| `⌘Z` / `⌃Z` & `⇧⌘Z` / `⌃Y` | Full Undo / Redo across staged Apple Photos deletions, picks, rejects, favorites, group splits/merges, and species tags |

---

## 4. macOS Menu Bar, Toolbars & Settings

- **Native Menu Bar:** `File` (Open Folder, Open SD Card, Connect Apple Photos, Import Picks to Photos, Export Masters), `Edit` (Undo/Redo, Pick/Reject, Group/Ungroup), `View` (Loupe, Compare, Focus Peaking, Clipping Warnings, Toggle Sidebar/Inspector), `Process` (Focus Stack, Stitch Panorama, Identify Wildlife, Verify Online), `Window`, `Help`.
- **Standard macOS `Settings` Window (`⌘,`):**
  1. **General:** Default source behavior, auto-advance on pick, confirmation rules.
  2. **RAW & Performance:** Preview vs. full RAW loupe preference, export format defaults (16-bit TIFF / 10-bit HEIF / JPEG), Metal cache size limit, background indexing thermal policy.
  3. **Apple Photos & Deletion:** Default destination album naming, whether to import RAW + merged masters or masters only, tag/caption mapping, optional post-import source archive folder, **`Stage Apple Photos deletions into a single batch prompt`** (enabled by default for zero-interruption culling with `⌘Z` / `⌃Z` Undo and `⇧⌘⌫` / `⌘Q` batch commit), and local Finder Trash confirmation toggle.
  4. **Wildlife ID & Privacy:** Manage downloaded offline Core ML species packs (with automatic E5 compiled-cache cleanup), enable/disable offline geo-prior, explicit opt-in toggle for online lookup, provider selection (candidate-grounded BYO Vision-LLM key in macOS Keychain / BYO Pl@ntNet API for flora; read-only iNaturalist `/v1/taxa` reference links), coordinate fuzzing setting, and **`Export Feedback JSON…`** to export local `SidecarCatalog` misclassified group & wildlife species feedback records.

---

## 5. Accessibility & Polish

- **VoiceOver:** Every burst score, sharpness badge, focus-stack candidate, and species prediction exposes descriptive accessibility labels and values.
- **Dynamic Type & Reduced Motion:** Respects macOS font scaling in sidebar/inspector and disables zoom/crossfade animations when `accessibilityDisplayShouldReduceMotion` is enabled.
- **Drag & Drop:** Drag any folder, SD card volume, or selection of RAW files onto the Kestrel dock icon or window to begin instant triage; drag a keeper or merged panorama out of Kestrel straight into Finder, Mail, or another app.
- **Native Progress, Queueing & Cancellation:** Long GPU operations (e.g., 120-slice 60 MP focus stack or wide panorama stitch) run sequentially in a non-blocking background queue, surfacing a zero-idle-clutter toolbar activity ring + popover with live stage labels (*Decoding RAWs → Aligning → Pyramid Fusion → Saving*), rolling ETA, per-job **`View`** / **`Cancel`**, a mini `10×10 pt` progress ring on the tile in Gallery, and a brief floating **`View`** completion pill across all workspace modes.

---

## 6. Apple Photos & Pixelmator Pro Minimalist Design Contract

To keep Kestrel feeling like a lightweight, fast native macOS creative instrument rather than a cluttered multi-panel dashboard:

1. **Canvas-First Cold Launch:** Open directly to the Sidebar + Display P3 Metal Canvas (2-column) in `< 100 ms` with the Info Inspector collapsed by default (`I` or `⌥⌘I` opens it on demand) and zero splash/loading windows.
2. **One Home Per Control:** Group filtering lives once in the toolbar/sidebar filter menu; viewport zoom (`Space`/`Z`) and focus peaking (`F`) live on the keyboard and whisper-quiet Pixelmator-style bottom-center Loupe HUD rather than crowding the left of the centered `Gallery | Loupe | Insights` switcher; Wildlife Identification and Background Merges share one unified toolbar Activity Ring; `Staged Trash` and `Folders +` live cleanly in the sidebar; and the bottom filmstrip auto-collapses on 1-frame Singles to maximize vertical canvas space.
3. **Continuous One-Handed Culling Rhythm:** Window-level non-text key monitoring ensures `←`/`→`, `↑`/`↓`, `P`, `X`, `U`, `Space`, `Z`, `F`, and `I` work reliably even after clicking thumbnails or sidebar rows, and `←`/`→` steps seamlessly across group boundaries so you can cull an entire shoot continuously.
4. **Zero Telemetry Jargon:** Never flash bit-depth/pipeline badges (like `"16-bit GPU RAW"`) on photo navigation—show progress pills only for genuine iCloud network transfers.
5. **Contextual Phase 1–4 Workflows (No Mode Wizards):** Burst Compare (`C` 2-up locked-pan/zoom), Focus Stack (`[Merge Stack]`), Panorama (`[Stitch]`), and Species ID (quiet header in Info Inspector with 1-click popover for alternates & opt-in online verify) activate contextually on the selected group inside the same single canvas.

---

## 7. Group-First Gallery Grid (`G` / `⌘1`) — Audited Minimalist Spec

Traditional photo grids dump 800 repetitive burst frames onto screen. Kestrel's **Gallery** shows **one tile per `PhotoGroup`**:

- **Visual Group Identifiers (High Signal, Zero Confetti):**
  - **Singles:** Clean borderless thumbnail tile with **zero** type badge (absence of a badge immediately distinguishes Singles).
  - **Bursts, Focus Stacks & Panoramas:** Subtle 2-layer stacked-card top edge behind the keyframe thumbnail + **one** compact translucent `.ultraThinMaterial` pill in the top-left corner:
    - **Burst:** `square.stack.3d.down.right` + count (e.g., `12`)
    - **Focus Stack:** `camera.metering.multispot` + slice count (e.g., `14`; upgrades in place to a `10×10 pt` circular progress ring `14 · 62%` while actively merging or `clock.fill` `14 · Queued` while waiting in the sequential queue; subtle accent tint once merged)
    - **Panorama:** `pano` + frame count (e.g., `5`; upgrades in place with the same mini progress ring or queued indicator during background stitching)
  - **Keeper Cue:** Quiet green checkmark dot in the bottom-right corner only when a group contains ≥1 Picked keeper; whole-group rejects dim to `35%` opacity.
- **Native Apple Photos Ergonomics:**
  - **Hover-Skimming:** Moving the pointer horizontally across a Burst or Focus Stack tile skims smoothly through its member frames in place without opening the group.
  - **Pinch / Slider Sizing & Aspect Toggle:** Trackpad pinch (or subtle toolbar size slider + Square/Aspect toggle) scales grid density smoothly from compact contact-sheet overview to large cards.
  - **Multi-Selection & Batch Deletion (Zero Idle Clutter):** Supports native macOS `⌘-Click` (non-contiguous toggle), `⇧-Click` / `⇧-Arrow` (contiguous range), and `⌘A` (select all visible groups). Only when `> 1` groups are selected do tiles display a crisp top-right accent checkmark badge alongside a whisper-quiet bottom-leading `.ultraThinMaterial` batch action pill (`N Selected · M Photos · Delete · ×`, opposite the bottom-trailing density HUD so they never collide) and a multi-select right-click menu (`Delete M Selected Photos (N Items)…` / `Deselect All`). Pressing `Delete` (`⌫`) or `⌘⌫` moves every photo across the selected groups reversibly to Trash / Recently Deleted; double-clicking with `⌘` or `⇧` held is guarded so rapid multi-selection never accidentally dives into Loupe.
  - **Instant Dive, Right-Click Overrides & Return:** Double-click, `Return`, or `G` dives straight into the 120 Hz Metal **Loupe** on that group (automatically releasing toolbar search text focus so `←`/`→` step freely across groups); right-click any group tile for **`Flag Group Type`** (e.g., convert a misclassified Panorama or Focus Stack to a Burst with a persistent SQLite `groupKindOverride` and structured feedback entry); pressing `G` or `Escape` returns to the exact scroll offset in the Gallery and automatically collapses the **Info Inspector (`I`)** to maximize grid space.
- **Explicitly Cut (Audit Exclusions):** No filenames, EXIF text lines, star bars, or multi-corner badge clutter printed beneath grid tiles (all detailed metadata lives on demand in the `I` Info Inspector).

---

## 8. Insights & Sightings Map (`⌘3`) — Audited Minimalist Spec

Accessible via **`Insights` (`⌘3`)** in the centered toolbar switcher and automatically scoped to the active shoot/album (and active toolbar filter, so toggling **`Picked`** instantly shows insights for your keepers only):

- **What Is Included (Actionable Visual Lenses, Not Dead Ink):**
  1. **Interactive Sightings Map (`MapKit`, Top ~55%):**
     - Clustered circular thumbnail pins (Apple Photos *Places* style), optionally color-accented by taxonomic group once Species ID runs.
     - Automatically excludes coordinates flagged with `hasLikelyStaleGPSFix` (>24h camera GPS drift) from plotting false pins, and **auto-collapses cleanly** into a 1-line note when a shoot contains zero geotagged photos (never rendering a blank `(0°, 0°)` ocean).
  2. **Wildlife & Species Distribution (`SwiftCharts` Card 1):**
     - Ranked horizontal bar list of identified species/taxa **counted by distinct Sightings (Groups), not raw burst frames**—so a 40-frame burst of one duck never outweighs 10 single raptor sightings.
  3. **Focal Length Distribution (`SwiftCharts` Card 2):**
     - Binned optical histogram (`<35`, `35–85`, `85–200`, `200–400`, `400–600`, `600+ mm`) revealing real field reach and teleconverter/lens usage.
  4. **Camera & Lens Breakdown (`SwiftCharts` Card 3):**
     - Proportional bar breakdown of bodies and lenses used across the shoot.
  5. **Every Bar & Pin Filters the Gallery:** Clicking any map cluster, species bar, focal-length bin, or lens row immediately opens the **Gallery Grid** filtered to those matching groups—making Insights an interactive visual search lens rather than passive telemetry.
- **Explicitly Cut (Audit Exclusions):**
  - Cut shutter-speed, aperture, and ISO charts (vanity telemetry that rarely informs decisions).
  - Cut raw frame-count species charts (skewed by high-FPS bursts), time-of-day heatmaps, file-size/storage donuts, and RGB histograms.

---

## 9. Help, Discoverability & System Diagnostics

Aligned with [Apple's Human Interface Guidelines — Offering Help](https://developer.apple.com/design/human-interface-guidelines/offering-help), Kestrel keeps the main canvas calm and clutter-free while layering progressive, searchable guidance across four surfaces:

1. **`Help → Kestrel Help` (`⌘?`) Reference Window:** A native macOS reference window organized into 8 searchable `KestrelHelpTopic` sections—**Quick Triage & Staged Trash**, **Loupe, 1:1 Zoom & Compare**, **Focus Stacking**, **Panorama Stitching**, **Wildlife & Plant ID**, **Apple Photos & Kestrel Masters**, **Keyboard Shortcuts**, and **System & Memory Diagnostics**—with instant keyword and content filtering (e.g., `"Boundary Warp"`, `"Natural bokeh"`, `"Falconidae"`).
2. **`?` / `⌘/` Mode-Aware Keyboard Shortcuts Cheat Sheet:** A lightweight on-demand overlay summarizing shortcuts relevant to the active workspace without crowding toolbar or HUD chrome. Opening the cheat sheet raises `isAnyModalPopoverOpen`, suppressing single-key culling and bare `⌫` deletion until dismissed.
3. **Three Zero-Clutter Contextual `?` Deep-Links:** Compact `?` buttons placed only where domain concepts deserve quick explanation—inside the **Panorama `Adjust` popover**, the **Focus Stack HUD**, and **Wildlife Model Settings**—jump directly to the matching `KestrelHelpTopic` section via `openHelp(topic:)`.
4. **Live Apple Silicon Diagnostics (`System & Memory Diagnostics`):** Read-only telemetry (`KestrelRenderDiagnostics`) surfacing GPU device name, Metal hardware acceleration status, live `TextureCache` usage vs. ceiling and entry count, Neural Engine model-pack readiness, and Unified Memory Watchdog state—paired with a 1-click **Reset Preview & GPU Caches** control (`resetPreviewAndGPUCaches()`).
