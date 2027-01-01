<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/kestrel-icon-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/kestrel-icon.png">
    <img src="assets/kestrel-icon.png" alt="Kestrel app icon" width="144" height="144">
  </picture>
</p>

<h1 align="center">Kestrel</h1>

<p align="center">
  <strong>Meet Kestrel, the photos app built for outdoor photography.</strong><br>
  Turn thousands of bursts, focus stacks, and panoramas into keepers—right on top of your Apple Photos library, with instant arrow-key scrubbing and offline wildlife ID on Apple Silicon.
</p>

<p align="center">
  <a href="https://developer.apple.com/design/human-interface-guidelines">Apple HIG Native</a> · Metal Focus Stacking &amp; Panoramas · Biological Search (<code>⌘F</code>) · 100% Offline Neural Engine Wildlife ID
</p>

> **Status:** v0.2.0 Local Release (`dist/Kestrel.app` & `dist/Kestrel-Installer.pkg`) — Built, Decoupled & Verified via `KestrelVerify` on Apple M2 Metal GPU + 100% Neural Engine
> **Design & Code Standards:** UI follows [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines); `KestrelUI` is 100% decoupled from backend compute/ML/PhotoKit modules via `KestrelCore` contracts; Swift source code uses Google-style docstrings (`Args:`, `Returns:`, `Throws:`, `Note:`).

---

## Why Kestrel?

Traditional photo managers dump thousands of shots from a field shoot into a flat grid and force you to step through repetitive bursts, focus brackets, and panorama sweeps one frame at a time.

Kestrel flips the workflow to **group-first, hardware-accelerated triage**:

1. **Burst-by-Default Smart Grouping & Persistent Overrides:** Point Kestrel at your full **Apple Photos Library** (no artificial 1,000-photo cap), an album, an SD card, or a local shoot folder. Kestrel renders immediately via fast EXIF temporal grouping and progressively refines groups in background 48-photo chunks on the Neural Engine:
   - **Bursts (Default)** → default classification for all continuous sequences, 2-frame pairs, and telephoto wildlife panning bursts, auto-ranked by foreground-masked subject sharpness & Vision aesthetics so you spot the keeper in seconds—plus **1-click Burst Culling** (**`Keep Only This`** in the Loupe Burst HUD, **`Keep Only Winner`** in 2-Up Synced Compare, **`Keep Only Current Frame (⌥⌫)`** in the `⋯` menu, or `⌥⌫`) that keeps the chosen frame and reversibly stages or moves every other frame in the group to Apple Photos *Recently Deleted* or macOS *Trash*
   - **Focus Brackets (Strict Burst-First Gate)** → promoted only when `>= 3` locked frames (`< 1.5%` translation) show global sharpness stability and a true bidirectional spatial focus-plane sweep across depth zones → 1-click Metal GPU focus stack
   - **Panorama Sweeps (Strict Burst-First Gate)** → promoted only when `>= 3` frames at `<= 105 mm` focal length exhibit deliberate sweep cadence (`>= 0.38 s` step / `>= 0.48 s` median cadence, rejecting rapid telephoto panning bursts) and monotonic translational overlap with verified rigid scene agreement → 1-click Metal GPU panorama stitch
   - **In-App Misidentification Feedback & Persistent SQLite Overrides** → 1-click Loupe HUD **`Not a Pano`** / **`Not a Stack`** buttons, **`Convert All Panoramas in View to Bursts`**, Gallery right-click **`Flag Group Type`**, and Info Inspector **`Flag Misidentified`** / **`Correct Species Name…`** persist `groupKindOverride` locks and structured `classification_feedback` records in SQLite `SidecarCatalog` (so background refinement never reverts your correction), exportable anytime via **`Settings → Wildlife ID → Export Feedback JSON…`**
   - **Wildlife Sightings** → offline 4-part **BioCLIP 2.5 Huge (`ViT-H/14`, FP16)** Neural Engine identification across **36,059 wildlife species & families** with circular toolbar progress, rolling ETA, and optional opt-in online verification
