> [!NOTE]
> **Status — Implemented:** The native Swift / Accelerate / Metal algorithmic upgrades researched in this document have been implemented in:
> - [PanoramaTilePyramid.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/PanoramaTilePyramid.swift) (`1,024 px` Display P3 deep-zoom tile pyramids)
> - [PanoramaAlignmentMapRenderer.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/PanoramaAlignmentMapRenderer.swift) (`Result | Alignment` seams & matched-features diagnostic viewer)
> - [MetalPanoramaService.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/MetalPanoramaService.swift) (16-bit extended-linear Display P3, 3D $SO(3)$ bundle adjustment, radial vignette compensation, Graph-Cut seams, adaptive `Boundary Warp`, two-pass full-sensor column streaming)
> - [MetalFocusStackService.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/FocusStack/MetalFocusStackService.swift) (`Natural` Guided-Filter Depth Map & `Detailed` Extended-Linear Pyramid modes, MAD bokeh noise gate, symmetric running-max softmax, `1280 px` 6-DOF affine alignment)
>
> The tables below reflect the pre-upgrade baseline audit that motivated these implementations; see [ENGINEERING_LOG.md](ENGINEERING_LOG.md) §12.4–§12.23 for implementation and verification history.

# Industry & Open-Source Panorama Stitching and Focus Stacking Study

> [!IMPORTANT]
> **Executive Verdict — Do NOT bundle Hugin (`enblend` / `enfuse` / `libpano13`), OpenCV (`cv::Stitcher`), or `focus-stack` CLI binaries.**
> - **Hugin / Enblend / Enfuse** are **GPL-2.0+** (Mac App Store & proprietary bundling blocker), CPU-bound on macOS (OpenCL is deprecated), lack native RAW decoding, and write **15–30 GB of temporary 16-bit TIFFs** to disk for a 120-slice stack.
> - **`PetteriAimonen/focus-stack`** is **MIT-licensed**, so its algorithms are clean to adapt, but bundling its CLI pulls `+80–150 MB` of OpenCV C++, uses deprecated OpenCL, collapses RGB to PCA grayscale, and still requires disk TIFF I/O.
> - **Adobe Lightroom Classic** still has **no native built-in Focus Merge** (requiring an `O(N)` RAM round-trip to Photoshop `Auto-Blend Layers`, which stalls on 80–120 RAWs)—making Kestrel's `O(1)` streaming Metal focus stacker a major native differentiator.
>
> **Recommended Two-Part Strategy:**
> 1. **Native Swift / Accelerate / Metal Algorithmic Upgrades (`0 KB` external dependencies):** Fix the exact mathematical & bit-depth gaps identified in Kestrel's `KestrelCompute` engines below.
> 2. **Optional Zero-Bloat `"Open Group in…"` Handoff (`~80 LOC` via `NSWorkspace`):** Auto-detect if the user has `Hugin`, `PTGui`, `Helicon Focus`, `Zerene Stacker`, `Lightroom`, or `Affinity Photo` installed in `/Applications` and expose a contextual handoff for 1% edge cases (360° VR spheres, manual control points).

---

## Part 1: Panorama Stitching — Industry vs. Kestrel Today

### Pipeline Comparison Matrix

| Stage | Lightroom / ACR | Hugin (`cpfind` + `nona` + `enblend`) | PTGui Pro | OpenCV `cv::Stitcher` | Kestrel Today (`Sources/KestrelCompute/Panorama/`) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Bit Depth & Color** | **16-bit Linear DNG** (scene-referred; full post-stitch WB & highlight recovery) | 16-bit / 32-bit float TIFF via disk (no native RAW decode) | Native RAW → 16-bit TIFF / 32-bit HDR | 8-bit `CV_8UC3` default | **`CIRAWFilter` → 8-bit gamma Display P3 `RGBA8`** (clips >1.0 sky highlights) |
| **Lens Pre-Correction** | Auto lens profile (distortion + radial vignetting + CA) | Jointly solved radial `(a,b,c)` + **EMoR radial vignette** (`vig_optimize`) | Solved radial distortion + radial vignette | None | **None** (`isLensCorrectionEnabled` unset; scalar-only RGB gain) |
| **Global Alignment** | 3D spherical rotation bundle adjustment + auto-straighten | Global Levenberg-Marquardt over `(yaw, pitch, roll, hfov, a,b,c)` | Global LM + viewpoint parallax correction | **3D rotation BA** ($H_{ij} = K_i R_i R_j^T K_j^{-1}$) + up-vector wave correction | **2D `(dx,dy,roll)` linear springs** + chained planar homographies; portrait/crop focal-length bug |
| **Seam Finding** | Multi-label Graph-Cut | **Graph-Cut / NFT** + seam optimizer | Optimum Seam Placement around moving objects | **Boykov–Kolmogorov Graph-Cut** | **Sequential 1D monotonic DP** (`Δ ≤ 1 px/row` on `1280 px` grid) |
| **Blending & Warp** | Multi-band Laplacian + high-order resampling | Adaptive 7–9 level Burt–Adelson spline + Lanczos/Spline36 | GPU multi-band + Lanczos | Multi-band Laplacian (untiled RAM) | **Tiled Metal 5-level `.rgba16Float` pyramid** (`2048 px` tiles); hardware bilinear warp |
| **Borders** | Auto-Crop + **Boundary Warp** mesh + Fill Edges | Auto-Crop | Auto-Crop | None | **Exact $O(WH)$ largest-inscribed-rectangle Auto-Crop** |
| **License** | Proprietary | **GPL-2.0+** | Proprietary | **Apache-2.0** | **100% Native Swift / Metal** |

