# Kestrel — Wildlife Species Identification & Apple Silicon Core ML Research

This document evaluates detection, fine-grained species classification, offline spatiotemporal geo-priors, and optional online verification options for **Kestrel** on Apple Silicon (Core ML / Apple Neural Engine), with inspector presentation and privacy opt-in controls aligned to [Apple's Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines).

It complements the empirical M2 Neural Engine benchmark charts and 4-part Core ML split conversion scripts in [`docs/research/species-id/README.md`](research/species-id/README.md), focusing on model-family trade-offs, licensing, offline geo-priors, and online verification options for shipping inside Kestrel.

---

## 0. Proven Apple Silicon ANE Findings (Hard Requirements for Phase 4)

1. **BioCLIP 2.5 ViT-H/14 (`imageomics/bioclip-2.5-vith14`) runs 100% on the M2 ANE — if split.**
   - As a single ~1.2 GB FP16 `.mlmodelc`, Core ML silently falls back to CPU (~5.5 crops/s).
   - Splitting the 32 transformer blocks into **4 sequential ~300 MB `.mlmodelc` parts** (`convert_to="mlprogram"`, `FLOAT16`, `minimum_deployment_target=iOS18`) places **100% of 745 ops on the ANE** (verified via `MLComputePlan`), hitting **14.8 crops/s (~67.6 ms/crop)** vs. 6.7 crops/s on MPS FP16 GPU (**2.2× faster**) with mean cosine similarity `0.99955` and 1,738/1,744 identical classifications.
   - FP16 matched FP32 on 120/120 tested photos (max confidence delta `0.3%`, half the RAM); `bfloat16` was ~1.8× slower on M2 MPS (`3.8` vs. `6.7` crops/s) and should be avoided.
2. **Calibrated open-vocabulary classification + taxonomic roll-up works well in practice.**
   - On 264 post-cutoff research-grade iNaturalist photos across 6 regions, `BioCLIP 2.5 + regional counts + taxonomic roll-up` hit **93% species, 96% genus, 98% family** top-1 accuracy (and **99% accuracy** at ≥90% reported confidence).
   - Multi-crop aggregation `(S.max(0) + S.mean(0)) / 2` across whole/center/foreground-mask/salient crops, negative-prompt gating (`NEG`), and a **worldwide sanity check** (`FAR_MARGIN = 0.05`) effectively reject non-wildlife and flag captive/zoo/vagrant outliers.
3. **TreeOfLife published text embeddings have taxonomic gaps.**
   - The official `txt_emb_bioclip-2.5-vith14` bank (~1.5 GB FP16) omits reptiles and most fish, requiring custom text-encoder synthesis for missing taxa when building Kestrel's model pack.
4. **Missing GPS & camera clock drift matter in real field shoots.**
   - Camera clock-offset recovery + nearby-anchor location propagation should be built into Kestrel's ingest metadata pipeline for GPS-less camera bodies.

---

## 1. Detection & Cropping Stage (Stage 1)

### Critical Note on Apple Vision
- `VNRecognizeAnimalsRequest` on macOS/iOS **only detects domestic cats and dogs** (`VNAnimalIdentifier.cat` / `.dog`)—not wild birds, mammals, reptiles, or insects.
- Kestrel's **zero-download Tier 0** Vision pipeline instead pairs:
  - **`VNGenerateForegroundInstanceMaskRequest` (macOS 14+):** ANE-accelerated (~15–30 ms) tight pixel masks for portrait wildlife, macro insects, flowers/fungi, and subject-masked burst sharpness ranking.
  - **`VNGenerateObjectnessBasedSaliencyImageRequest`:** Secondary salient crop fallback.
  - **`VNClassifyImageRequest`:** 1,000+ coarse image-level tags (`bird`, `mammal`, `insect`, `reptile`, `dog`, `people`) for fast gating.

### Dedicated Wildlife Detectors (MegaDetector Family & SpeciesNet)

| Detector | Backbone | Input | Params | Core ML FP16 / INT8 | Est. ANE Latency (M2 / M4) | License | Notes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **MDv6-mit-yolov9-c** (`PytorchWildlife`) | YOLOv9-c | 640px | ~25.5M | ~51 MB / ~26 MB | ~10–15 ms / ~6–9 ms | **MIT** | Cleanest commercial license & speed/accuracy balance. |
| **MDv1000-redwood** | YOLOv5x6 | 1280px | ~140M | ~280 MB / ~140 MB | ~45–65 ms / ~25–35 ms | **MIT** (weights) / GPLv3 code | Highest recall on tiny distant birds, reptiles, and rodents; fixes sky false positives. |
| **MDv1000-cedar** | YOLOv9c | 640px | ~25.5M | ~51 MB / ~26 MB | ~10–15 ms / ~6–9 ms | **MIT** / AGPL-careful | Strong speed/accuracy alternative in MDv1000 family. |
| **MDv6-apa-rtdetr-e** | RT-DETR | 640px | ~76M | ~152 MB / ~76 MB | ~25–40 ms / ~15–22 ms | **Apache-2.0** | Permissive license; transformer decoder heavier on ANE than pure-CNN YOLO. |
| **SpeciesNet Detector** | MegaDetector v5a | 1280px | ~140M | ~280 MB / ~140 MB | ~45–65 ms / ~25–35 ms | **Apache-2.0** / MIT | Heavy for interactive burst triage. |

**Stage 1 Strategy:** Run Apple Vision (`ForegroundMask` + `ClassifyImage`) by default, and add **`MDv6-mit-yolov9-c`** (Default Pack) or **`MDv1000-redwood`** (Pro Pack) to catch distant/small birds, mammals, and reptiles and separate multiple animals in one frame. Keep NMS in Swift/Accelerate so 100% of detector convolutions stay on the ANE.

---

## 2. Fine-Grained Species Classification Stage (Stage 2)

| Model | Role | Size (FP16 / W8A16-INT8) | Est. ANE Latency (M2 / M4) | Peak RAM | Taxonomic Breadth | Core ML Difficulty | License |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **BioCLIP 1 (ViT-B/16)** | Lightweight Classifier | 172 MB / 86 MB | ~12 ms / ~6 ms | ~350 MB | All life (454K taxa); lower fine-grained accuracy | **Low** (1 `.mlmodelc`) | **MIT** |
| **BioCLIP 2 (ViT-L/14)** | Balanced Classifier | 608 MB / ~305 MB | ~30 ms / ~16 ms | ~900 MB | **All life (952K+ taxa)**: Birds, Mammals, Insects, Herps, Plants, Fungi | **Medium** (split 2×304 MB `.mlmodelc` + `MLComputePlan` check) | **MIT** |
| **BioCLIP 2.5 Huge (ViT-H/14)** | Pro Classifier | **1.20 GB** (*meas.*) / ~630 MB | **67.6 ms** (*meas. M2*) / ~38 ms | ~1.8 GB | **All life (952K+ taxa)**; SOTA (**93% species** w/ geo-prior) | **Medium** (4×300 MB `.mlmodelc` split) | **MIT** |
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

## 5. Recommended Phase 4 Model Packs

### Default Pack — **Kestrel Wildlife Standard (~450–500 MB)**
- **Stage 1:** `MDv6-mit-yolov9-c` (640px, FP16, ~51 MB, MIT) + Apple Vision `ForegroundMask` & `ClassifyImage`
- **Stage 2:** **BioCLIP 2 (`ViT-L/14`)** — W8A16 (~305 MB) or 2-part split FP16 (~608 MB), MIT
- **Embeddings & Prior:** ~80k–100k all-kingdom species bank (including reptiles/amphibians/fish) + GBIF H3 seasonal SQLite + taxonomy DB
- **Target Performance:** ~100–120 ms/photo on M2 (3 crops), ~50–65 ms on M4, `< 1.2 GB` peak RAM.

### Optional Upgrade — **Kestrel Wildlife Pro (~1.5 GB)**
- **Stage 1:** `MDv1000-redwood` (1280px, ~140–280 MB) for tiny distant birds & camouflaged herps
- **Stage 2:** **BioCLIP 2.5 Huge (`ViT-H/14`)** — 4-part split FP16 (1.20 GB, proven 100% ANE at 14.8 crops/s on M2) or validated W8A16 (~630 MB), MIT
- **Embeddings & Prior:** 150k–250k species bank + GBIF H3 + optional SINR continuous Core ML geo-prior
- **Target Performance:** ~250 ms/photo on M2, ~130 ms on M4, ~2.0 GB peak RAM; proven 93% species / 96% genus / 98% family accuracy.
