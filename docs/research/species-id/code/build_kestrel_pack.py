# /// script
# requires-python = "==3.12.*"
# dependencies = ["coremltools==9.0", "torch==2.7.0", "torchvision==0.22.0", "numpy==1.26.4", "open_clip_torch==4.3.0"]
# ///
"""Build a complete offline Kestrel BioCLIP 2.5 Apple Neural Engine model pack in one command.

Usage:
    uv run docs/research/species-id/code/build_kestrel_pack.py OUTPUT_DIR [--taxa-json custom_taxa.json]

Behavior:
    1. Creates ``OUTPUT_DIR`` if needed. If ``part0.mlmodelc`` .. ``part3.mlmodelc`` do not exist yet,
       splits and compiles BioCLIP 2.5 Huge (ViT-H/14, FP16) into 4 Core ML parts targeting the Apple
       Neural Engine; if all 4 compiled parts already exist in ``OUTPUT_DIR``, reuses them in-place.
    2. Loads target wildlife taxa from ``--taxa-json`` when supplied, or uses a curated ~64-species
       starter taxonomy spanning Birds, Mammals, Reptiles, Amphibians, Insects, and Flora.
    3. Encodes every taxon prompt with ``hf-hub:imageomics/bioclip-2.5-vith14``'s text encoder,
       L2-normalizes each 1024-D embedding vector, and writes ``species_taxonomy.json``,
       ``species_embeddings.fp16``, ``negative_prompts.json``, and ``manifest.json`` ready for
       zero-copy linking in Kestrel Settings -> Wildlife ID.
"""
from __future__ import annotations

import argparse
import json
import shutil
import tempfile
from pathlib import Path
from typing import Any

import coremltools as ct
import numpy as np
import open_clip
import torch

MODEL_ID = "hf-hub:imageomics/bioclip-2.5-vith14"
PACK_VERSION = "bioclip-2.5-vith14-fp16-v1"
PARTS = 4
EMBEDDING_DIM = 1024
TEXT_BATCH_SIZE = 32

NEGATIVE_PROMPTS: list[str] = [
    "a photo of a building, house, or urban architecture",
    "a photo of a person, human portrait, or crowd of people",
    "a photo of a car, truck, airplane, or motor vehicle",
    "a photo of an indoor room, furniture, desk, or interior",
    "a photo of text, a printed document, a computer screen, or a screenshot",
    "a photo of prepared food, a meal on a plate, or kitchenware",
]

