<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/kestrel-icon-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/kestrel-icon.png">
    <img src="assets/kestrel-icon.png" alt="Kestrel app icon" width="144" height="144">
  </picture>
</p>

<h1 align="center">Kestrel</h1>

**Kestrel** is a native, Apple Silicon hardware-accelerated macOS app for **group-first RAW photo triage**, **focus stacking**, **panorama stitching**, and **wildlife species identification**—designed around [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines).

> **Status:** Phases 0–5 Built, Decoupled & Verified on Apple M2 Metal GPU + Neural Engine
> **Design & Code Standards:** UI follows [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines); Swift source code uses Google-style docstrings (`Args:`, `Returns:`, `Throws:`, `Note:`).

---

## Why Kestrel?

Traditional photo organizers dump 800 shots from a field shoot into a flat grid and make you manually hunt through bursts, focus brackets, and panorama sweeps one frame at a time.

Kestrel flips the workflow to **group-first triage**:

1. **Auto-Group by Intent:** Point Kestrel at an SD card, shoot folder, or Apple Photos album. Using EXIF timing/optics + Neural Engine perceptual embeddings + frame registration, Kestrel automatically organizes shots into:
   - **Bursts** → ranked by *subject/eye sharpness* so you pick the keeper in seconds
   - **Focus Brackets** → 1-click GPU focus stack
   - **Panorama Sweeps** → 1-click GPU panorama stitch
   - **Wildlife Sightings** → offline Neural Engine species ID (with optional opt-in online verification)
2. **Stage First, Sync Cleanly to Apple Photos:** Cull RAW bursts and merge stacks/panos locally at full SSD + Metal speed, then send *only* your winning RAWs and merged masters into **Apple Photos**—keeping iCloud Photos lean and clutter-free, while still letting you open and process existing Photos albums via `PhotoKit`.
3. **Built for Apple Silicon:** Every heavy operation runs natively on the **Neural Engine (ANE)**, **Metal GPU**, and **Accelerate (vDSP/vImage)** over Unified Memory—zero Electron, zero cloud lock-in.

---

## Hardware Acceleration Overview

| Subsystem | Apple Silicon Engine | Apple Frameworks / Tech |
| --- | --- | --- |
| Fast RAW preview & EXIF scan | Media / ImageIO | `CGImageSource`, embedded RAW previews |
| 16-bit RAW demosaic & color | GPU | `CoreImage` (`CIRAWFilter`), Display P3 |
| Auto-grouping & burst similarity | Neural Engine (ANE) | `Vision` (`VNGenerateImageFeaturePrintRequest`) |
| Subject detection & burst ranking | ANE + GPU / AMX | `VNGenerateForegroundInstanceMaskRequest`, `VNClassifyImageRequest`, Metal/Accelerate gradient sharpness |
| Focus stacking | GPU + AMX | Metal compute shaders (alignment + Laplacian pyramid fusion) |
| Panorama stitching | GPU + Vision | Cylindrical/planar warp, exposure gain, Metal multi-band blending |
| Wildlife species ID (offline) | Neural Engine (ANE) | Core ML (animal detector + BioCLIP / iNat21 species model + geo-prior) |
| Viewport & 100% synced loupe | GPU (120Hz ProMotion) | `MTKView` (`MetalKit`), mipmapped `MTLTexture` cache |

---

## Documentation Map

- **[Architecture & Technical Proposal](docs/ARCHITECTURE.md)** — End-to-end design covering the two-tier RAW pipeline, Apple Photos hybrid integration, smart grouping algorithms, Metal focus stacking & panorama engines, offline/online wildlife ID, and unified memory management.
- **[macOS HIG & UX Design](docs/UX_HIG_DESIGN.md)** — Window layout (`NavigationSplitView`), keyboard-first culling ergonomics, mode-specific canvases, settings, color management, and accessibility.
- **[Execution Roadmap](docs/ROADMAP.md)** — Phased build plan (Phase 0 through Phase 5) with concrete deliverables, module boundaries, and performance targets.
- **[Architectural Decision Records](docs/DECISIONS.md)** — Opinionated recommendations and open trade-offs (Apple Photos workflow, RAW decoding, Core ML model distribution, sidecar persistence, online lookup privacy).
- **[Species ID & Apple Silicon Core ML Research](docs/SPECIES_ID_RESEARCH.md)** — Comparative design matrix for MegaDetector v6/v1000, BioCLIP 2 / 2.5 Huge, SpeciesNet, iNat21, GBIF H3 + SINR offline geo-priors, and candidate-grounded online verification.
- **[Empirical BioCLIP 2.5 ANE Benchmarks](docs/research/species-id/README.md)** — Measured M2 Neural Engine throughput charts, accuracy calibration, and 4-part Core ML split conversion scripts.

---

## Quick Start (Phase 0 Build & Bundle)

```bash
# Run the 14-check orthogonal verification suite (Core, SQLite, EXIF, Grouping, Focus Stack, Panorama, Species ID, Export, Metal)
swift run --build-system native --disable-sandbox KestrelVerify

# Build & ad-hoc sign optimized release (-O) dist/Kestrel.app (includes Windhover .icns + PhotoKit & Dock drag-drop Info.plist)
./scripts/bundle-app.sh release
open dist/Kestrel.app
```

---

## Planned Target Environment

- **Hardware:** Apple Silicon Macs (`arm64`, 16 GB+ Unified Memory recommended for 45–60 MP RAW stacks)
- **OS:** macOS 15+ (leveraging modern `Vision`, `CoreML`, `CoreImage`, `Metal`, `PhotoKit`, and SwiftUI APIs)
- **Stack:** Swift 6, SwiftUI + AppKit (`MTKView`), Metal Shading Language (MSL), Core ML, PhotoKit
- **Toolchain Note:** Full Xcode (selected via `xcode-select`) is recommended once implementation begins for precompiled `.metallib` shaders, Asset Catalogs, PhotoKit entitlements, and app signing/notarization.
