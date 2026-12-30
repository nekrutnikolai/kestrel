# Kestrel — Wildlife Species Identification & Apple Silicon Core ML Research

This document evaluates detection, fine-grained species classification, offline spatiotemporal geo-priors, and optional online verification options for **Kestrel** on Apple Silicon (Core ML / Apple Neural Engine), with inspector presentation and privacy opt-in controls aligned to [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines).

It complements the empirical M2 Neural Engine benchmark charts and 4-part Core ML split conversion scripts in [`docs/research/species-id/README.md`](research/species-id/README.md), focusing on model-family trade-offs, licensing, offline geo-priors, and online verification options for shipping inside Kestrel.

---

## 0. Proven Apple Silicon ANE Findings (Hard Requirements for Phase 4)

1. **BioCLIP 2.5 ViT-H/14 (`imageomics/bioclip-2.5-vith14`) runs 100% on the M2 ANE — if split.**
   - As a single ~1.2 GB FP16 `.mlmodelc`, Core ML silently falls back to CPU (~5.5 crops/s).
   - Splitting the 32 transformer blocks into **4 sequential ~300 MB `.mlmodelc` parts** (`convert_to="mlprogram"`, `FLOAT16`, `minimum_deployment_target=iOS18`) places **100% of 745 ops on the ANE** (verified via `MLComputePlan`), hitting **14.8 crops/s (~67.6 ms/crop)** vs. 6.7 crops/s on MPS FP16 GPU (**2.2× faster**).
   - Cosine similarity vs. FP32 was **`0.9997` (`cos_mean`)** on the 120-photo FP32 benchmark (119/120 identical answers, `cos_min` `0.9962`), and **`0.9996` (`cos_mean`)** on the 1,744-photo ANE-vs-GPU run (1,738/1,744 identical classifications, `cos_min` `0.9803`).
   - First load incurs a **14–26 s** Core ML compilation (`0.3 s` cached; `13.6 s` recorded in the `results.json` compute run), and macOS keeps an additional **~1.2 GB E5 compiled cache** under `~/Library/Caches/<bundle-id>/com.apple.e5rt.e5bundlecache`.
   - FP16 matched FP32 on 120/120 tested photos (max confidence delta `0.3%`, half the RAM); `bfloat16` was ~1.8× slower on M2 MPS (`3.8` vs. `6.7` crops/s) and should be avoided.
2. **Calibrated open-vocabulary classification + taxonomic roll-up works well — with an overconfidence caveat.**
   - On 264 post-cutoff research-grade iNaturalist photos, `BioCLIP 2.5 + regional counts + taxonomic roll-up` hit **93% species (246/264), 96% genus (254/264), 98% family (259/264)** top-1 accuracy (**184/185** at ≥90% reported confidence, **37/40** at 70–89%).
   - In a random sample from the 1,747-photo personal library, 63 were confirmed, 27 plausible, 2 unnamed, and **4 likely wrong — and all 4 scored 97–98% confidence**. Never present high confidence as proof.
   - Multi-crop aggregation `(S.max(0) + S.mean(0)) / 2` across whole/center/foreground-mask/salient crops, negative-prompt gating (`NEG`), sparse local record fallback (`≤3` records + worldwide disagreement → genus only), and Vision `dog` label gating reduce real-world errors.
3. **TreeOfLife published text embeddings have taxonomic & spelling gaps.**
   - The official `txt_emb_bioclip-2.5-vith14` bank (794,878 taxa) omits all reptiles and most ray-finned fish, requiring custom text-encoder synthesis (`a photo of a {kingdom … genus species} with common name {name}`) and Latin spelling normalization (*bigelowii* vs. *bigelovii*) when building Kestrel's model pack.
4. **Missing GPS & camera clock drift matter in real field shoots.**
   - Compare GPS timestamp vs. capture time (`>24 h` drift warning/ignore), widen search radii (`50 → 400 km` until 10,000 observations), and use national-vs-worldwide rank agreement when GPS is missing.

---

## 1. Detection & Cropping Stage (Stage 1)