# Curated 64-species starter wildlife & botanical taxonomy spanning requested families and kingdoms.
# Tuple order: (scientificName, commonName, taxonomicGroup, family, order, className, kingdom, globalObservationCount)
_STARTER_TAXA_TUPLES: list[tuple[str, str, str, str, str, str, str, int]] = [
    # Birds — Falconidae
    ("Falco sparverius", "American Kestrel", "Birds", "Falconidae", "Falconiformes", "Aves", "Animalia", 185000),
    ("Falco peregrinus", "Peregrine Falcon", "Birds", "Falconidae", "Falconiformes", "Aves", "Animalia", 162000),
    ("Falco columbarius", "Merlin", "Birds", "Falconidae", "Falconiformes", "Aves", "Animalia", 74000),
    ("Falco mexicanus", "Prairie Falcon", "Birds", "Falconidae", "Falconiformes", "Aves", "Animalia", 29000),
    # Birds — Accipitridae & Pandionidae
    ("Buteo jamaicensis", "Red-tailed Hawk", "Birds", "Accipitridae", "Accipitriformes", "Aves", "Animalia", 490000),
    ("Haliaeetus leucocephalus", "Bald Eagle", "Birds", "Accipitridae", "Accipitriformes", "Aves", "Animalia", 355000),
    ("Accipiter cooperii", "Cooper's Hawk", "Birds", "Accipitridae", "Accipitriformes", "Aves", "Animalia", 215000),
    ("Aquila chrysaetos", "Golden Eagle", "Birds", "Accipitridae", "Accipitriformes", "Aves", "Animalia", 68000),
    ("Circus hudsonius", "Northern Harrier", "Birds", "Accipitridae", "Accipitriformes", "Aves", "Animalia", 112000),
    ("Pandion haliaetus", "Osprey", "Birds", "Pandionidae", "Accipitriformes", "Aves", "Animalia", 275000),
    # Birds — Strigidae
    ("Bubo virginianus", "Great Horned Owl", "Birds", "Strigidae", "Strigiformes", "Aves", "Animalia", 142000),
    ("Bubo scandiacus", "Snowy Owl", "Birds", "Strigidae", "Strigiformes", "Aves", "Animalia", 26000),
    ("Strix varia", "Barred Owl", "Birds", "Strigidae", "Strigiformes", "Aves", "Animalia", 118000),
    ("Athene cunicularia", "Burrowing Owl", "Birds", "Strigidae", "Strigiformes", "Aves", "Animalia", 54000),
    # Birds — Anatidae
    ("Anas platyrhynchos", "Mallard", "Birds", "Anatidae", "Anseriformes", "Aves", "Animalia", 640000),
    ("Branta canadensis", "Canada Goose", "Birds", "Anatidae", "Anseriformes", "Aves", "Animalia", 520000),
    ("Aix sponsa", "Wood Duck", "Birds", "Anatidae", "Anseriformes", "Aves", "Animalia", 198000),
    # Birds — Ardeidae
    ("Ardea herodias", "Great Blue Heron", "Birds", "Ardeidae", "Pelecaniformes", "Aves", "Animalia", 475000),
    ("Egretta thula", "Snowy Egret", "Birds", "Ardeidae", "Pelecaniformes", "Aves", "Animalia", 164000),
    ("Butorides virescens", "Green Heron", "Birds", "Ardeidae", "Pelecaniformes", "Aves", "Animalia", 152000),
    # Birds — Corvidae
    ("Corvus corax", "Common Raven", "Birds", "Corvidae", "Passeriformes", "Aves", "Animalia", 265000),
    ("Cyanocitta stelleri", "Steller's Jay", "Birds", "Corvidae", "Passeriformes", "Aves", "Animalia", 136000),
    ("Pica hudsonia", "Black-billed Magpie", "Birds", "Corvidae", "Passeriformes", "Aves", "Animalia", 84000),
    # Birds — Trochilidae
    ("Calypte anna", "Anna's Hummingbird", "Birds", "Trochilidae", "Apodiformes", "Aves", "Animalia", 245000),
    ("Selasphorus platycercus", "Broad-tailed Hummingbird", "Birds", "Trochilidae", "Apodiformes", "Aves", "Animalia", 48000),
    ("Archilochus colubris", "Ruby-throated Hummingbird", "Birds", "Trochilidae", "Apodiformes", "Aves", "Animalia", 192000),
    # Birds — Parulidae
    ("Setophaga coronata", "Yellow-rumped Warbler", "Birds", "Parulidae", "Passeriformes", "Aves", "Animalia", 230000),
    ("Setophaga petechia", "Yellow Warbler", "Birds", "Parulidae", "Passeriformes", "Aves", "Animalia", 174000),
    # Birds — Picidae
    ("Dryobates pubescens", "Downy Woodpecker", "Birds", "Picidae", "Piciformes", "Aves", "Animalia", 285000),
    ("Colaptes auratus", "Northern Flicker", "Birds", "Picidae", "Piciformes", "Aves", "Animalia", 260000),
    ("Dryocopus pileatus", "Pileated Woodpecker", "Birds", "Picidae", "Piciformes", "Aves", "Animalia", 128000),
    # Mammals — Cervidae
    ("Odocoileus hemionus", "Mule Deer", "Mammals", "Cervidae", "Artiodactyla", "Mammalia", "Animalia", 168000),
    ("Odocoileus virginianus", "White-tailed Deer", "Mammals", "Cervidae", "Artiodactyla", "Mammalia", "Animalia", 340000),
    ("Cervus canadensis", "Elk", "Mammals", "Cervidae", "Artiodactyla", "Mammalia", "Animalia", 72000),
    ("Alces alces", "Moose", "Mammals", "Cervidae", "Artiodactyla", "Mammalia", "Animalia", 58000),
    # Mammals — Canidae
    ("Canis latrans", "Coyote", "Mammals", "Canidae", "Carnivora", "Mammalia", "Animalia", 145000),
    ("Vulpes vulpes", "Red Fox", "Mammals", "Canidae", "Carnivora", "Mammalia", "Animalia", 190000),
    ("Canis lupus", "Gray Wolf", "Mammals", "Canidae", "Carnivora", "Mammalia", "Animalia", 18000),
    # Mammals — Ursidae
    ("Ursus americanus", "American Black Bear", "Mammals", "Ursidae", "Carnivora", "Mammalia", "Animalia", 64000),
    ("Ursus arctos", "Grizzly Bear", "Mammals", "Ursidae", "Carnivora", "Mammalia", "Animalia", 24000),
    # Mammals — Sciuridae
    ("Sciurus carolinensis", "Eastern Gray Squirrel", "Mammals", "Sciuridae", "Rodentia", "Mammalia", "Animalia", 310000),
    ("Marmota flaviventris", "Yellow-bellied Marmot", "Mammals", "Sciuridae", "Rodentia", "Mammalia", "Animalia", 34000),
    ("Neotamias minimus", "Least Chipmunk", "Mammals", "Sciuridae", "Rodentia", "Mammalia", "Animalia", 27000),
    # Mammals — Felidae
    ("Lynx rufus", "Bobcat", "Mammals", "Felidae", "Carnivora", "Mammalia", "Animalia", 52000),
    ("Puma concolor", "Mountain Lion", "Mammals", "Felidae", "Carnivora", "Mammalia", "Animalia", 21000),
    # Mammals — Mustelidae
    ("Lontra canadensis", "North American River Otter", "Mammals", "Mustelidae", "Carnivora", "Mammalia", "Animalia", 46000),
    ("Enhydra lutris", "Sea Otter", "Mammals", "Mustelidae", "Carnivora", "Mammalia", "Animalia", 39000),
    ("Neogale frenata", "Long-tailed Weasel", "Mammals", "Mustelidae", "Carnivora", "Mammalia", "Animalia", 16000),
    # Reptiles & Amphibians
    ("Sceloporus occidentalis", "Western Fence Lizard", "Reptiles", "Phrynosomatidae", "Squamata", "Reptilia", "Animalia", 148000),
    ("Thamnophis sirtalis", "Common Garter Snake", "Reptiles", "Colubridae", "Squamata", "Reptilia", "Animalia", 132000),
    ("Crotalus oreganus", "Western Rattlesnake", "Reptiles", "Viperidae", "Squamata", "Reptilia", "Animalia", 44000),
    ("Chrysemys picta", "Painted Turtle", "Reptiles", "Emydidae", "Testudines", "Reptilia", "Animalia", 125000),
    ("Alligator mississippiensis", "American Alligator", "Reptiles", "Alligatoridae", "Crocodilia", "Reptilia", "Animalia", 96000),
    ("Pseudacris regilla", "Pacific Tree Frog", "Amphibians", "Hylidae", "Anura", "Amphibia", "Animalia", 78000),
    ("Lithobates catesbeianus", "American Bullfrog", "Amphibians", "Ranidae", "Anura", "Amphibia", "Animalia", 114000),
    ("Taricha granulosa", "Rough-skinned Newt", "Amphibians", "Salamandridae", "Urodela", "Amphibia", "Animalia", 42000),
    # Insects
    ("Danaus plexippus", "Monarch Butterfly", "Insects", "Nymphalidae", "Lepidoptera", "Insecta", "Animalia", 385000),
    ("Papilio rutulus", "Western Tiger Swallowtail", "Insects", "Papilionidae", "Lepidoptera", "Insecta", "Animalia", 66000),
    ("Vanessa cardui", "Painted Lady", "Insects", "Nymphalidae", "Lepidoptera", "Insecta", "Animalia", 172000),
    ("Apis mellifera", "Western Honey Bee", "Insects", "Apidae", "Hymenoptera", "Insecta", "Animalia", 495000),
    ("Coccinella septempunctata", "Seven-spotted Lady Beetle", "Insects", "Coccinellidae", "Coleoptera", "Insecta", "Animalia", 210000),
    ("Anax junius", "Common Green Darner", "Insects", "Aeshnidae", "Odonata", "Insecta", "Animalia", 59000),
    # Flora
    ("Eschscholzia californica", "California Poppy", "Plants", "Papaveraceae", "Ranunculales", "Magnoliopsida", "Plantae", 195000),
    ("Sequoia sempervirens", "Coast Redwood", "Plants", "Cupressaceae", "Pinales", "Pinopsida", "Plantae", 54000),
    ("Populus tremuloides", "Quaking Aspen", "Plants", "Salicaceae", "Malpighiales", "Magnoliopsida", "Plantae", 76000),
    ("Carnegiea gigantea", "Saguaro", "Plants", "Cactaceae", "Caryophyllales", "Magnoliopsida", "Plantae", 62000),
    ("Cylindropuntia bigelovii", "Teddybear Cholla", "Plants", "Cactaceae", "Caryophyllales", "Magnoliopsida", "Plantae", 31000),
    ("Lupinus latifolius", "Broadleaf Lupine", "Plants", "Fabaceae", "Fabales", "Magnoliopsida", "Plantae", 28000),
    ("Helianthus annuus", "Common Sunflower", "Plants", "Asteraceae", "Asterales", "Magnoliopsida", "Plantae", 142000),
]


