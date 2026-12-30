#!/usr/bin/env bash
set -euo pipefail

# Builds a native macOS .pkg installer (dist/Kestrel-Installer.pkg) using Apple's pkgbuild + productbuild.
# Installs:
#   1. /Applications/Kestrel.app (~8 MB native Apple Silicon app)
#   2. /Library/Application Support/Kestrel/Models/bioclip-2.5-vith14-fp16/ (~1.2 GB 4-part ANE model pack, when provided or --generate-model-pack is passed)
#
# Usage:
#   ./scripts/build-pkg-installer.sh [--generate-model-pack] [--model-pack-dir /path/to/pack]

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${ROOT_DIR}/dist"
MODEL_PACK_DIR="${KESTREL_MODEL_PACK_DIR:-${DIST_DIR}/model-pack}"
GENERATE_PACK=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --generate-model-pack)
      GENERATE_PACK=1
      shift
      ;;
    --model-pack-dir)
      MODEL_PACK_DIR="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "${GENERATE_PACK}" -eq 1 && ! -d "${MODEL_PACK_DIR}/part0.mlmodelc" ]]; then
  echo "==> Generating optimized 4-part BioCLIP 2.5 Neural Engine pack at ${MODEL_PACK_DIR}..."
  uv run "${ROOT_DIR}/docs/research/species-id/code/build_kestrel_pack.py" "${MODEL_PACK_DIR}"
fi

echo "==> Building signed release Kestrel.app (lean app binary; model pack packaged separately in .pkg)..."
KESTREL_MODEL_PACK_DIR="/nonexistent" "${ROOT_DIR}/scripts/bundle-app.sh" release

STAGE_ROOT="$(mktemp -d /tmp/kestrel-pkg-stage.XXXXXX)"
trap 'rm -rf "${STAGE_ROOT}"' EXIT

APP_PAYLOAD="${STAGE_ROOT}/app_payload/Applications"
mkdir -p "${APP_PAYLOAD}"
cp -R "${DIST_DIR}/Kestrel.app" "${APP_PAYLOAD}/Kestrel.app"

APP_COMPONENT_PKG="${STAGE_ROOT}/KestrelAppComponent.pkg"
pkgbuild \
  --root "${STAGE_ROOT}/app_payload" \
  --identifier "com.nekrutnikolai.kestrel.app" \
  --version "0.2.0" \
  --install-location "/" \
  "${APP_COMPONENT_PKG}"

HAS_MODEL_COMPONENT=0
MODEL_COMPONENT_PKG="${STAGE_ROOT}/KestrelBioCLIPComponent.pkg"
if [[ -d "${MODEL_PACK_DIR}/part0.mlmodelc" && -d "${MODEL_PACK_DIR}/part3.mlmodelc" ]]; then
  echo "==> Packaging BioCLIP 2.5 Neural Engine model pack component from ${MODEL_PACK_DIR}..."
  MODEL_PAYLOAD="${STAGE_ROOT}/model_payload/Library/Application Support/Kestrel/Models/bioclip-2.5-vith14-fp16"
  mkdir -p "${MODEL_PAYLOAD}"
  cp -R "${MODEL_PACK_DIR}/." "${MODEL_PAYLOAD}/"
  pkgbuild \
    --root "${STAGE_ROOT}/model_payload" \
    --identifier "com.nekrutnikolai.kestrel.bioclip-pack" \
    --version "2.5.0" \
    --install-location "/" \
    "${MODEL_COMPONENT_PKG}"
  HAS_MODEL_COMPONENT=1
else
  echo "==> Note: No pre-compiled model pack found at ${MODEL_PACK_DIR} (pass --generate-model-pack or --model-pack-dir to include the 1.2 GB ANE pack in the .pkg)."
fi

DIST_XML="${STAGE_ROOT}/distribution.xml"
if [[ "${HAS_MODEL_COMPONENT}" -eq 1 ]]; then
  cat > "${DIST_XML}" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Kestrel</title>
    <options customize="allow" require-scripts="false" hostArchitectures="arm64"/>
    <choices-outline>
        <line choice="choice_app"/>
        <line choice="choice_model"/>
    </choices-outline>
    <choice id="choice_app" visible="true" enabled="false" selected="true" title="Kestrel for macOS" description="Hardware-accelerated Apple Silicon RAW photo triage, focus stacking, panorama stitching, and sightings map.">
        <pkg-ref id="com.nekrutnikolai.kestrel.app"/>
    </choice>
    <choice id="choice_model" visible="true" enabled="true" selected="true" title="BioCLIP 2.5 Neural Engine Wildlife Pack (1.2 GB)" description="Pre-compiled 4-part FP16 Core ML wildlife &amp; family identification model for instant 100% offline Apple Neural Engine inference.">
        <pkg-ref id="com.nekrutnikolai.kestrel.bioclip-pack"/>
    </choice>
    <pkg-ref id="com.nekrutnikolai.kestrel.app" version="0.2.0">KestrelAppComponent.pkg</pkg-ref>
    <pkg-ref id="com.nekrutnikolai.kestrel.bioclip-pack" version="2.5.0">KestrelBioCLIPComponent.pkg</pkg-ref>
</installer-gui-script>
XML
else
  cat > "${DIST_XML}" <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>Kestrel</title>
    <options customize="never" require-scripts="false" hostArchitectures="arm64"/>
    <choices-outline>
        <line choice="choice_app"/>
    </choices-outline>
    <choice id="choice_app" visible="true" enabled="false" selected="true" title="Kestrel for macOS">
        <pkg-ref id="com.nekrutnikolai.kestrel.app"/>
    </choice>
    <pkg-ref id="com.nekrutnikolai.kestrel.app" version="0.2.0">KestrelAppComponent.pkg</pkg-ref>
</installer-gui-script>
XML
fi

OUTPUT_PKG="${DIST_DIR}/Kestrel-Installer.pkg"
productbuild \
  --distribution "${DIST_XML}" \
  --package-path "${STAGE_ROOT}" \
  "${OUTPUT_PKG}"

echo "==> Ready: ${OUTPUT_PKG}"
