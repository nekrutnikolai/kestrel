# Kestrel — Technical Architecture & Proposal

This document details how Kestrel works end-to-end across **RAW imaging**, **Apple Photos integration**, **automatic group detection**, **Metal focus stacking & panorama stitching**, and **hybrid offline/online wildlife species identification**, with all UI and interaction contracts aligned to [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines).

---

## 1. System Architecture Overview

```mermaid
flowchart TD
    subgraph Sources["Photo Sources"]
        SD["SD Card / Local Folder (RAW + JPEG)"]
        AP["Apple Photos Library (PhotoKit)"]
    end

    subgraph Ingest["Tier 1: Fast Ingest & Indexing"]
        EXIF["EXIF / MakerNotes & Embedded Preview Extractor"]
        FP["ANE Perceptual Embeddings (Vision FeaturePrint)"]
        REG["Fast Pairwise Registration"]
    end

    subgraph Grouping["Auto-Group & Ranking Engine"]
        CLUST["Burst-by-Default Temporal + Visual + Geometry Clustering"]
        BURST["Burst Ranker (Animal/Subject Mask + Focus Score)"]
        BRACK["Focus Bracket Detector"]
        PANO["Panorama Sweep Detector"]
    end

    subgraph Compute["Tier 2: 16-Bit RAW & Apple Silicon Compute"]
        RAW["GPU 10-Bit P3 Decode (.bgr10a2Unorm / 16,384 px Clamp)"]
        STACK["Metal Focus Stacker (Natural Depth Map | Detailed Linear Pyramid)"]
        STITCH["Metal Panorama Stitcher (SO(3) BA + Vignette + Graph-Cut + 1,024 px Tile Pyramid)"]
        WILD["Wildlife ID (4-Part BioCLIP 2.5 ANE + Geo-Prior + Opt-in Online)"]
    end

    subgraph Persist["SQLite WAL Sidecar & Artifact Store"]
        DB["catalog.sqlite (asset_state · classification_feedback\nstaged_photo_deletions · merged_masters)"]
        ART["MergedArtifacts/ (1 GiB LRU Quota)\npreview.jpg · alignment.png · coverage.png · tiles/"]
    end

    subgraph Output["Triage, Export & Sync"]
        TRIAGE["Favorites (♥ / F / .) · Staged Trash (⌫ -> ⇧⌘⌫)\nKeep Only This (⌥⌫) · O(k) Delta Undo"]
        APOut["Send Favorites & Merged Masters to Apple Photos"]
        DiskOut["Export 10-bit HEIF / 16-bit LZW TIFF / JPEG + IPTC/XMP"]
    end

    SD --> EXIF
    AP --> EXIF
    EXIF --> FP --> CLUST
    EXIF --> REG --> CLUST
    CLUST --> BURST
    CLUST --> BRACK
    CLUST --> PANO

    BURST --> RAW
    BRACK --> RAW --> STACK
    PANO --> RAW --> STITCH
    BURST --> WILD

    RAW --> TRIAGE
    WILD --> DB
    TRIAGE --> DB
    STACK --> ART --> DB
    STITCH --> ART --> DB
    STACK --> APOut
    STITCH --> APOut
    STACK --> DiskOut
    STITCH --> DiskOut
    TRIAGE --> APOut
```

---

## 2. Three-Tier RAW & Apple Photos Edit Pipeline

Camera RAW files (`.CR3`, `.ARW`, `.NEF`, `.RAF`, `.ORF`, `.RW2`, `.DNG`) are 25–100 MB each. Decoding every frame in full 16-bit linear space during rapid arrow-key browsing destroys responsiveness. Kestrel splits RAW and PhotoKit rendering into three coordinated tiers across **two dedicated `MTLCommandQueue`s** (`commandQueue` for 120 Hz `MTKView` presentation and `decodeCommandQueue` for background GPU uploads/demosaics):