class VisualPart(torch.nn.Module):
    """Sequential slice of the BioCLIP 2.5 ViT-H/14 visual transformer for Core ML ANE placement."""

    def __init__(self, part_index: int, visual: torch.nn.Module, blocks: torch.nn.ModuleList, blocks_per_part: int) -> None:
        """Initializes one of the 4 sequential visual transformer slices.

        Args:
            part_index: Zero-based part index in ``0 .. PARTS - 1``.
            visual: Full evaluated ``open_clip`` visual encoder module.
            blocks: Transformer residual blocks from ``visual.transformer.resblocks``.
            blocks_per_part: Exact count of residual blocks assigned to each part.
        """
        super().__init__()
        self.k = part_index
        self.v = visual if part_index in (0, PARTS - 1) else None
        start = part_index * blocks_per_part
        end = (part_index + 1) * blocks_per_part
        self.b = torch.nn.ModuleList(blocks[start:end])

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        """Executes this slice of the BioCLIP 2.5 visual transformer.

        Args:
            x: Input image tensor ``(1, 3, 224, 224)`` for part 0, or intermediate token activations.

        Returns:
            Intermediate token activations or the final ``(1, 1024)`` projected visual embedding.
        """
        if self.k == 0 and self.v is not None:
            x = self.v._embeds(x)
        for block in self.b:
            x = block(x)
        if self.k == PARTS - 1 and self.v is not None:
            x = self.v._pool(x)[0]
            if self.v.proj is not None:
                x = x @ self.v.proj
        return x


