#!/usr/bin/env bash
set -euo pipefail

# Packages a pre-compiled BioCLIP 2.5 4-part Core ML model pack into GitHub Release assets
# with clean zip archives (zero __MACOSX junk), manifest.json with download URLs + SHA-256
# digests + byte sizes, and a SHA256SUMS file covering every asset including manifest.json.
#
# Usage:
#   ./scripts/package-model-release.sh [--model-pack-dir <path>] [--output-dir <path>] [--tag <release-tag>] [--repo <owner/repo>] [--publish]
#
# Optional environment variables:
#   KESTREL_MODEL_PACK_DIR       Source model pack directory (default: dist/model-pack)
#   KESTREL_MODEL_RELEASE_TAG    GitHub Release tag (default: models-bioclip25-v1)
#   KESTREL_GITHUB_REPO          GitHub repository owner/repo (default: nekrutnikolai/kestrel)

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODEL_PACK_DIR="${KESTREL_MODEL_PACK_DIR:-${ROOT_DIR}/dist/model-pack}"
OUTPUT_DIR="${ROOT_DIR}/dist/model-release"
RELEASE_TAG="${KESTREL_MODEL_RELEASE_TAG:-models-bioclip25-v1}"
GITHUB_REPO="${KESTREL_GITHUB_REPO:-nekrutnikolai/kestrel}"
PUBLISH=0