2. **Photo Mechanic–Grade Scrubbing, Cursor-Anchored Zoom & Apple Photos Edit Fidelity:**
   - **3-Tier Unified-Memory Scrub Pipeline + Zero-Copy APFS `clonefile` RAW Loading:** Synchronous `@MainActor` `MTLTexture` cache hits (`< 2 ms`, zero blank flash, zero transition animations) → Tier 1.5 Unified-Memory `.bgra8Unorm` scrub textures (`< 8 ms` on a dedicated decode `MTLCommandQueue` with `PHCachingImageManager` sliding preheat + `±3` directional GPU prefetch) → `120 ms` settle-debounced Tier 2 16-bit Display P3 `CIRAWFilter` demosaic backed by **zero-copy APFS `clonefile` PhotoKit RAW staging** for fast, pixelation-free high-zoom upgrades.
   - **Cursor-Anchored Pinch, `⌥`/`⌘`-Scroll & Double-Click `1:1` Zoom:** Trackpad pinch magnification, `⌥`/`⌘` + scroll wheel, and double-click `1:1` zoom anchor smoothly onto the pointer location across both RAW and merged Focus Stack / Panorama canvases so inspecting a bird's eye or off-center subject never snaps back to center.
   - **Transfers Apple Photos Edits Automatically:** Browsing previews (`Gallery`, `Scrubbing`, `Loupe`) automatically render your non-destructive Apple Photos crops and color edits (`PHAssetResourceType.fullSizePhoto`) when present, while computational **Focus Stack** and **Panorama** merges automatically pull the unadjusted original camera RAWs.
3. **Biological, Vernacular & Scene Search (`⌘F`):**
   - Search natural kinds and field notes instantly—`"bird"`, `"plant"`, `"owl"`, `"raptor"`, `"flower"`, `"mountain"`, `"favorite bird 600mm"`, `"favorite"`, or `"Falco sparverius"`—combining a zero-allocation taxonomic/vernacular synonym index with background Apple Vision ANE `sceneTags` persisted in SQLite.
4. **Minimalist Apple Photos & Pixelmator Pro Ergonomics:**
   - **Decluttered Apple Photos–Style Top Bar & Sidebar:** Clean fixed sidebar (`Apple Photos`, `Media Groups` for `Favorites` and contextual `Staged Trash` when deletions are pending, plus a `Folders` section with a `+` button to open local RAW shoots), a truly centered **`Gallery` (`⌘1`) | `Loupe` (`⌘2`) | `Insights` (`⌘3`)** workspace switcher (with `Focus Peaking` and `1:1` zoom kept on the Loupe HUD/View menu/keyboard rather than crowding the left of the switcher, and a simplified `N Photos · M Groups` window subtitle), a **single unified toolbar Activity Ring** (quiet `sparkles` icon with `"Identify Wildlife"` accessibility label when idle; circular determinate progress ring + concise status & unified popover whenever Wildlife Identification or sequential Background Focus Stack / Panorama Merges are active), an unclipped concise **`Search…`** field, and auto-collapsing Info Inspector (`I`) when entering **Gallery**.
   - **Instant Staged Apple Photos Deletion & Seamless Multi-Select:** Deletions hide immediately with **zero macOS TCC popups while culling**, persist across album switches and restarts in SQLite, support full `⌘Z` / `⌃Z` Undo and `⇧⌘Z` / `⌃Y` Redo, surface cleanly under Sidebar **`Media Groups → Staged Trash`** (zero top-bar clutter), commit in **one single Apple Photos confirmation (`⇧⌘⌫`)**, and prompt cleanly on **`⌘Q`** quit. Native macOS multi-selection (`⌘-Click`, `⇧-Click` / `⇧-Arrow`, `⌘A`), live `F` / `.` (`♥`) Favoriting synced to Apple Photos, cursor-anchored zoom & two-finger trackpad pan, and click-to-highlight **Animal Bounding-Box & Species Name Callout** in Loupe complete the workflow.

---

## Application State Machine & Dataflow

The diagram below illustrates how Kestrel coordinates non-blocking library ingestion, progressive Neural Engine grouping, 3-tier arrow-key scrubbing, `⌘F` search filtering, keyboard focus safety, and GPU/ANE workflows without ever stalling the 120 Hz Metal UI thread:

```mermaid
flowchart TD
    Boot["Launch & Bootstrap\nOpen SQLite WAL SidecarCatalog\nPre-warm 4-Part BioCLIP 2.5 on ANE"] --> Source["Load Photo Source\nDefault: Apple Photos 'All Photos' (Full Library)\nor Selected Album / Local RAW Shoot Folder"]

    Source --> InstantIndex["Instant Header & Sidecar Hydration\nBuild O(1) Asset/Group Maps + Baseline Bursts\nMount Workspace Immediately (< 50 ms)"]

    InstantIndex --> Workspace{"Active Workspace Mode\n⌘1 Gallery | ⌘2 Loupe | ⌘3 Insights"}
    InstantIndex -. "Background 48-Photo Chunks (ANE)" .-> BgVision["Progressive Vision & Grouping Pass\nSubject Sharpness + Aesthetics + Coarse sceneTags\nPromote Locked >=3-Slice Sweeps to Focus Bracket / Pano"]
    BgVision -. "Persist to SQLite SidecarCatalog" .-> Workspace

    Workspace --> Search["⌘F Biological, Scene & EXIF Search\nZero-Allocation Taxonomic + Vernacular + sceneTags Filter\nUpdates Visible Groups Across Gallery, Loupe & Insights"]

    Search --> Nav["Arrow-Key Scrubbing (← / → / ↑ / ↓)\nKey Monitor Guarded Against Modal Sheets & Search Focus\nUpdates ±12 PhotoKit Preheat & ±3 GPU Prefetch"]

    Nav --> CacheHit{"Synchronous @MainActor\nTextureCache Hit?"}
    CacheHit -- "Hit (< 2 ms)" --> DisplaySwap["Zero-Flash MTLTexture Swap\nKeep Previous Frame Mounted Until Ready\nZero Transition Animation"]
    CacheHit -- "Miss (Loupe Mode)" --> Tier15["Tier 1.5 Fast Scrub Decode (< 8 ms)\nUnified-Memory .bgra8Unorm via decodeCommandQueue\nHonors Apple Photos Edits (.fullSizePhoto)"]
    Tier15 --> DisplaySwap

    DisplaySwap --> Settle{"Key Repeat Settled\nfor >= 120 ms in Loupe?"}
    Settle -- "Still Scrubbing or Gallery Mode" --> Nav
    Settle -- "Settled on RAW Without Edits" --> Tier2["Tier 2 Precision 16-Bit Decode\nDisplay P3 CIRAWFilter rgba16Float + 9 Mip Levels\nCancellable Max-2 Demosaic Gate"]
    Tier2 --> DisplaySwap

    Workspace --> Triage["Apple Photos Triage & Library Sync\nFavorite (F / . / ♥ -> PhotoKit) · Keep Only This (⌥⌫)\nStaged Trash (⌫ / ⌘⌫ -> ⇧⌘⌫ Batch Recently Deleted / Finder Trash)\nSynchronous O(k) UndoManager (⌘Z / ⌃Z · ⇧⌘Z / ⌃Y)"]

    Workspace --> WildlifeScan["Unified Toolbar Activity Ring: Identify Wildlife\nPipelined 3-Ahead ANE Scan + 1-Crop Non-Wildlife Fast Gate\nCompact Icon Idle · Circular Progress Ring + Rolling ETA Active\n4-Part BioCLIP 2.5 ANE + 36,059 Taxa Prior + Subject BBox"]
    WildlifeScan -. "Updates Species, Family, BBox & Search Index" .-> Workspace

    Workspace --> MergeOps["Contextual Multi-Frame GPU Merges (Sequential Background Queue)\nFocus Stack (Natural Depth Map vs Detailed Linear Pyramid · <1.2 GB 120-Slice)\nPanorama Stitch (16-Bit Linear SO(3) BA + Vignette + Graph-Cut + Boundary Warp + Alignment View)\nUnified Activity Ring + Gallery Tile Mini Ring + Completion 'View' Pill\nAlways Pulls Unadjusted Original RAWs"]
    MergeOps --> Export["⌘⇧E Export Masters & Favorites\n10-Bit HEIF / 16-Bit TIFF / JPEG + IPTC/XMP Tags\nImport Cleanly into Apple Photos or Disk"]
```

---