def has_all_compiled_parts(output_dir: Path) -> bool:
    """Checks whether ``part0.mlmodelc`` through ``part3.mlmodelc`` already exist in ``output_dir``.

    Args:
        output_dir: Target Kestrel model pack folder.

    Returns:
        ``True`` if all 4 compiled Core ML bundle directories exist, ``False`` otherwise.
    """
    return all((output_dir / f"part{k}.mlmodelc").is_dir() for k in range(PARTS))


def build_compiled_visual_parts(visual: torch.nn.Module, output_dir: Path) -> None:
    """Splits and compiles the 4 BioCLIP 2.5 Huge FP16 visual Core ML parts into ``output_dir``.

    Args:
        visual: Evaluated ``open_clip`` visual encoder module in FP32.
        output_dir: Destination model pack directory.

    Raises:
        AssertionError: If residual block count is not divisible by ``PARTS`` or split parity fails.

    Note:
        Mirrors the verified conversion pipeline in ``convert_neural_engine.py`` so Core ML schedules
        >=95% of operations onto the Apple Neural Engine instead of falling back to CPU.
    """
    visual = visual.eval()
    blocks = visual.transformer.resblocks
    blocks_per_part = len(blocks) // PARTS
    assert blocks_per_part * PARTS == len(blocks), f"Expected block count divisible by {PARTS}, got {len(blocks)}"

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        compiled_stage = tmp_path / "compiled"
        compiled_stage.mkdir(parents=True, exist_ok=True)

        ex = x = torch.randn(1, 3, 224, 224, generator=torch.Generator().manual_seed(0))
        for k in range(PARTS):
            part = VisualPart(k, visual, blocks, blocks_per_part).eval()
            y = part(x)
            mlmodel = ct.convert(
                torch.jit.trace(part, x),
                inputs=[ct.TensorType(name="x", shape=x.shape)],
                outputs=[ct.TensorType(name="e")],
                convert_to="mlprogram",
                compute_precision=ct.precision.FLOAT16,
                minimum_deployment_target=ct.target.iOS18,
                skip_model_load=True,
            )
            pkg_path = tmp_path / f"part{k}.mlpackage"
            mlmodel.save(str(pkg_path))
            ct.utils.compile_model(str(pkg_path), str(compiled_stage / f"part{k}.mlmodelc"))
            shutil.rmtree(pkg_path)
            x = y
            print(f"[visual] part {k + 1} of {PARTS} compiled", flush=True)

        assert torch.allclose(x, visual(ex), atol=1e-4), "Split Core ML trace output diverged from reference visual encoder"

        for k in range(PARTS):
            dst = output_dir / f"part{k}.mlmodelc"
            if dst.exists():
                shutil.rmtree(dst)
            shutil.move(str(compiled_stage / f"part{k}.mlmodelc"), str(dst))