### Tier 1 — Synchronous Cache & Thumbnail Triage (`< 2 ms`)
- **Zero-Flash Synchronous Texture Swap:** On every `←` / `→` step, `KestrelAppState` queries `ImageRenderService.cachedFrame` synchronously on `@MainActor`. When the neighbor texture is already in `TextureCache` (via `±3` directional GPU prefetch), `activeFrame` swaps in the *same* runloop tick—never clearing to `nil` and never running transition animations.
- **Metadata & Sliding Preheat:** `CGImageSourceCopyPropertiesAtIndex` extracts EXIF/GPS/MakerNotes locally, while `PhotosLibraryService` drives `PHCachingImageManager` over a `±12`-asset sliding window (`1600 × 1600`, `.aspectFit`, exact option parity) backed by an `O(1)` `[String: PHAsset]` lookup cache.

### Tier 1.5 — Unified-Memory Fast Scrub Texture (`< 8 ms`)
- **Zero-Copy `.bgra8Unorm` GPU Upload:** On a cache miss during rapid Loupe scrubbing, Kestrel extracts the embedded camera preview (`CGImageSourceCreateThumbnailAtIndex` at `1600–2048 px`) or preheated PhotoKit image off the main actor, renders into page-aligned Unified Memory (`storageModeShared`), and hands an `MTLTexture` (`makeTexture(descriptor:offset:bytesPerRow:)`) straight to the viewport without waiting for a 45 MP Bayer demosaic or 9-level mipmap generation.
- **Apple Photos User Edit Transfer (`PHAssetResourceType.fullSizePhoto`):** When browsing an Apple Photos asset that the user cropped, straightened, or color-graded in Apple Photos (`preferRenderedEdits: true`), Kestrel automatically loads the rendered `.fullSizePhoto` resource (`PHImageRequestOptionsVersion.current`), preserving the user's edits 1:1 with zero `120 ms` revert-to-unadjusted-RAW pop and 4–6× faster decode.

### Tier 2 — Settle-Debounced Precision 16-Bit GPU Decode (`120 ms` Settle)
- **Key-Repeat Debounce & Cancellable Gate:** While holding `←` / `→` (`NSEvent.isARepeat`) or browsing in `.gallery` mode, Tier 2 demosaicing is completely suppressed. Once navigation settles on an unedited RAW in `Loupe` or `2-Up Compare` for `120 ms`, `AppleRAWDecoder` runs `CIRAWFilter` on `decodeCommandQueue` (guarded by a max-2 cancellable `DemosaicConcurrencyGate`) into a Display P3 `rgba16Float` `MTLTexture` with 9 GPU mipmap levels.
- **Unadjusted Linear RAWs for Computational Merges:** Focus Stacking and Panorama Stitching explicitly request `preferRenderedEdits: false` so multi-frame alignment, Laplacian pyramid fusion, and photometric gain equalization always operate on uncropped, unadjusted camera RAW sensor data.

---

## 3. Apple Photos Integration (Opinionated Recommendation)

### The Core Problem with "Apple Photos First" for RAW Shooters
If you dump an entire SD card of 1,200 RAW wildlife burst frames, 25 focus-bracket slices, and 12 panorama tiles straight into Apple Photos:
1. **iCloud Photos immediately begins uploading 40+ GB of rejects**, saturating bandwidth and storage quotas.
2. **Your Recents/Moments view turns into repetitive burst walls**, because Apple Photos only collapses bursts captured by iPhone (with `BurstUUID`), not mirrorless/DSLR RAW bursts.
3. **Metal compute becomes slow and brittle** when source RAWs are offloaded to iCloud ("Optimize Mac Storage") and must be re-downloaded asynchronously per frame.

### Recommended Solution: Hybrid **"Stage & Ingest"** + **"Library Sidekick"**

Kestrel supports **both** workflows while making the cleanest one the default:

#### Mode A — Stage & Ingest (Primary Workflow, Recommended)
1. Plug in an SD card or open a local shoot folder in Kestrel.
2. Kestrel indexes in place (non-destructive; no files copied yet) and auto-groups Bursts, Focus Stacks, and Panoramas.
3. You cull bursts to keepers, run 1-click Focus Stacks / Panorama Stitches, and review Wildlife Species IDs—all at local NVMe/SD + Metal speed.
4. Click **"Import Picks to Apple Photos"**:
   - Uses `PhotoKit` (`PHPhotoLibrary.shared().performChanges` + `PHAssetCreationRequest`) to import **only**:
     - Winning keeper RAWs (with optional companion JPEG if present)
     - Newly rendered Focus Stack & Panorama masters (as 10-bit HEIF or 16-bit TIFF/JPEG per user preference)
   - Automatically writes **species names & shoot tags** into IPTC/XMP keywords/caption/title before import so they are immediately searchable inside Apple Photos on Mac, iPhone, and iPad.
   - Optionally places imported assets into an Apple Photos album (e.g., `Kestrel / 2026-12-29` or species-named albums).
   - Optionally moves/archives unpicked source bracket RAWs to an external archive drive or leaves them untouched on disk.