### Critical Note on Apple Vision
- `VNRecognizeAnimalsRequest` on macOS/iOS **only detects domestic cats and dogs** (`VNAnimalIdentifier.cat` / `.dog`)—not wild birds, mammals, reptiles, or insects.
- Kestrel's **zero-download Tier 0** Vision pipeline instead pairs:
  - **`VNGenerateForegroundInstanceMaskRequest` (macOS 14+):** ANE-accelerated (~15–30 ms) tight pixel masks for portrait wildlife, macro insects, flowers/fungi, and subject-masked burst sharpness ranking.
  - **`VNGenerateObjectnessBasedSaliencyImageRequest`:** Secondary salient crop fallback.
  - **`VNClassifyImageRequest`:** 1,000+ coarse image-level tags (`bird`, `mammal`, `insect`, `reptile`, `dog`, `people`) for fast gating.

### Dedicated Wildlife Detectors (MegaDetector Family & SpeciesNet — *Proposed / Pending Benchmark Validation*)

> **Validation Status:** None of the detectors below have been benchmarked on Kestrel's 264-photo held-out set yet. Apple Vision's `VNGenerateForegroundInstanceMaskRequest` + `VNGenerateObjectnessBasedSaliencyImageRequest` + `VNClassifyImageRequest` is the empirically tested Stage 1 baseline.

| Detector | Backbone | Input | Params | Core ML FP16 / INT8 | Est. ANE Latency (M2 / M4) | License | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **MDv6-mit-yolov9-c** (`PytorchWildlife`) | YOLOv9-c | 640px | ~25.5M | ~51 MB / ~26 MB | ~10–15 ms / ~6–9 ms | **MIT** | Cleanest commercial license & speed/accuracy balance. |
| **MDv1000-redwood** | YOLOv5x6 | 1280px | ~140M | ~280 MB / ~140 MB | ~45–65 ms / ~25–35 ms | **MIT** (weights) / GPLv3 code | Highest recall on tiny distant birds, reptiles, and rodents; fixes sky false positives. |
| **MDv1000-cedar** | YOLOv9c | 640px | ~25.5M | ~51 MB / ~26 MB | ~10–15 ms / ~6–9 ms | **MIT** / AGPL-careful | Strong speed/accuracy alternative in MDv1000 family. |
| **MDv6-apa-rtdetr-e** | RT-DETR | 640px | ~76M | ~152 MB / ~76 MB | ~25–40 ms / ~15–22 ms | **Apache-2.0** | Permissive license; transformer decoder heavier on ANE than pure-CNN YOLO. |
| **SpeciesNet Detector** | MegaDetector v5a | 1280px | ~140M | ~280 MB / ~140 MB | ~45–65 ms / ~25–35 ms | **Apache-2.0** / MIT | Heavy for interactive burst triage. |

**Stage 1 Strategy:** Use Apple Vision (`ForegroundMask` + `ObjectnessSaliency` + `ClassifyImage`) as the validated baseline. **`MDv6-mit-yolov9-c`** and **`MDv1000-redwood`** are **proposed / pending benchmark validation** on the 264-photo set (and personal library sample) to verify recall gains on distant/small wildlife and multi-subject separation. Keep NMS in Swift/Accelerate so 100% of detector convolutions stay on the ANE.

---

## 2. Fine-Grained Species Classification Stage (Stage 2)

> **Validation Status:** Only **BioCLIP 2.5 Huge (`ViT-H/14`, 4-part FP16)** has been empirically benchmarked on Apple Silicon ANE and the 264-photo held-out set. **BioCLIP 2 (`ViT-L/14`), BioCLIP 1, and all W8A16/INT8 quantized variants** are **proposed / pending benchmark validation**.