usage() {
  cat <<USAGE
Usage: ./scripts/package-model-release.sh [options]

Options:
  --model-pack-dir <path>   Source model pack directory (default: ${MODEL_PACK_DIR})
  --output-dir <path>       Output directory for release assets (default: ${OUTPUT_DIR})
  --tag <release-tag>       GitHub Release tag (default: ${RELEASE_TAG})
  --repo <owner/repo>       GitHub repository (default: ${GITHUB_REPO})
  --publish                 Create and upload the GitHub Release via 'gh'
  -h, --help                Show this help message
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --model-pack-dir)
      if [[ $# -lt 2 ]]; then
        echo "Error: --model-pack-dir requires a path argument." >&2
        exit 1
      fi
      MODEL_PACK_DIR="$2"
      shift 2
      ;;
    --output-dir)
      if [[ $# -lt 2 ]]; then
        echo "Error: --output-dir requires a path argument." >&2
        exit 1
      fi
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --tag)
      if [[ $# -lt 2 ]]; then
        echo "Error: --tag requires a release tag argument." >&2
        exit 1
      fi
      RELEASE_TAG="$2"
      shift 2
      ;;
    --repo)
      if [[ $# -lt 2 ]]; then
        echo "Error: --repo requires an owner/repo argument." >&2
        exit 1
      fi
      GITHUB_REPO="$2"
      shift 2
      ;;
    --publish)
      PUBLISH=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

GITHUB_REPO="${GITHUB_REPO#/}"
GITHUB_REPO="${GITHUB_REPO%/}"

validate_model_pack() {
  local pack_dir="$1"
  if [[ ! -d "${pack_dir}" ]]; then
    echo "Error: model pack directory not found at ${pack_dir}" >&2
    return 1
  fi
  if [[ ! -f "${pack_dir}/manifest.json" ]]; then
    echo "Error: model pack missing manifest.json at ${pack_dir}" >&2
    return 1
  fi
  for part in part0 part1 part2 part3; do
    if [[ ! -d "${pack_dir}/${part}.mlmodelc" ]]; then
      echo "Error: model pack missing ${part}.mlmodelc at ${pack_dir}" >&2
      return 1
    fi
  done

  python3 - "${pack_dir}" <<'PY'
import hashlib, json, pathlib, sys

pack = pathlib.Path(sys.argv[1])
manifest_path = pack / "manifest.json"
try:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
except Exception as exc:
    print(f"Error: invalid manifest.json in {pack}: {exc}", file=sys.stderr)
    sys.exit(1)

for key in ("embeddingsFilename", "taxonomyFilename", "geoPriorFilename"):
    name = manifest.get(key)
    if not name or not (pack / name).is_file():
        print(f"Error: model pack missing {name!r} referenced by {key}", file=sys.stderr)
        sys.exit(1)

def verify_sha256(file_path: pathlib.Path, expected: str) -> None:
    digest = hashlib.sha256()
    with file_path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    actual = digest.hexdigest().lower()
    if actual != expected.lower():
        print(f"Error: SHA-256 mismatch for {file_path}: expected {expected}, got {actual}", file=sys.stderr)
        sys.exit(1)

verified = 0
artifacts = manifest.get("artifacts")
if isinstance(artifacts, list):
    for art in artifacts:
        if not isinstance(art, dict):
            continue
        filename = art.get("filename")
        expected = art.get("sha256")
        if filename and expected and (pack / filename).is_file():
            verify_sha256(pack / filename, expected)
            verified += 1

sums_file = pack / "SHA256SUMS"
if sums_file.is_file():
    for raw in sums_file.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split(None, 1)
        if len(parts) < 2:
            continue
        expected, rel_name = parts[0], parts[1].lstrip("*")
        target = pack / rel_name
        if not target.is_file():
            print(f"Error: SHA256SUMS references missing file {rel_name}", file=sys.stderr)
            sys.exit(1)
        verify_sha256(target, expected)
        verified += 1

if verified > 0:
    print(f"==> Verified {verified} SHA-256 checksum(s) in {pack}")
else:
    print(f"==> Validated part0..part3 and manifest.json in {pack} (no SHA-256 entries present)")
PY
}

validate_zip_archive() {
  local zip_path="$1"
  local part_name="$2"
  local listing
  listing="$(/usr/bin/unzip -Z1 "${zip_path}")"

  python3 - "${zip_path}" "${part_name}" "${listing}" <<'PY'
import sys

zip_path, part_name, listing = sys.argv[1], sys.argv[2], sys.argv[3]
entries = [line for line in listing.splitlines() if line]
if not entries:
    print(f"Error: zip archive is empty: {zip_path}", file=sys.stderr)
    sys.exit(1)

expected_prefix = f"{part_name}.mlmodelc/"
has_part_entry = False
for entry in entries:
    if entry.startswith("__MACOSX/") or "/__MACOSX/" in entry:
        print(f"Error: zip archive contains __MACOSX entry ({entry}): {zip_path}", file=sys.stderr)
        sys.exit(1)
    if entry.startswith("/"):
        print(f"Error: zip archive contains absolute path ({entry}): {zip_path}", file=sys.stderr)
        sys.exit(1)
    segments = entry.split("/")
    if ".." in segments:
        print(f"Error: zip archive contains path traversal ({entry}): {zip_path}", file=sys.stderr)
        sys.exit(1)
    if entry.startswith(expected_prefix):
        has_part_entry = True

if not has_part_entry:
    print(f"Error: zip archive missing expected '{expected_prefix}' entries: {zip_path}", file=sys.stderr)
    sys.exit(1)

print(f"==> Validated {zip_path} ({len(entries)} entries, root '{expected_prefix}')")
PY
}

validate_model_pack "${MODEL_PACK_DIR}"

RESOLVED_PACK_DIR="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "${MODEL_PACK_DIR}")"
RESOLVED_ROOT_DIR="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "${ROOT_DIR}")"
RESOLVED_OUTPUT_DIR="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "${OUTPUT_DIR}")"

if [[ -z "${OUTPUT_DIR}" || "${RESOLVED_OUTPUT_DIR}" == "/" || "${RESOLVED_OUTPUT_DIR}" == "${RESOLVED_ROOT_DIR}" || "${RESOLVED_OUTPUT_DIR}" == "${RESOLVED_PACK_DIR}" ]]; then
  echo "Error: refusing to clean unsafe output directory: ${OUTPUT_DIR}" >&2
  exit 1
fi

TMPDIR_WORK="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-model-release.XXXXXX")"
trap 'rm -rf "${TMPDIR_WORK}"' EXIT
STAGE_DIR="${TMPDIR_WORK}/release"
mkdir -p "${STAGE_DIR}"

echo "==> Packaging 4-part Core ML model pack from ${MODEL_PACK_DIR}..."
for part in part0 part1 part2 part3; do
  ZIP_PATH="${STAGE_DIR}/${part}.mlmodelc.zip"
  echo "==> Archiving ${part}.mlmodelc -> ${part}.mlmodelc.zip..."
  ditto -c -k --keepParent --norsrc "${MODEL_PACK_DIR}/${part}.mlmodelc" "${ZIP_PATH}"
  validate_zip_archive "${ZIP_PATH}" "${part}"
done

echo "==> Copying supporting model pack files..."
python3 - "${MODEL_PACK_DIR}" "${STAGE_DIR}" <<'PY'
import json, pathlib, shutil, sys

pack = pathlib.Path(sys.argv[1])
stage = pathlib.Path(sys.argv[2])
manifest = json.loads((pack / "manifest.json").read_text(encoding="utf-8"))

candidates = []
for key in ("embeddingsFilename", "taxonomyFilename", "geoPriorFilename"):
    name = manifest.get(key)
    if name:
        candidates.append(name)
candidates.extend([
    "species_embeddings.fp16",
    "species_taxonomy.json",
    "geo_prior.json",
    "negative_prompts.json",
    "THIRD_PARTY_NOTICES.txt",
])

copied = set()
for name in candidates:
    if name in copied:
        continue
    src = pack / name
    if src.is_file():
        shutil.copy2(src, stage / name)
        copied.add(name)
        print(f"    copied {name}")
PY

echo "==> Generating release manifest.json and SHA256SUMS..."
python3 - "${MODEL_PACK_DIR}" "${STAGE_DIR}" "${GITHUB_REPO}" "${RELEASE_TAG}" <<'PY'
import hashlib, json, pathlib, sys

pack = pathlib.Path(sys.argv[1])
stage = pathlib.Path(sys.argv[2])
repo = sys.argv[3]
tag = sys.argv[4]

source_manifest = json.loads((pack / "manifest.json").read_text(encoding="utf-8"))

def sha256_and_size(path: pathlib.Path) -> tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
            size += len(chunk)
    return digest.hexdigest().lower(), size

artifacts = []
checksums = []
asset_files = sorted(
    (p for p in stage.iterdir() if p.is_file() and p.name not in ("manifest.json", "SHA256SUMS")),
    key=lambda p: p.name,
)

for asset in asset_files:
    digest, byte_size = sha256_and_size(asset)
    artifacts.append({
        "filename": asset.name,
        "url": f"https://github.com/{repo}/releases/download/{tag}/{asset.name}",
        "sha256": digest,
        "byteSize": byte_size,
    })
    checksums.append((asset.name, digest))

release_manifest = {}
for key in (
    "version",
    "modelFamily",
    "embeddingDimension",
    "embeddingsFilename",
    "taxonomyFilename",
    "geoPriorFilename",
):
    if key in source_manifest:
        release_manifest[key] = source_manifest[key]
release_manifest["artifacts"] = artifacts

manifest_out = stage / "manifest.json"
manifest_out.write_text(json.dumps(release_manifest, indent=2) + "\n", encoding="utf-8")

manifest_digest, _ = sha256_and_size(manifest_out)
checksums.append(("manifest.json", manifest_digest))
checksums.sort(key=lambda item: item[0])

sums_out = stage / "SHA256SUMS"
sums_lines = [f"{digest}  {name}" for name, digest in checksums]
sums_out.write_text("\n".join(sums_lines) + "\n", encoding="utf-8")

print(f"==> Wrote manifest.json ({len(artifacts)} artifact(s)) and SHA256SUMS ({len(checksums)} entry/entries)")
PY

echo "==> Recreating ${OUTPUT_DIR}..."
rm -rf "${OUTPUT_DIR}"
mkdir -p "${OUTPUT_DIR}"
mv "${STAGE_DIR}"/* "${OUTPUT_DIR}/"

RELEASE_TITLE="BioCLIP 2.5 Neural Engine Model Pack (${RELEASE_TAG})"
RELEASE_NOTES="Offline 4-part FP16 Core ML wildlife & family model pack for Kestrel (36,059 taxa, 100% Apple Neural Engine). Installed automatically via Kestrel's in-app downloader."

if [[ "${PUBLISH}" -eq 1 ]]; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "Error: 'gh' CLI is required for --publish but was not found in PATH." >&2
    exit 1
  fi
  echo "==> Publishing GitHub Release ${RELEASE_TAG} to ${GITHUB_REPO}..."
  gh release create "${RELEASE_TAG}" "${OUTPUT_DIR}"/* \
    --repo "${GITHUB_REPO}" \
    --title "${RELEASE_TITLE}" \
    --notes "${RELEASE_NOTES}"
else
  echo "==> Ready: ${OUTPUT_DIR}"
  echo "==> To publish this release, run:"
  printf '    gh release create %q %q/* --repo %q --title %q --notes %q\n' \
    "${RELEASE_TAG}" "${OUTPUT_DIR}" "${GITHUB_REPO}" "${RELEASE_TITLE}" "${RELEASE_NOTES}"
fi