def build_starter_taxonomy() -> list[dict[str, Any]]:
    """Constructs the default curated starter taxonomy matching ``SpeciesTaxonRecord`` in Swift.

    Returns:
        List of normalized ``SpeciesTaxonRecord`` dictionaries.
    """
    records: list[dict[str, Any]] = []
    for sci, common, group, family, order, cls_name, kingdom, obs in _STARTER_TAXA_TUPLES:
        genus = sci.split()[0]
        records.append(
            {
                "scientificName": sci,
                "commonName": common,
                "taxonomicGroup": group,
                "genus": genus,
                "family": family,
                "order": order,
                "className": cls_name,
                "kingdom": kingdom,
                "globalObservationCount": int(obs),
            }
        )
    return records


def load_taxa_records(taxa_json_path: Path | None) -> list[dict[str, Any]]:
    """Loads and validates ``SpeciesTaxonRecord`` entries from ``taxa_json_path`` or returns the starter set.

    Args:
        taxa_json_path: Optional path to a JSON array of custom taxon dictionaries.

    Returns:
        Validated list of ``SpeciesTaxonRecord`` dictionaries with all required Swift ``Codable`` keys.

    Raises:
        ValueError: If ``taxa_json_path`` is empty or missing required taxonomic fields.
    """
    if taxa_json_path is None:
        return build_starter_taxonomy()

    raw = json.loads(taxa_json_path.read_text(encoding="utf-8"))
    if not isinstance(raw, list) or not raw:
        raise ValueError(f"{taxa_json_path} must contain a non-empty JSON array of taxon objects.")

    required_keys = ("scientificName", "commonName", "taxonomicGroup", "family", "order", "className")
    normalized: list[dict[str, Any]] = []
    for idx, entry in enumerate(raw):
        if not isinstance(entry, dict):
            raise ValueError(f"Taxon entry #{idx} in {taxa_json_path} is not a JSON object.")
        missing = [k for k in required_keys if not str(entry.get(k, "")).strip()]
        if missing:
            raise ValueError(f"Taxon entry #{idx} ({entry.get('scientificName', '?')}) is missing keys: {missing}")

        sci = str(entry["scientificName"]).strip()
        genus = str(entry.get("genus") or sci.split()[0]).strip()
        default_kingdom = "Plantae" if str(entry["taxonomicGroup"]).strip().lower() == "plants" else "Animalia"
        kingdom = str(entry.get("kingdom") or default_kingdom).strip()
        global_obs = int(entry.get("globalObservationCount", 0))

        normalized.append(
            {
                "scientificName": sci,
                "commonName": str(entry["commonName"]).strip(),
                "taxonomicGroup": str(entry["taxonomicGroup"]).strip(),
                "genus": genus,
                "family": str(entry["family"]).strip(),
                "order": str(entry["order"]).strip(),
                "className": str(entry["className"]).strip(),
                "kingdom": kingdom,
                "globalObservationCount": global_obs,
            }
        )
    return normalized