#### Mode B — Apple Photos Library Sidekick (Secondary Workflow)
1. Grant PhotoKit access and browse any existing **Apple Photos album, smart collection, or date range** directly inside Kestrel.
2. Kestrel fetches previews via `PHImageManager` for fast grouping and requests full original RAW data on demand via `PHAssetResourceManager` (showing iCloud download progress when `isNetworkAccessAllowed = true`).
3. Actions write back cleanly via official `PhotoKit` APIs:
   - Mark keepers as Favorites (`PHAssetChangeRequest.isFavorite = true`), optionally add rejects to a `Kestrel — Review to Delete` album (safer than silent deletion; user confirms deletion in Photos or Kestrel's delete confirmation sheet).
   - Save merged Focus Stacks and Panoramas as **new assets** in the same album/moment with inherited timestamp & GPS.
   - Never touch Apple Photos' private SQLite database directly—100% sandbox-safe and resilient across macOS releases.

---

## 4. Automatic Group & Intent Detection

Kestrel replaces manual sorting with a deterministic + ML multi-stage grouping pipeline:

### Stage 1 — Fast Candidate Partitioning (Metadata)
- Sort frames by `DateTimeOriginal` + `SubSecTimeOriginal` (falling back to file creation time if absent), partitioned by camera body/serial + lens model.
- Split into coarse temporal episodes when inter-frame delta exceeds a configurable threshold (e.g., `> 8 s` for fast action, `> 20 s` for methodical focus/pano sequences).

### Stage 2 — Visual & Geometric Analysis (ANE + Vision)
Within each temporal episode, compute on Tier 1 previews:
1. **Perceptual Embedding:** `VNGenerateImageFeaturePrintRequest` (ANE) → pairwise feature distance $d_{i, i+1}$.
2. **Pairwise Registration:** `VNTranslationalImageRegistrationRequest` → displacement vector $(\Delta x, \Delta y)$ and normalized overlap ratio.
3. **Focus Map Delta:** Downsampled tile-grid Laplacian energy profile per frame (e.g., $16 \times 16$ grid via Accelerate `vImage`) to detect whether the *sharp spatial region* is systematically shifting across frames.

### Stage 3 — Group Classification Heuristics

| Group Type | Primary Signals | Resulting UI Action |
| --- | --- | --- |
| **Focus Bracket** | **Burst-by-default safeguard:** Requires `≥ 3` frames, locked tripod/macro framing (`< 1.5%` translation, `> 92%` overlap), identical focal length, **and** strict bidirectional sharpness inversion (`≥ 2.4×` tile Laplacian gain/loss across `≥ 16%` gaining & `≥ 16%` losing tiles on every consecutive pair, `≥ 26%` modulated tiles)—preventing sharp handheld wildlife bursts from ever false-triggering as focus stacks | 1-click **Merge Focus Stack** |
| **Panorama Sweep** | Consistent focal length & orientation, monotonic translation vector along an axis (or 2D grid), `20%–75%` overlap between consecutive frames | 1-click **Stitch Panorama** |
| **Burst / Sequence (Default)** | Default classification for multi-frame temporal sequences (`< 2.5 s` cadence or perceptual distance $d < \tau_{\text{burst}}$) unless strict Focus Bracket or Panorama geometry is proven | **Pick Best** triage + auto-rank |
| **Single** | Standalone capture outside temporal/visual clusters | Standalone item |

Users can always override any auto-group (`Split Group`, `Merge Selected`, or `Change Group Type` between Burst / Focus Stack / Panorama).

### Stage 4 — Subject-Aware "Best Shot" Burst Ranking
Naive global sharpness fails in wildlife photography because sharp background foliage outscores a shallow-DOF shot of a bird. Kestrel scores each frame inside a burst using a **subject-masked quality score**:

1. **Subject Mask (ANE):**
   - Run `VNGenerateForegroundInstanceMaskRequest` + `VNClassifyImageRequest` (falling back to `VNGenerateObjectnessBasedSaliencyImageRequest` for cluttered scenes, and optional `MDv6-mit-yolov9-c` / `MDv1000` when the wildlife pack is installed). *(Note: Apple's `VNRecognizeAnimalsRequest` only detects domestic cats and dogs and is not used for general wildlife.)*
   - Weight the head/eye region higher when animal landmarks or upper-saliency peaks are detected.
2. **In-Mask Sharpness (Metal / Accelerate):**
   - Compute high-frequency gradient energy (Tenengrad / Sobel magnitude + Laplacian variance) **strictly inside the subject mask**, normalized by mask luminance to avoid high-ISO noise masquerading as sharpness.
3. **Composite Score (0–100):**
   - `55%` Subject sharpness (with eye/head weighting)
   - `20%` Apple Vision Aesthetics (`CalculateImageAestheticsScoresRequest`)
   - `15%` Exposure health (penalize clipped subject highlights / severe underexposure)
   - `10%` Framing & motion stability (penalize clipped subject at frame edge)
4. Display a **crown badge** on the top-ranked shot and a small sharpness bar under each filmstrip thumbnail so the user can verify at a glance—never auto-deleting anything.

---

## 5. Metal Focus Stacking Engine

Designed for macro wildlife (insects, flora, amphibians) and deep-DOF landscapes shot handheld or on a tripod:

1. **Input Preparation:** Decode selected frames via `CIRAWFilter` into 16-bit linear `MTLTexture`s using a shared white balance / exposure baseline (so brightness doesn't flicker between slices).
2. **Reference Selection & Alignment:**
   - Choose the middle focal plane (or user-pinned anchor frame) as reference to minimize magnification drift from lens focus breathing.
   - Align each slice via multi-scale **affine + homography pyramid registration** (scale + rotation + translation + perspective) executed in Metal compute shaders, correcting both handheld shake and focus breathing magnification changes.
3. **Multi-Scale Pyramid Fusion (Metal Compute):**
   - For each aligned frame $k$, build a **Laplacian pyramid** $L_k^{(l)}$ (5–7 levels depending on resolution) and compute a local focus-energy map (modified Laplacian / complex-wavelet-style energy + spatial consistency smoothing).
   - **Coarse-to-fine blending:** At finer levels, select/blend coefficients from the sharpest slice using soft weights (suppresses hard transitions and halos around high-contrast edges like insect antennae or backlit feathers); at the coarsest base level, smooth-blend low-frequency illumination to keep colors natural.
   - Reconstruct the final 16-bit image by collapsing the fused Laplacian pyramid on GPU.
4. **Interactive Diagnostics & Export:**
   - Generate a **Focus Coverage Map** (color-coded by which slice won each region) and a **Focus-Peaking Overlay** so users immediately see if a frame was missed or introduced ghosting (e.g., wind-blown stem), allowing them to toggle individual slices in/out of the stack and re-fuse in `< 1 s`.
   - Export as 16-bit TIFF, 10-bit HEIF, or JPEG with combined EXIF metadata (e.g., `Kestrel Focus Stack (14 frames)` in metadata/description).

---

## 6. Metal Panorama Stitching Engine

Designed for wide habitat vistas and multi-frame landscape sweeps:

1. **Feature Detection & Matching:**
   - Extract scale/rotation-invariant keypoints & descriptors on downscaled luminance textures (Metal GPU FAST/ORB or DoG/SIFT-style pipeline) and match consecutive/overlapping pairs via RANSAC homography estimation.
2. **Projection Selection & Bundle Adjustment:**
   - Estimate total horizontal/vertical field of view from EXIF focal length + sensor crop factor (or homography decomposition).
   - Automatically choose **Planar** (narrow `< 55°`), **Cylindrical** (wide single-row horizontal sweeps), or **Spherical** (multi-row / ultra-wide), with manual override in the inspector.
   - Run lightweight global rotation bundle adjustment (`Accelerate` / LAPACK) across all frames to eliminate cumulative drift and wavy horizons.
3. **Photometric Gain & Vignette Compensation:**
   - Solve a small linear least-squares system over overlapping regions to equalize exposure and white balance differences between frames (essential when shooting aperture-priority sweeps across changing sky brightness).
4. **Optimal Seam Finding & Multi-Band Blending (Metal):**
   - Compute minimum-energy seam paths through overlap regions (avoiding slicing through moving wildlife/water/trees).
   - Perform **Burt–Adelson multi-band Laplacian pyramid blending** on GPU so blue skies and twilight gradients stitch with zero visible bands.
5. **Finishing Tools:**
   - One-click **Horizon Level**, **Auto-Crop to Inscribed Rectangle**, and full-res 16-bit export / Apple Photos import.

---

## 7. Wildlife Species Identification (Offline-First + Optional Online Lookup)

Apple's built-in `Vision` framework provides foreground instance masks and coarse scene tags (`VNGenerateForegroundInstanceMaskRequest`, `VNClassifyImageRequest`), not fine-grained species IDs (and `VNRecognizeAnimalsRequest` only detects domestic cats and dogs). Kestrel uses a **two-stage offline ANE pipeline** with an **optional, explicit online verification tier** (see [Species ID Research](SPECIES_ID_RESEARCH.md) for full Apple Silicon benchmarks).

### Tier 1 — Offline ANE Species Identification (Default, 100% Private)
1. **Multi-Crop Animal Detection & Gating:**
   - First pass (zero-download baseline): Build a **multi-crop ensemble** combining the whole frame, center square, and up to 4 subject crops from `VNGenerateForegroundInstanceMaskRequest` and `VNGenerateObjectnessBasedSaliencyImageRequest`, paired with `VNClassifyImageRequest` and negative prompts (e.g., `"a building"`, `"a person"`) to skip non-wildlife.
   - **Vision `dog` label gating:** BioCLIP frequently confuses domestic dogs with gray wolf; gate dog-vs-wolf predictions using Apple Vision's `dog` label.
   - Optional enhanced detector (candidate pack, pending benchmark validation): Core ML–converted **MegaDetector (`MDv6-mit-yolov9-c` / `MDv1000-redwood`)** for high recall on small, distant, or camouflaged wildlife and multi-subject separation.
2. **Fine-Grained Species Classifier (Core ML on ANE):**
   - **Empirically validated baseline:** MIT-licensed **BioCLIP 2.5 Huge (`ViT-H/14`, FP16)** split into **4 × ~300 MB Core ML `.mlmodelc` parts** (~1.2 GB total weights) so 100% of transformer ops stay on the Apple Neural Engine (verified via `MLComputePlan` `≥ 95%` ANE placement; a single 1.2 GB model silently falls back to CPU with no warning).
   - **Measured performance (M2 ANE):** **~68 ms per crop** (`14.8 crops/s`, 2.2× MPS FP16 GPU), or **~200 ms ANE model time per 3-crop photo**. First load incurs a **14–26 s** Core ML compilation (`0.3 s` cached), and macOS retains an additional **~1.2 GB E5 cache** under `~/Library/Caches/<bundle-id>/com.apple.e5rt.e5bundlecache` (clean up superseded versions on pack update/removal).
   - **Core ML `MLMultiArray` padded strides:** Always honor `MLMultiArray.strides` when reading or writing tensor buffers—Core ML arrays can be padded rather than tightly contiguous.
   - **Multi-crop aggregation & calibration:** Embed each crop at `224 × 224` and score each species as the average of its best crop and mean crop, `(max + mean) / 2`, so one tight crop can carry a small subject. Convert logits to probabilities via calibrated `softmax(50 × cosine + 0.3 × ln(1 + local_observations))` (the model's native logit scale of ~98 is overconfident).
   - **Model Delivery & Candidate Lighter Packs:** Keep the base macOS app lightweight and download/verify packs into `~/Library/Application Support/Kestrel/Models/`. **BioCLIP 2 (`ViT-L/14`)** and W8A16 quantization are candidate smaller packs pending validation on the 264-photo held-out benchmark.
3. **Taxonomy & Embedding Bank Safeguards:**
   - **Missing-group synthesis:** The published TreeOfLife text embeddings (794,878 taxa) omit all reptiles and most ray-finned fish. Synthesize missing reptile and ray-finned fish embeddings with the text encoder using `a photo of a {kingdom … genus species} with common name {name}` when building Kestrel's embedding bank.
   - **Latin spelling normalization:** Normalize orthographic variants between TreeOfLife and iNaturalist names (e.g., *bigelowii* vs. *bigelovii*) so exact-match lookups never silently drop valid species.
   - **Known blind spots:** Known look-alike collapses (e.g., teddybear cholla *Cylindropuntia bigelovii* misclassified as *C. fosbergii*) should roll back to genus where documented.
4. **Spatiotemporal Geo-Prior & Location Safeguards (Offline):**
   - **Adaptive radius widening:** Expand the local species search radius from **50 km up to 400 km** until at least **10,000 observations** are found (preventing starved candidate pools).
   - **Sparse local record fallback:** If the top local species has **`≤ 3` local records** and the worldwide prediction disagrees, report **genus only** (prevents rare local records from forcing absurd look-alikes, such as a lime/lemon labeled pomelo at 97%).
   - **GPS-less photos:** When GPS is absent, compare a **national list against the worldwide list** and report only the taxonomic rank where both agree.
   - **Stale camera GPS timestamp check:** Compare GPS fix timestamp against photo capture time and ignore/warn when drift exceeds **24 hours** (cameras often stamp an old cached fix onto new photos).
   - **Captive / garden caveat:** Note that iNaturalist's captive records catch only some captive animals and cultivated plants.
   - **Taxonomic roll-up:** Report species at `≥ 70%` calibrated confidence; otherwise sum probabilities by genus, family, order, and class and report the first rank reaching `70%`.
5. **Output & Overconfidence Warning:**
   - Top-3 candidates with **Common Name**, **Scientific Name**, **Taxonomic Group** (Bird, Mammal, Insect, Reptile, Plant, etc.), and **Calibrated Confidence**.
   - **Never treat high confidence as proof:** In the 1,747-photo personal library test, **all 4 likely errors scored 97–98%**. Present confidence as a ranking/triage signal alongside diagnostic confirmation controls rather than certainty.
   - Auto-grouped under sidebar **By Species** smart filters and written to IPTC/XMP keywords (`species:Falco sparverius`, `American Kestrel`) upon export/Apple Photos ingest.

### Tier 2 — Optional Online Lookup (Strict Opt-In)
When offline confidence is low (e.g., `< 70%`), juvenile plumage is ambiguous, or the user wants confirmation:

- **Explicit Consent & Privacy Contract:**
  - Disabled by default; enabled in `Settings → Wildlife ID & Privacy`.
  - Even when enabled, **never uploads in the background silently** unless the user explicitly clicks **"Verify Online"** (or enables an explicit "Auto-verify low-confidence picks" toggle).
  - **Minimal Payload:** Sends *only* a downscaled (~1024 px max edge) JPEG crop of the detected animal, stripping all camera EXIF/serial metadata—optionally attaching only coarsened coordinates (~10 km precision) + month if the user opts into geographic filtering.
- **Pluggable Online Providers:**
  1. **Candidate-Grounded BYO Vision-LLM Provider** (user supplies their own Gemini / Claude / OpenAI API key in macOS Keychain) — receives the cropped animal + Top-5 local BioCLIP candidates + coarsened region/month to verify diagnostic field marks and explain reasoning.
  2. **Optional BYO Pl@ntNet API** — official commercial-allowed flora specialist (500 free IDs/day, 87k+ plant species). *(Note: iNaturalist's undocumented `/v1/computervision/score_image` endpoint is intentionally avoided; public `/v1/taxa` links are used for reference only.)*
- **Local Caching:** Confirmed IDs are cached per asset hash so the same photo/burst never needs repeated network lookups, and confirming an ID on one frame can propagate to the entire burst with one click.

---

## 8. Apple Silicon Memory & Concurrency Strategy

Processing 20× 45 MP RAW frames in 16-bit float (`8 bytes/pixel`) naively requires ~7.2 GB just for uncompressed textures—easy to blow up a 16 GB Mac if pyramids are held simultaneously in memory.

Kestrel prevents OOM and thermal throttling via:
- **Streaming Pyramid Accumulation (Focus Stacking):** Decode, align, and accumulate slices sequentially into running extended-linear Display P3 pyramid / guided-filter depth-map accumulators rather than holding all full-res pyramids in RAM at once, keeping peak memory bounded even on 120-slice stacks.
- **Tiled Compute & `1,024 px` Deep-Zoom Pyramids for Giant Panoramas:** Pass 1 solves registration, 3D $SO(3)$ bundle adjustment, and Graph-Cut seams on `1,024 px` proxies; Pass 2 streams Stage 6 tiles in column-major order and builds a disk-backed `1,024 × 1,024` Display P3 `PanoramaTilePyramid` rendered through `MetalTiledImageViewport` (`<= 128 MB` LRU tile cache). Standard single-texture uploads in `RAWDecoder` are clamped to `16,384 px` (matching Apple Silicon's hardware limit), and HEIC master exports above `16,384 px` automatically route to lossless 16-bit LZW TIFF.
- **Single Immutable `CIContext` & `UnifiedMemoryWatchdog`:** `MetalContext` holds one persistent `CIContext` (cleared in-place, never rotated, avoiding internal `MTLHeap` slab leaks). `UnifiedMemoryWatchdog` polls Mach `TASK_VM_INFO` `phys_footprint` (`1.6 GiB` soft trim / `2.2 GiB` hard purge), and `MergedMasterArtifactStore` enforces a `1 GiB` LRU disk quota across persisted diagnostics and tile pyramids.
- **Hardware-Aware Queues:**
  - Dedicated Swift structured-concurrency queues: `.userInteractive` for 120 Hz Metal viewport pan/zoom (`⌥⌘F` Focus Peaking, `⌘+`/`⌘-` zoom, `Space`/`Z` Fit ↔ 1:1), `.utility` for ANE indexing & species ID, `.userInitiated` for active Focus Stack / Panorama jobs with live progress and instant cancellation.
  - Monitor `ProcessInfo.processInfo.thermalState` and available GPU working set (`MTLDevice.recommendedMaxWorkingSetSize`) to scale concurrency dynamically on fanless MacBook Air vs. Mac Studio.

---

## 9. Local Persistence & Sidecar Cache

Kestrel never mutates original RAW files. All non-destructive metadata, feedback, staged deletions, and merged-master links live in a local **SQLite WAL** database (`~/Library/Application Support/Kestrel/catalog.sqlite`, managed by `SidecarCatalog`), paired with disk-backed merged-master artifacts under `~/Library/Application Support/Kestrel/MergedArtifacts/` (`1 GiB` LRU quota):

- **`asset_state`:** Keyed by `asset_id` (`PhotoAsset.id`); stores `sharpness_score`, `species_label`, `is_favorite` (synced with Apple Photos Favorites), `species_family`, `wildlife_scanned`, `scene_tags`, `subject_bbox` (normalized top-left bounding box), `optical_exif` (persisted camera/lens/focal/exposure headers for whole-library Insights), `group_kind_override` (locks manual group-type corrections against background refinement), `updated_at`, and the legacy `pick_state` column (preserved for backward compatibility; **Pick/Reject UX is retired** in favor of Apple Photos Favorites `♥` / `F` / `.`, reversible Staged Trash `⌫` → `⇧⌘⌫`, and `Keep Only This` `⌥⌫`).
- **`classification_feedback`:** Structured user feedback records (`feedback_id`, `created_at`, `feedback_kind`, `asset_ids_json`, `predicted_value`, `corrected_value`, `focal_length_mm`, `frame_count`, `note`) capturing misclassified groups and wildlife species corrections, exportable from Settings as JSON.
- **`staged_photo_deletions`:** Reversible queue of Apple Photos assets staged via `⌫` / `⌥⌫` (`asset_id`, `local_identifier`, `filename`, `staged_at`), persisting across album switches and restarts until committed in a single PhotoKit confirmation (`⇧⌘⌫`) or undone (`⌘Z` / `⌃Z`).
- **`merged_masters`:** Indexed by `exported_asset_id` and `source_group_id` (`master_id`, `source_group_id`, `source_asset_ids_json`, `exported_asset_id`, `kind`, `projection`, `pixel_width`, `pixel_height`, `matched_feature_count`, `fused_slice_count`, `elapsed_seconds`, `alignment_map_path`, `coverage_map_path`, `display_preview_path`, `tile_pyramid_dir`, `created_at`). Uses `ON CONFLICT(master_id) DO UPDATE` with `COALESCE` so partial metadata refreshes never clobber an existing non-null `exported_asset_id` or artifact path.