| Model | Role | Size (FP16 / W8A16-INT8) | Est. ANE Latency (M2 / M4) | Peak RAM | Taxonomic Breadth | Core ML Difficulty | License |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **BioCLIP 1 (ViT-B/16)** *(proposed)* | Lightweight Classifier | 172 MB / 86 MB | ~12 ms / ~6 ms | ~350 MB | All life (454K taxa); lower fine-grained accuracy | **Low** (1 `.mlmodelc`) | **MIT** |
| **BioCLIP 2 (ViT-L/14)** *(proposed)* | Candidate Lighter Classifier | 608 MB / ~305 MB | ~30 ms / ~16 ms | ~900 MB | **All life (952K+ taxa)**: Birds, Mammals, Insects, Herps, Plants, Fungi | **Medium** (split 2×304 MB `.mlmodelc` + `MLComputePlan` check) | **MIT** |
| **BioCLIP 2.5 Huge (ViT-H/14)** *(empirically validated)* | **Validated Baseline (FP16, 4-part)** | **1.20 GB** (*meas.*) / ~630 MB (*W8A16 untested*) | **67.6 ms** (*meas. M2*) / ~38 ms | ~1.8 GB | **All life (952K+ taxa)**; SOTA (**93% species** w/ geo-prior) | **Medium** (4×300 MB `.mlmodelc` split) | **MIT** |
| **SpeciesNet (EfficientNetV2-M)** | Camera-Trap Classifier | 115 MB / 60 MB | ~20 ms / ~10 ms | ~400 MB | Narrow (~2.5k classes; terrestrial mammals, weak birding/herps/insects/plants) | **Low** | **Apache-2.0** |
| **iNat21 ConvNeXt-Large (`timm`)** | Closed-Set 10k | ~400 MB / ~200 MB | ~48 ms / ~26 ms | ~900 MB | Fixed 10,000 species (misses many endemics) | **Medium** | **CC-BY-NC-4.0** (No commercial use) |
| **iNat21 EVA-02-Large (`timm`)** | Closed-Set 10k | ~610 MB / ~310 MB | ~85 ms / ~45 ms | ~1.3 GB | Fixed 10,000 species (92.05% Top-1 on iNat21) | **High** (RoPE + SwiGLU at 336px) | **CC-BY-NC-4.0** (No commercial use) |

### Key Core ML / ANE Rules for BioCLIP
1. **Split large ViTs into ≤300 MB `.mlmodelc` chunks** (2 parts for ViT-L/14, 4 parts for ViT-H/14) and verify ≥95% ANE placement with `MLComputePlan`.
2. **Use static `(1, 3, 224, 224)` shapes** and stream batch-1 crops across ANE (already 2.2× faster than batched MPS GPU on M2).
3. **No on-device text encoder required:** Precompute a curated 100k-species embedding bank offline (explicitly synthesizing reptiles, amphibians, and fish missing from the published TreeOfLife bank) — ~77–154 MB in INT8/FP16.
4. **Quantization:** Validate **W8A16** (`linear_quantize_weights`) vs **FP16** on held-out wildlife photos before shipping to halve download size without losing cosine accuracy.

---

## 3. Offline Spatiotemporal Geo-Prior

> **Note:** Monthly seasonal priors (capture month as a prior feature) were **not tested** in the 29 Dec 2026 benchmark and remain **proposed / pending benchmark validation**. The benchmark tested non-seasonal regional counts with adaptive radius widening (`50 → 400 km` until 10,000 observations).

| Source | Granularity | Footprint | License | Role in Kestrel |
| --- | --- | --- | --- | --- |
| **GBIF Occurrence Cubes** (CC0 + CC-BY filtered) | H3 res 4–5 (~250–1,700 km²) × month | ~40–120 MB SQLite | **CC0 / CC-BY-4.0** | **Primary offline candidate pool & seasonal prior** |
| **SINR / `inatGeoModelTraining`** | Continuous `(lat, lon, month)` neural MLP | ~15–45 MB Core ML (<2 ms) | **MIT** (code) / CC0-CC-BY data | **Optional smooth prior** for sparse regions (Pro Pack) |
| **iNaturalist Taxonomy Archive** | Full taxonomy tree + common names | ~30 MB pruned SQLite | **CC0 / CC-BY** | Local taxonomic hierarchy & roll-up backbone |
| **SpeciesNet `geofence_base.json`** | Country / state presence (~2.5k taxa) | ~14 MB JSON (~2 MB gz) | **Apache-2.0** | Lightweight vertebrate sanity-check reference |

