# Species ID findings: BioCLIP 2.5 on Apple Silicon

Measured on 29 December 2026, on an M2 laptop with 24 GB of memory. The test bed was a Python prototype, not Kestrel itself.
It covered one personal library of 1,747 photos (RAW, HEIC and JPEG) and 264 verified iNaturalist photos.
Only totals are published here. The photos, places and sightings are private.

**Read this before working on Phase 4 (species ID) or ADR-004.** Raw numbers are in [`results.json`](results.json).

## What to do

1. **Use BioCLIP 2.5 Huge at FP16 on the Neural Engine.** It ran at 14.8 crops/s (about 68 ms each), 2.2 times the GPU's speed.
2. **Split the image encoder into 4 Core ML models.** As one 1.2 GB model it ran entirely on the CPU, with no error or warning.
3. **Check where Core ML will run it.** Setting `.cpuAndNeuralEngine` does not guarantee the Neural Engine. Read `MLComputePlan` at load and fall back to the GPU if needed.
4. **Compare against a local species list.** Fall back to genus or family below about 70% confidence.
5. **Never treat high confidence as proof.** All 4 likely errors found in the library sample scored 97–98%.

## Effect on Kestrel's current plans

| Current doc | Finding |
| --- | --- |
| ADR-004: models are 150–600 MB | This encoder is **1.2 GB at FP16**, in 4 parts of about 300 MB. macOS also keeps a compiled cache that can be as large again. |
| Architecture §7: under 50 ms inference | Measured **about 68 ms per crop** at FP16. INT8 was not tested. |
| Roadmap Phase 4: under 150 ms per cropped subject | **Met** for one crop. The prototype averages 3 crops per photo, so about 200 ms per photo. |
| Architecture §7: geo-prior re-ranks the results | Supported, with two traps: see [Location](#location). |
| Architecture §7: MegaDetector as an optional detector | Not tested. Apple Vision's foreground mask and saliency were used instead. |

## Speed and precision

409 crops from 120 photos. "Same answer" compares the final identification with FP32.

| Option | Crops/s | Weights | Same answer |
| --- | ---: | ---: | ---: |
| **Neural Engine, Core ML FP16, 4 parts** | **14.8** | 1.2 GB | 119 of 120 |
| GPU, PyTorch FP16 | 6.7 | 1.3 GB | 120 of 120 |
| GPU, Core ML FP16 | 6.1 | 1.2 GB | not compared |
| GPU, PyTorch FP32 | 5.9 | 2.5 GB | reference |
| CPU, Core ML FP16 | 5.5 | 1.2 GB | not compared |
| GPU, PyTorch bfloat16 | 3.8 | 1.3 GB | 120 of 120 |

GPU runs in PyTorch used batches of 16. Core ML runs took one crop at a time.

![Speed by chip](charts/speed-by-chip.png)

- **Whole library:** the image stage took 6.9 minutes on the Neural Engine and 15.4 on the GPU. That includes decoding, Apple Vision and thumbnails, so the gain is about the same as for the model alone.
- **Agreement:** 1,738 of 1,744 photos gave the same result on both. The 6 that changed were borderline: 3 dropped from species to genus or family, and 3 crossed the line between kept and skipped.
- **Batching barely helps on the GPU:** 5.7 crops/s one at a time, 6.7 in batches of 32.
- **First load is slow:** 14–26 s while macOS compiles the model. A later load took 0.3 s.

![Time for the whole library](charts/library-time.png)

In this chart, only the Neural Engine's photo step was measured. Its other two steps are taken from the GPU run.

## Accuracy

**Verified test:** 264 research-grade iNaturalist photos, uploaded after the model's release.

| Measure | Right |
| --- | ---: |
| Top guess, species | 246 of 264 (93%) |
| Top guess, genus | 254 of 264 (96%) |
| Top guess, family | 259 of 264 (98%) |
| Named to species at 90% confidence or more | 184 of 185 |
| Named to species at 70–89% | 37 of 40 |

![Accuracy by group](charts/accuracy-by-group.png)

This probably flatters the method. iNaturalist photos are well framed, 35 of the true species were added to the local lists by hand, and the confidence settings were chosen on these same photos.

**Random sample from the personal library:** of 94 named photos, 63 were confirmed, 27 were plausible but not confirmable, and 4 looked wrong. An AI model (Claude) judged them, not a field expert, and it saw the answers first. Treat this as a rough estimate.

## Method that worked

1. **Crop.** Take the whole photo, the centre square and up to 4 subject boxes from `VNGenerateForegroundInstanceMaskRequest` and objectness saliency.
2. **Embed** each crop at 224×224.
3. **Score** each species as the average of its best crop and its mean crop, so one good crop can carry a small subject.
4. **Turn scores into confidence:** `softmax(50 × cosine + 0.3 × ln(1 + local observations))`. The model's own scale of about 98 was overconfident.
5. **Roll up.** Name the species at 70% or more. Otherwise add up the probabilities by genus, family, order and class, and use the first that reaches 70%.
6. **Skip non-wildlife** by comparing with prompts such as "a building" or "a person", combined with Apple Vision's labels.

## Traps

### Core ML
- **Silent CPU fallback.** The one-piece model ran at 5.6 crops/s with "Neural Engine" selected, which looked plausible. The compute plan showed all 745 operations on the CPU. Model size is the likely cause, but only 1 and 4 parts were tried.
- **Tool versions.** Conversion worked with coremltools 9.0, PyTorch 2.7.0 and NumPy 1.26.4 on Python 3.12. It failed with a newer NumPy.
- **Disk use.** Compiled copies build up in `~/Library/Caches/<app id>/com.apple.e5rt.e5bundlecache`. Testing several versions used more than 6 GB.

### Model and species names
- **Missing groups.** The published TreeOfLife text embeddings (794,878 taxa) lack all reptiles and most ray-finned fish. Generate those with the text encoder, using `a photo of a {kingdom … genus species} with common name {name}`.
- **Spelling variants.** The published set and iNaturalist spell some names differently, such as *bigelowii* and *bigelovii*. An exact match quietly loses the species.
- **Known blind spot.** The model called 20 of 20 verified teddybear chollas (*Cylindropuntia bigelovii*) Mason Valley cholla (*C. fosbergii*). The prototype gives only the genus here. Other pairs like this probably exist.
- **Dogs** were often called gray wolf. Apple Vision's `dog` label fixes this.

### Location
- **A sparse local list forces wrong answers.** A lime or lemon was named pomelo at 97%, because pomelo was the only citrus recorded nearby. If a species has 3 or fewer local records and the worldwide guess differs, give only the genus.
- **Widen the search until there is enough data.** The prototype grows from 50 to 400 km until it finds 10,000 observations.
- **Without GPS,** compare a national and a worldwide list, and report only the level where they agree.
- **Camera GPS can be stale.** Cameras can write an old fix into new photos. Check the GPS time against the capture time.
- **Captive animals and garden plants** can pass as wild. iNaturalist's captive records catch only some of them.

## Not tested

- INT8 or other compression, power use, and any Mac other than this M2.
- Swift. The loader here calls the same Core ML classes from Python.
- Part counts other than 1 and 4, and smaller models such as BioCLIP 2.
- Using the capture month as a prior.

## Code

- [`code/convert_neural_engine.py`](code/convert_neural_engine.py) builds the 4 parts: `uv run convert_neural_engine.py OUTPUT_DIR`. It takes about a minute once the packages and model weights are downloaded.
- [`code/neural_engine.py`](code/neural_engine.py) loads them, checks the compute plan and runs crops.

More charts: [time per photo by file type](charts/time-per-photo.png), [confidence calibration](charts/confidence-calibration.png).

Model: [imageomics/bioclip-2.5-vith14](https://huggingface.co/imageomics/bioclip-2.5-vith14), MIT licence. Weights are not included here.