### Exact Codebase Gaps Identified in `Sources/KestrelCompute/Panorama/`

1. **8-Bit Display P3 Bottleneck ([MetalPanoramaService.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/MetalPanoramaService.swift#L336-L356), [PanoramaTileBlender.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/PanoramaTileBlender.swift#L251-L257)):** Rendering into `.RGBA8` clips >1.0 RAW sky highlights before gain compensation and causes 8-bit sky banding.
2. **Portrait & APS-C / MFT Focal-Length Bug ([PanoramaProjectionMath.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/PanoramaProjectionMath.swift#L39-L44)):** Assumes `sensorWidthMM = 36.0` along `refW` even for portrait frames (`24 mm`) and APS-C bodies (Fujifilm X-T5 / Canon 7D Mark II)—skewing cylindrical/spherical focal length by **1.5×–2.4×**.
3. **Missing Lens Distortion & Radial Vignetting ([PanoramaGainCompensation.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/PanoramaGainCompensation.swift#L12-L23)):** Flat per-frame RGB gain cannot remove wide-angle/telephoto corner falloff ("venetian blind" vertical sky bands).
4. **2D Translation Springs vs. 3D Rotation Bundle Adjustment ([PanoramaRegistration.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/PanoramaRegistration.swift#L915-L955), [PanoramaProjectionMath.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/PanoramaProjectionMath.swift#L79-L133)):** Cannot un-bow sinusoidal wavy horizons from pitched handheld sweeps and ignores cross-row edges in curved projections.
5. **1D Monotonic DP Seam & 5-Level Bilinear Tile Blend ([PanoramaSeamFinder.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/PanoramaSeamFinder.swift#L61-L265), [PanoramaShaders.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/Panorama/PanoramaShaders.swift#L134-L190)):** `floor()` sampling on the 1280 px seam mask creates 12 px stair-steps in band $L_0$, bilinear warp softens fine feathers, and 5 pyramid levels (`~32 px` transition) are too shallow for 16,000 px skies.

---

## Part 2: Focus Stacking — Industry & OSS vs. Kestrel Today

### Pipeline Comparison Matrix

| Engine | Core Fusion Methods | Memory & RAW Profile | Halo / Bokeh / Detail Behavior | License |
| :--- | :--- | :--- | :--- | :--- |
| **Lightroom + Photoshop** | LrC has **no native Focus Stack**; PS `Auto-Blend Layers` uses winner masks + Laplacian pyramid | **`O(N)` RAM** (loads all `N` full-res layers at once; stalls on 80–120 RAWs) | Good on 5–15 landscape frames; jagged mask halos on complex macro | Proprietary |
| **Helicon Focus** | **Method B (Depth Map)** (`Z(x,y)` continuous depth surface) + **Method C (Pyramid)** + Raw-in-DNG-out | Fast C++/OpenCL streaming | **Method B:** Zero noise buildup, exact single-slice color & creamy bokeh.<br>**Method C:** Best on crossing hairs/bristles; slight bokeh grain. | Proprietary |
| **Zerene Stacker** | **DMap** (depth map + **Contrast Threshold** keeping bokeh unstacked) + **PMax** (pyramid) | Disk-cached Java/C | Pros combine **DMap** (clean bokeh/surfaces) + **PMax** (fine crossing hairs) | Proprietary |
| **`PetteriAimonen/focus-stack`** | **2D Complex Daubechies Wavelet (CWT)** (Forster et al. 2004) on PCA grayscale + sub-band consistency | Batched `O(1)` RAM, but requires 16-bit TIFF disk I/O + OpenCV + deprecated OpenCL | Complex wavelets separate magnitude from phase → far less edge ringing than real Laplacian pyramids | **MIT** |
| **Hugin `align_image_stack` + `enfuse`** | Mertens–Kautz–Van Reeth contrast pyramid (`--hard-mask`) | Writes `N` full-res 16-bit TIFFs to disk (~20 GB for 120 slices), slow single-CPU | High-contrast dark/bright edge halos unless window flags are hand-tuned | **GPL-2.0** |
| **Kestrel Today (`Sources/KestrelCompute/FocusStack/`)** | 7-level Metal Burt–Adelson Laplacian pyramid + fine-focus guided energy + peak-forgetting/gating | **Best-in-class `O(1)` GPU Unified Memory** (~2.3 GB constant for 120+ RAWs, 0 disk I/O) | Preserves 120-slice color/contrast; remaining gaps: **foreground defocus halos, PMax bokeh grain, gamma-space blending, order asymmetry, no Depth Map mode** | **100% Native Swift / Metal** |

### Exact Codebase Gaps Identified in `Sources/KestrelCompute/FocusStack/`

1. **Foreground-Over-Background Defocus Halos ([FocusStackShaders.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/FocusStack/FocusStackShaders.swift#L289-L336)):** Isotropic 9-tap Gaussian energy blur at coarse levels (`9 × 64 = 576 px` at level 6) + `0.55 * maxE` dilates sharp foreground energy outside object silhouettes into the blurry background occlusion zone.
2. **Bokeh Noise Ratcheting & No `Depth Map` Mode ([FocusStackShaders.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/FocusStack/FocusStackShaders.swift#L382-L398)):** In smooth out-of-focus wildlife/macro backgrounds where true signal `e ≈ 0`, `weightPower = 4.5` locks onto random per-slice sensor noise spikes instead of keeping smooth single-slice bokeh (Zerene DMap's Contrast Threshold / Helicon Method B).
3. **Arrival-Order Asymmetry ([FocusStackShaders.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/FocusStack/FocusStackShaders.swift#L382-L398)):** A sub-peak slice (`e = 0.4`) arriving *before* peak (`e = 1.0`) is decayed by `0.4^6 = 0.0041`, whereas arriving *after* peak gets `smoothstep(0.22, 0.50, 0.40) = 0.706`—a 175× asymmetry solved cleanly by a **running-max stabilized log-sum-exp softmax**.
4. **Gamma-Space Blending & 640 px 4-DOF Alignment Ceiling ([MetalFocusStackService.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/FocusStack/MetalFocusStackService.swift#L1221), [FocusStackAlignment.swift](file:///Users/nekrutnikolai/git/kestrel/Sources/KestrelCompute/FocusStack/FocusStackAlignment.swift#L52)):** Blending in gamma Display P3 darkens bright specular edges and clips >1.0 HDR highlights; 640 px 4-DOF similarity proxies discard perspective tilt on handheld macro shots.

---

## Part 3: Recommended Native Metal Roadmap (Zero Slider Bloat)

```mermaid
flowchart LR
    subgraph FocusStack["Focus Stack Native Metal Upgrades"]
        FS1["1. Symmetric Softmax + Auto Noise-Floor Bokeh Gate + Linear-Light Fusion"] --> FS2["2. Native Metal Guided-Filter Depth Map Mode (Natural vs Detailed)"]
        FS2 --> FS3["3. Edge-Stopping Guided Energy Blur + 1280px 6-DOF Alignment"]
    end
    subgraph Panorama["Panorama Native Metal Upgrades"]
        P1["1. 16-Bit Linear RGBAh + Portrait/APS-C Focal Fix + Lens/Vignette Model"] --> P2["2. 3D Rotation Bundle Adjustment (SO(3)) + Horizon Wave Straightening"]
        P2 --> P3["3. Graph-Cut Seam + Catmull-Rom Warp + Global Coarse Pyramid + Boundary Warp"]
    end
```

### Recommended Next Steps (Keeping UI Minimalist per Apple HIG)
1. **Focus Stack (`Natural` vs `Detailed` 1-click toggle, zero technical sliders):**
   - **P1:** Symmetric running-max softmax + automatic MAD noise-floor bokeh gate + extended linear Display P3 pyramid fusion.
   - **P2:** Add a native Metal Guided-Filter **`Natural` (Depth Map)** mode alongside **`Detailed` (Pyramid)**—giving Kestrel Helicon B/C & Zerene DMap/PMax parity with zero disk I/O.
   - **P3:** Edge-aware Guided Filter energy smoothing + `1280 px` regularized 6/8-DOF alignment & per-channel RGB gain.
2. **Panorama (`Boundary Warp` 0–100% slider alongside `Auto-Crop`, zero manual CP clutter):**
   - **P1:** Upgrade tile pipeline from 8-bit `RGBA8` to **16-bit extended linear `.rgba16Float`** + enable `CIRAWFilter.isLensCorrectionEnabled`, fix APS-C / portrait focal-length math (`kCGImagePropertyExifFocalLenIn35mmFilm` + `max(W, H)`), and add radial vignette compensation $V(r) = 1 + c_1 r^2 + c_2 r^4$.
   - **P2:** Replace 2D translation springs with **Brown & Lowe 3D rotation bundle adjustment ($R_i \in SO(3), f$) + automatic wave straightening** (`Accelerate` LAPACK), Catmull-Rom GPU warp, smooth seam upsampling, and global coarse-band sky blending.
   - **P3:** Multi-label **Boykov–Kolmogorov Graph-Cut** seam finder (routes around moving wildlife/branches in `< 40 ms`) + optional **Boundary Warp** quad-mesh solver.
3. **Optional External App Handoff (`"Open Group in…"`):**
   - Lightweight `NSWorkspace` detection in the group `⋯` / right-click menu to hand original RAWs to `Hugin`, `PTGui`, `Helicon Focus`, `Zerene Stacker`, or `Lightroom` if installed—zero bundled binaries or GPL exposure.
