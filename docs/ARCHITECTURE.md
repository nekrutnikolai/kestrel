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
        CLUST["Temporal + Visual + Geometry Clustering"]
        BURST["Burst Ranker (Animal/Subject Mask + Focus Score)"]
        BRACK["Focus Bracket Detector"]
        PANO["Panorama Sweep Detector"]
    end

    subgraph Compute["Tier 2: 16-Bit RAW & Apple Silicon Compute"]
        RAW["GPU 16-Bit RAW Decode (CIRAWFilter -> MTLTexture)"]
        STACK["Metal Focus Stacker (Align + Laplacian Pyramid)"]
        STITCH["Metal Panorama Stitcher (Warp + Multi-Band Blend)"]
        WILD["Wildlife ID (ANE Core ML + Geo-Prior + Opt-in Online)"]
    end

    subgraph Output["Export & Sync"]
        APOut["Send Picks & Merged Masters to Apple Photos"]
        DiskOut["Export 16-bit TIFF / DNG / HEIF / JPEG + IPTC/XMP"]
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

    RAW --> APOut
    STACK --> APOut
    STITCH --> APOut
    WILD --> APOut
    STACK --> DiskOut
    STITCH --> DiskOut
```

---

## 2. Two-Tier RAW Pipeline

Camera RAW files (`.CR3`, `.ARW`, `.NEF`, `.RAF`, `.ORF`, `.RW2`, `.DNG`) are 25–100 MB each. Decoding every frame in full 16-bit linear space during initial browsing destroys responsiveness. Kestrel splits RAW handling into two tiers:

### Tier 1 — Instant Triage (<10 ms/photo)
- **Embedded Preview Extraction:** Nearly all camera RAW files embed a camera-rendered JPEG preview (often full-res or half-res) readable via `CGImageSourceCreateThumbnailAtIndex` (`ImageIO`) without running demosaicing.
- **Metadata Extraction:** Read `DateTimeOriginal`, `SubSecTimeOriginal`, `FocalLength`, `ExposureTime`, `FNumber`, `ISOSpeedRatings`, `ExposureBiasValue`, `GPS`, orientation, and camera/lens identifiers via `CGImageSourceCopyPropertiesAtIndex` (supplemented by targeted MakerNote parsing for focus distance / drive mode where available).
- **Use Cases:** Instant folder scan, thumbnail filmstrips, ANE perceptual embeddings, initial group clustering, and rapid full-screen scrubbing.

### Tier 2 — Precision GPU Decode (On Demand)
- **16-Bit Linear Decode:** Decode directly on the GPU via `CoreImage`'s `CIRAWFilter` into an `rgba16Float` `MTLTexture` (preserving full highlight/shadow headroom and Display P3 / wide-gamut color).
- **Use Cases:**
  - 100% pixel-peeping loupe & synced burst comparison
  - Focus stacking input textures (eliminates 8-bit banding and preserves highlight transitions)
  - Panorama stitching input textures (enables clean exposure gain equalization before tone mapping)
  - Final master export (16-bit TIFF, lossless/compressed DNG, 10-bit HEIF, or JPEG) with full EXIF/IPTC/GPS metadata carried forward from the reference RAW.
- **Extensibility:** Wrap decoding behind a `RAWDecoder` protocol. Default to Apple's native `CIRAWFilter` (hardware-accelerated, zero C++ dependency footprint), leaving a clean seam to add an optional `LibRaw` backend later if an exotic/brand-new camera RAW format isn't yet supported by macOS.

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
| **Focus Bracket** | High overlap (`> 92%`), tiny translation (`< 3%`), identical focal length, **and** shifting sharpness peaks across tiles (or monotonic MakerNote focus-distance step) | 1-click **Merge Focus Stack** |
| **Panorama Sweep** | Consistent focal length & orientation, monotonic translation vector along an axis (or 2D grid), `20%–75%` overlap between consecutive frames | 1-click **Stitch Panorama** |
| **Burst / Sequence** | Short cadence (e.g., `< 2.5 s` avg gap), low perceptual distance $d < \tau_{\text{burst}}$, moving subject or slight reframing | **Pick Best** triage + auto-rank |
| **Similar Scene / Retakes** | Longer gap (`2.5–30 s`), moderate perceptual similarity $d < \tau_{\text{scene}}$ | Grouped stack (expandable) |
| **Single** | None of the above | Standalone item |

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
1. **Animal Detection & Tight Crop:**
   - First pass: `VNGenerateForegroundInstanceMaskRequest` + `VNClassifyImageRequest` (built-in, zero bundle size).
   - Enhanced detector (model pack): Core ML–converted **MegaDetector (`MDv6-mit-yolov9-c` / `MDv1000-redwood`)** for high recall on small, distant, or camouflaged wildlife and multi-subject separation.
   - Crop tightly around each detected animal with ~15% padding before classification (huge accuracy gain on telephoto shots where the subject is only 5–15% of the frame).
2. **Fine-Grained Species Classifier (Core ML on ANE):**
   - Run MIT-licensed **BioCLIP 2 (`ViT-L/14`, Default Pack)** or **BioCLIP 2.5 Huge (`ViT-H/14`, Pro Pack)** split into ≤300 MB Core ML `.mlmodelc` chunks so 100% of transformer ops stay on the Apple Neural Engine (verified via `MLComputePlan`), paired with a precomputed all-kingdom species embedding bank (explicitly covering reptiles, amphibians, and fish).
   - **Model Delivery:** Keep the base macOS app lightweight; download/verify the species model pack on first opt-in enablement (stored in `~/Library/Application Support/Kestrel/Models/`), allowing model updates without reinstalling the app.
3. **Spatiotemporal Geo-Prior Re-ranking (Offline):**
   - Read EXIF GPS coordinates (or user-supplied shoot region / camera clock-offset recovery) + capture month.
   - Apply a lightweight offline species-range prior (GBIF CC0/CC-BY H3 seasonal occurrence SQLite + optional SINR neural prior) plus a worldwide sanity check (`FAR_MARGIN`) and taxonomic roll-up (`species → genus → family`).
4. **Output:**
   - Top-3 candidates with **Common Name**, **Scientific Name**, **Taxonomic Group** (Bird, Mammal, Insect, Reptile, Plant, etc.), and **Confidence Score**.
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
- **Streaming Pyramid Accumulation (Focus Stacking):** Decode, align, and accumulate slices sequentially (or in small batches of 2–3) into running pyramid accumulator buffers rather than holding all 20 full-res 16-bit pyramids in RAM at once. Peak memory stays under ~1.5–2.5 GB even for a 40-frame 60 MP stack.
- **Tiled Compute for Giant Panoramas:** For stitched panoramas exceeding Metal's max texture dimension (`16384 × 16384` px) or memory budget, render output in overlapping GPU tiles (`4096 × 4096`) and stream directly to disk (`CGImageDestination` / tiled TIFF).
- **Hardware-Aware Queues:**
  - Dedicated Swift structured-concurrency queues: `.userInteractive` for 120Hz Metal viewport pan/zoom, `.utility` for ANE indexing & species ID, `.userInitiated` for active Focus Stack / Panorama jobs with live progress and instant cancellation.
  - Monitor `ProcessInfo.processInfo.thermalState` and available GPU working set (`MTLDevice.recommendedMaxWorkingSetSize`) to scale concurrency dynamically on fanless MacBook Air vs. Mac Studio.

---

## 9. Local Persistence & Sidecar Cache

Kestrel never mutates original RAW files. All triage state lives in a lightweight local **SQLite** database (`~/Library/Application Support/Kestrel/catalog.sqlite` + optional per-folder `.kestrel/` sidecar cache):
- Indexed asset fingerprints (path / PhotoKit `localIdentifier` + fast partial content hash)
- Computed FeaturePrint vectors, sharpness scores, subject bounding boxes, and species predictions
- User triage state (`pick` / `reject` / `unflagged`), manual group edits, and links between source brackets and rendered Focus Stack / Panorama masters
- Cached Tier 1 thumbnails (LRU disk cache with configurable GB cap)