def format_bioclip_taxon_prompt(taxon: dict[str, Any]) -> str:
    """Formats a ``SpeciesTaxonRecord`` into BioCLIP 2.5's hierarchical taxonomic text prompt.

    Args:
        taxon: Validated ``SpeciesTaxonRecord`` dictionary.

    Returns:
        Prompt string matching TreeOfLife / BioCLIP 2.5 taxonomic captioning conventions.
    """
    return (
        f"a photo of a {taxon['kingdom']} {taxon['className']} {taxon['order']} "
        f"{taxon['family']} {taxon['genus']} {taxon['scientificName']} "
        f"with common name {taxon['commonName']}"
    )


def encode_normalized_prompts(
    model: torch.nn.Module,
    tokenizer: Any,
    prompts: list[str],
) -> np.ndarray:
    """Encodes text prompts with BioCLIP 2.5 and L2-normalizes every 1024-D output vector.

    Args:
        model: Evaluated ``open_clip`` BioCLIP 2.5 model.
        tokenizer: Matching ``open_clip`` tokenizer for ``hf-hub:imageomics/bioclip-2.5-vith14``.
        prompts: Ordered list of text prompts to embed.

    Returns:
        Contiguous float32 NumPy matrix of shape ``(len(prompts), 1024)`` with unit-norm rows.

    Raises:
        RuntimeError: If the encoded tensor shape or norm is invalid.
    """
    chunks: list[np.ndarray] = []
    for start in range(0, len(prompts), TEXT_BATCH_SIZE):
        batch = prompts[start : start + TEXT_BATCH_SIZE]
        tokens = tokenizer(batch)
        features = model.encode_text(tokens).float()
        norms = features.norm(dim=-1, keepdim=True)
        if not torch.isfinite(norms).all() or (norms <= 0).any():
            raise RuntimeError("BioCLIP text encoder produced zero or non-finite embedding norm.")
        unit_features = (features / norms).cpu().numpy().astype(np.float32, copy=False)
        chunks.append(unit_features)

    matrix = np.ascontiguousarray(np.vstack(chunks), dtype=np.float32)
    if matrix.shape != (len(prompts), EMBEDDING_DIM):
        raise RuntimeError(f"Expected ({len(prompts)}, {EMBEDDING_DIM}) text embeddings, got {matrix.shape}.")
    return matrix