### Fusion Formula
Given unit-normalized multi-crop visual similarity $s_i = \frac{1}{2}(\max_c (E_c \cdot X_i) + \text{mean}_c (E_c \cdot X_i))$:

$$\text{logit}_i = \tau \cdot s_i + \alpha \cdot \log\big(P_{\text{geo}}(i \mid \text{lat}, \text{lon}, \text{month}) + \epsilon\big)$$

with calibrated $\tau \approx 50.0$, damped geo weight $\alpha \in [0.25, 0.40]$, H3 neighborhood fallback for sparse cells, a **worldwide sanity check** (`FAR_MARGIN = 0.05`) to flag vagrants/captive/garden species rather than forcing wrong local look-alikes, and **taxonomic roll-up** (`species → genus → family → order`) until cumulative confidence reaches `0.70`.

---

## 4. Optional Online Verification (Strict Opt-In, ADR-005)

- **Do NOT wrap iNaturalist's `/v1/computervision/score_image`:** It is an undocumented internal endpoint not supported for third-party apps. Use iNaturalist's public `/v1/taxa` only for optional reference links/photos.
- **Primary Online Verifier — Candidate-Grounded BYO Vision-LLM:** Pass the stripped ≤1024px animal crop + **Top-5 local BioCLIP candidates + coarsened ~10 km region + month** to the user's Keychain-stored API key (Gemini / Claude / OpenAI) to compare diagnostic field marks and return structured JSON + plain-English explanation.
  - Typical cost: **~$0.0002–$0.0005/crop** (Gemini 2.5 Flash / GPT-4.1-mini) or **~$0.004–$0.009/crop** (Claude Sonnet / GPT-4.1 / Gemini 2.5 Pro). Cached by crop hash in SQLite and applied across entire bursts in 1 click.
- **Optional Flora Specialist — BYO Pl@ntNet API:** Official commercial-allowed API with 500 free IDs/day covering 87,000+ plant species.

---

## 5. Phase 4 Model Packs

### Empirically Validated Pack — **BioCLIP 2.5 Huge (4-part FP16)**
- **Stage 1:** Apple Vision `ForegroundMask` + `ObjectnessSaliency` + `ClassifyImage` (built-in, zero download)
- **Stage 2:** **BioCLIP 2.5 Huge (`ViT-H/14`)** — 4-part split FP16 (**1.20 GB weights** + **~1.2 GB E5 cache**, proven 100% ANE at **14.8 crops/s / ~67.6 ms per crop** on M2), MIT
- **Embeddings & Prior:** All-kingdom species bank (with custom-synthesized reptiles & ray-finned fish + Latin spelling normalization) + non-seasonal regional count prior with adaptive radius widening & sparse-record genus fallback
- **Measured Performance (M2):** ~68 ms/crop (~200 ms ANE model time per 3-crop photo); **93% species / 96% genus / 98% family** on the 264-photo held-out iNaturalist test. *(First load: 14–26 s compile; cached load: 0.3 s.)*

### Proposed / Pending Benchmark Validation — **Candidate Lighter & Enhanced Packs**
All items below are **unbenchmarked proposals** that must pass the 264-photo held-out test before shipping as default or optional packs:
- **Lighter Classifier Pack (`BioCLIP 2 ViT-L/14`, FP16 2-part or W8A16/INT8):** Targets ~305–608 MB weights and ~100–120 ms/photo on M2 (3 crops), `< 1.2 GB` peak RAM.
- **Compressed Baseline (`BioCLIP 2.5 Huge` W8A16/INT8):** Targets ~630 MB weights while retaining ViT-H/14 accuracy (untested on M2 ANE).
- **Enhanced Detectors (`MDv6-mit-yolov9-c`, ~51 MB MIT; `MDv1000-redwood`, ~140–280 MB):** Proposed for tiny distant birds and camouflaged herps.
- **Seasonal / Continuous Priors (GBIF H3 × month, SINR Core ML):** Proposed to replace static regional counts once validated against the held-out benchmark.