## Hardware Acceleration & Scale Architecture

| Subsystem | Apple Silicon Engine | Implementation Details |
| --- | --- | --- |
| **3-Tier Arrow-Key Scrubbing** | Unified Memory + Dual `MTLCommandQueue` | Synchronous `< 2 ms` `TextureCache` hit; `< 8 ms` `.bgra8Unorm` Unified-Memory upload on dedicated `decodeCommandQueue`; `120 ms` debounced 16-bit `CIRAWFilter`; `framebufferOnly = true` AGX compression |
| **Apple Photos Edit Transfer & RAW Staging** | `PhotoKit` (`PHCachingImageManager`) + APFS `clonefile` | `1600×1600` sliding preheat window; `O(1)` `[String: PHAsset]` cache; renders `.fullSizePhoto` user edits in Loupe while reserving unadjusted `.photo` RAWs via zero-copy APFS `clonefile` staging for fast pixelation-free high-zoom upgrades and Stack/Pano compute |
| **100,000+ Photo Library Scale** | `@MainActor` $O(1)$ Memoization + SQLite WAL | $O(1)$ index maps (`assetByID`, `assetIndexMap`, `groupIndexByID`), LIFO viewport thumbnail queue (max 6 concurrent), zero-allocation UTF-8 case-folded `PhotoSearchEngine` (`< 15 ms` at 100k photos) |
| **Wildlife Species & Family ID** | **100% Neural Engine (ANE)** | Bundled 4-part FP16 **BioCLIP 2.5 Huge** (`part0..3.mlmodelc`, ~68 ms/crop on M2 ANE) running a **pipelined 3-ahead ANE wildlife scan** (overlapping preview decode 3 groups ahead of ANE inference with a 1-crop non-wildlife fast gate) + **36,059-species** US/World taxonomy & frequency prior (`0.3 * ln(1 + obs)`) + 38 negative non-wildlife prompts + cached/on-demand foreground subject bounding boxes for Loupe species callouts |
| **Biological & Scene Search (`⌘F`)** | ANE (`VNClassifyImageRequest`) + CPU | Taxonomic hierarchy + English vernacular synonyms (`"bird"`, `"plant"`, `"raptor"`, `"owl"`) + persisted ANE `sceneTags` + optical/triage tokens (`"600mm"`, `"favorite"`) |
| **Auto-Grouping & Burst Ranking** | ANE + Accelerate (`vDSP`/`vImage`) | Burst-by-default temporal clustering + `VNGenerateImageFeaturePrintRequest` + `VNTranslationalImageRegistrationRequest` + strict `>= 2.4×` bidirectional $16\times 16$ Laplacian focus-sweep classifier |
| **Focus Stacking** | Metal Compute Shaders | Two native Metal modes — **`Natural`** (Guided-Filter Depth Map for zero-noise creamy bokeh) and **`Detailed`** (Edge-Aware Extended-Linear Pyramid with symmetric running-max softmax) — automatic MAD bokeh noise gate, `1280 px` 6-DOF alignment, `autoreleasepool`-bounded **`< 1.2 GB`** peak memory for 120-slice stacks (zero disk I/O), and interactive Split / Source Map inspection ([research & architecture](docs/COMPUTATIONAL_PHOTOGRAPHY_RESEARCH.md)) |
| **Panorama Stitching** | Metal Compute + Accelerate LAPACK | 16-bit extended-linear Display P3 pipeline, APS-C/MFT/portrait 35 mm–equivalent focal-length resolution, 3D $SO(3)$ rotation bundle adjustment & automatic horizon wave straightening, radial vignette compensation, multi-label Graph-Cut seam routing, tiled multi-band pyramid blending, **`Boundary Warp`** + Auto-Crop, and an interactive **`Result \| Alignment`** diagnostic seams & matched-features viewer ([research & architecture](docs/COMPUTATIONAL_PHOTOGRAPHY_RESEARCH.md)) |

---

## Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘1` / `⌘2` / `⌘3` | Switch between **Gallery** (auto-collapses Info Inspector `I` to maximize grid space), **Loupe**, and **Insights** (`G` toggles Gallery ↔ Loupe) |
| `⌘F` | Focus toolbar **Search** (`"bird"`, `"plant"`, `"owl"`, `"flower"`, `"mountain"`, `"600mm"`, `"favorite"`) |
| `←` / `→` | Step previous / next photo freely backward and forward across groups in Loupe (entering Loupe automatically releases `⌘F` search text focus for uninterrupted sub-8 ms 3-tier scrubbing) |
| `↑` / `↓` | Jump previous / next photo group |
| `F` or `.` | Toggle **Favorite** (`♥`, synced live to Apple Photos `PHAsset.isFavorite`) |
| `⌥⌘F` | Toggle **Focus Peaking** overlay (mip-aware Sobel edge peaking; screen-space pass on tiled panoramas) |
| `⌘+` / `⌘-` | **Zoom In / Out** in Loupe and tiled deep-zoom panoramas |
| `Space` or `Z` | Toggle **Fit ↔ 100% 1:1 Pixel Loupe** (pinch, `⌥`/`⌘`-scroll, and double-click `1:1` zoom anchor directly onto the mouse cursor; two-finger trackpad scroll pans smoothly while zoomed on both RAW and merged Focus Stack / Panorama canvases) |
| `C` | Toggle **2-Up Synced 100% Compare** (**`Keep Only Winner`** or `⌥⌫` keeps the winning frame and reversibly stages/moves all other burst frames to Recently Deleted / Trash; `F` / `.` toggles Favorite; includes `Swap` & `Pin Left`; switching groups automatically exits Compare and clears the pinned candidate) |
| `⌥⌫` (`Option+Delete`) | **Keep Only This / Keep Only Winner** — keeps the current frame (or Compare winner) and reversibly stages/moves all other frames in the active group to **Apple Photos Recently Deleted** or **macOS Finder Trash** |
| `I` or `⌥⌘I` | Toggle collapsible **Info Inspector** (click the identified **Wildlife Species** card in Loupe to toggle the zoom/pan-locked **Animal Bounding-Box & Species Name Callout** directly on the photo; `Esc` dismisses) |
| `⌘-Click` / `⇧-Click` / `⇧-Arrow` | Multi-select non-contiguous (`⌘-Click`) or contiguous range (`⇧-Click` / `⇧-Arrow`) photos in **Gallery** or **Loupe Filmstrip** (shows accent checkmarks, multi-select context menu, and a whisper-quiet floating batch **Delete** pill only when `> 1` items are selected) |
| `⌘A` | Select all visible groups in **Gallery** or all frames in the active **Loupe Filmstrip** (`Esc` or empty-canvas click clears multi-selection) |
| `⌫` (`Delete`) or `⌘⌫` | Stage selected Apple Photos photo(s)/group(s) into **Staged Trash** instantly with zero TCC popups (or move local files to **macOS Finder Trash**); safely guarded while `⌘F` search or modals hold focus |
| `⇧⌘⌫` | **Empty Staged Trash** — commits all staged Apple Photos deletions to *Recently Deleted* in one single macOS Photos confirmation prompt (also accessible via Sidebar **`Media Groups → Staged Trash`** or the **`⌘Q`** quit confirmation) |
| `⌘⇧E` | **Send Favorites & Merged Masters** to Apple Photos or Disk (`10-bit HEIF`, `16-bit TIFF`, `JPEG`) |
| `⌘Z` / `⌃Z` & `⇧⌘Z` / `⌃Y` | Full **Undo / Redo** across staged Apple Photos deletions, favorites, group edits, and species tags |

---

## Quick Start: Build, Verify & Package

Kestrel builds out of the box on Apple Silicon Macs (`arm64`, macOS 15+) using either Xcode or Apple Command Line Tools (`swift 6+`):

```bash
# 1. Run the canonical verification & hardware telemetry suite (pass --require-gpu / --require-ane to fail on skips or CPU fallback)
swift run --build-system native --disable-sandbox KestrelVerify

# 2. Bundle the optimized (-O) standalone macOS app (embeds the 36,059-species BioCLIP 2.5 ANE pack when dist/model-pack is present)
./scripts/bundle-app.sh release
open dist/Kestrel.app

# 3. Optional: Build the 2-component macOS .pkg installer (Kestrel.app + /Library/Application Support/Kestrel/Models/bioclip25-ane-v1)
./scripts/build-pkg-installer.sh
```