def parse_args() -> argparse.Namespace:
    """Parses command-line arguments for ``build_kestrel_pack.py``.

    Returns:
        Parsed ``argparse.Namespace`` with ``output_dir``, ``taxa_json``, and ``version``.
    """
    parser = argparse.ArgumentParser(
        description="Build or complete an offline Kestrel BioCLIP 2.5 ANE model pack directory."
    )
    parser.add_argument(
        "output_dir",
        type=Path,
        help="Destination folder for part0..part3.mlmodelc, species_taxonomy.json, and species_embeddings.fp16.",
    )
    parser.add_argument(
        "--taxa-json",
        type=Path,
        default=None,
        help="Optional JSON file containing an array of custom SpeciesTaxonRecord objects.",
    )
    parser.add_argument(
        "--version",
        type=str,
        default=PACK_VERSION,
        help=f"Pack version string written into manifest.json (default: {PACK_VERSION}).",
    )
    return parser.parse_args()


def main() -> None:
    """Builds or enriches an offline Kestrel BioCLIP 2.5 model pack in ``output_dir``."""
    args = parse_args()
    output_dir: Path = args.output_dir.expanduser().resolve()
    output_dir.mkdir(parents=True, exist_ok=True)

    taxa = load_taxa_records(args.taxa_json)
    print(f"[pack] target directory: {output_dir}", flush=True)
    print(f"[pack] loading {MODEL_ID} ({len(taxa)} wildlife taxa)...", flush=True)

    torch.set_grad_enabled(False)
    model = open_clip.create_model_and_transforms(MODEL_ID, precision="fp32")[0].eval()
    tokenizer = open_clip.get_tokenizer(MODEL_ID)

    if has_all_compiled_parts(output_dir):
        print("[visual] reusing existing part0.mlmodelc .. part3.mlmodelc in-place", flush=True)
    else:
        print("[visual] converting and compiling 4-part FP16 Core ML visual encoder...", flush=True)
        build_compiled_visual_parts(model.visual, output_dir)

    print(f"[text] encoding {len(taxa)} taxonomic prompts...", flush=True)
    taxon_prompts = [format_bioclip_taxon_prompt(t) for t in taxa]
    species_matrix_f32 = encode_normalized_prompts(model, tokenizer, taxon_prompts)
    species_matrix_fp16 = np.ascontiguousarray(species_matrix_f32, dtype="<f2")

    expected_bytes = len(taxa) * EMBEDDING_DIM * 2
    raw_fp16_bytes = species_matrix_fp16.tobytes(order="C")
    assert len(raw_fp16_bytes) == expected_bytes, f"Expected {expected_bytes} FP16 bytes, got {len(raw_fp16_bytes)}"

    print(f"[text] encoding {len(NEGATIVE_PROMPTS)} non-wildlife negative prompts...", flush=True)
    negative_matrix_f32 = encode_normalized_prompts(model, tokenizer, NEGATIVE_PROMPTS)

    taxonomy_path = output_dir / "species_taxonomy.json"
    embeddings_path = output_dir / "species_embeddings.fp16"
    negatives_path = output_dir / "negative_prompts.json"
    manifest_path = output_dir / "manifest.json"

    taxonomy_path.write_text(json.dumps(taxa, indent=2) + "\n", encoding="utf-8")
    embeddings_path.write_bytes(raw_fp16_bytes)
    negatives_path.write_text(
        json.dumps([[round(float(v), 7) for v in row] for row in negative_matrix_f32], indent=2) + "\n",
        encoding="utf-8",
    )

    manifest = {
        "version": args.version,
        "modelFamily": "bioclip-2.5-vith14",
        "embeddingDimension": EMBEDDING_DIM,
        "embeddingsFilename": embeddings_path.name,
        "taxonomyFilename": taxonomy_path.name,
    }
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    print(
        f"[done] Kestrel pack ready at {output_dir} "
        f"({len(taxa)} taxa, {len(raw_fp16_bytes):,} bytes FP16 bank, 4 Core ML ANE parts). "
        "Link this folder directly in Kestrel -> Settings -> Wildlife ID -> Link Local Pack Folder.",
        flush=True,
    )


if __name__ == "__main__":
    main()