### Rebuilding the Offline BioCLIP 2.5 Neural Engine Pack From Source Weights

If you are building from a fresh clone without `dist/model-pack/`, you can assemble the 4-part Core ML ANE model pack and 36,059-taxon embedding bank from public BioCLIP 2.5 weights using:

```bash
python3 docs/research/species-id/code/build_kestrel_pack.py dist/model-pack
```

> Third-party model weight and dataset attributions for the pack are documented in [dist/model-pack/THIRD_PARTY_NOTICES.txt](dist/model-pack/THIRD_PARTY_NOTICES.txt).

At runtime, `SpeciesModelPackManager` automatically discovers the model pack with zero manual configuration from:
1. `Kestrel.app/Contents/Resources/ModelPack/` (embedded inside the app bundle)
2. `~/Library/Application Support/Kestrel/Models/` (per-user managed folder)
3. `/Library/Application Support/Kestrel/Models/` (system-wide `.pkg` installer path)
4. `KESTREL_MODEL_PACK_DIR` environment variable or `./dist/model-pack` during local development

---

## Documentation Map

- **[Engineering Log — Observations, Audits & Fixes](docs/ENGINEERING_LOG.md)** — Chronological repository log of every user-noticed behavior, forensic agent audit (including the 18.18 GB Unified Memory & freeze remediation), root-cause analysis, and verified architectural fix.
- **[Architecture & Technical Proposal](docs/ARCHITECTURE.md)** — End-to-end design covering the 3-tier RAW & Apple Photos edit pipeline, smart grouping heuristics, Metal focus stacking & panorama engines, 4-part BioCLIP 2.5 ANE wildlife ID, and 100k-photo Unified Memory management.
- **[Computational Photography Research & Engine Design](docs/COMPUTATIONAL_PHOTOGRAPHY_RESEARCH.md)** — Native Metal Focus Stacking (`Natural` Guided-Filter Depth Map vs `Detailed` Edge-Aware Linear Pyramid, auto bokeh noise gate, 1280 px 6-DOF alignment, `< 1.2 GB` 120-slice memory) and Panorama Stitching (16-bit linear pipeline, APS-C/portrait focal math, 3D $SO(3)$ bundle adjustment, radial vignette compensation, Graph-Cut seams, `Boundary Warp`, and `Result | Alignment` viewer) compared against industry tools.
- **[macOS HIG & UX Design](docs/UX_HIG_DESIGN.md)** — Minimalist [Apple Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines) contract, decluttered top bar & unified Activity Ring, Sidebar `Staged Trash` & `Folders`, keyboard-first culling ergonomics, Group-First Gallery, and Whole-Library Insights.
- **[Execution Roadmap](docs/ROADMAP.md)** — Decoupled `KestrelCore` contract boundary and parallel multi-agent architecture across `KestrelCore`, `KestrelCompute`, `KestrelML`, `KestrelPhotos`, `KestrelUI`, `KestrelApp`, and `KestrelVerify`.
- **[Architectural Decision Records](docs/DECISIONS.md)** — Key engineering trade-offs (Apple Photos workflow, RAW decoding, Core ML ANE model distribution, SQLite WAL sidecar persistence, opt-in online lookup privacy).
- **[Species ID & Apple Silicon Core ML Research](docs/SPECIES_ID_RESEARCH.md)** — Comparative evaluation of BioCLIP 2.5 Huge, MegaDetector, SpeciesNet, iNat21, spatiotemporal geo-priors, and candidate-grounded online verification.
- **[Empirical BioCLIP 2.5 ANE Benchmarks](docs/research/species-id/README.md)** — Measured M2 Neural Engine throughput (`14.8 crops/s`, `100% ANE` placement), calibration (`softmax(50 * cos + 0.3 * ln(1 + obs))`), and 4-part split conversion pipeline.

---

## License

Copyright (c) 2026 Nikolai Nekrutenko. Released under the **[Kestrel Non-Commercial License 1.0](LICENSE)** — free for personal, educational, academic research, and non-profit use. Commercial use requires prior written permission from the copyright holder. Photographs and merged masters created with Kestrel remain solely your property.
