#!/usr/bin/env bash
# Download the Inkling-2-Mini checkpoint pinned to one HF revision.
#
#   thinkingmachines/Inkling-2-Mini @ ed40e7da625f594fc9c4990f5f66be24873c22d7
#   model-00001-of-00001.safetensors sha256 65e60f51aa1284d4fb022584908c315270334d991828bb774af60584523539d1
#
# The guide (INK.md, "Primary one-card route") pins the revision AND the shard
# sha256, so a re-run can never silently pick up a new upstream revision.
# Files land in ~/models/inkling2-mini. Resume-capable: each file downloads to
# a .part next to the target and curl -C - continues an interrupted .part.
set -euo pipefail

REV="ed40e7da625f594fc9c4990f5f66be24873c22d7"
BASE="https://huggingface.co/thinkingmachines/Inkling-2-Mini/resolve/${REV}"
DEST="${DEST:-$HOME/models/inkling2-mini}"
SHARD="model-00001-of-00001.safetensors"
SHARD_SHA="65e60f51aa1284d4fb022584908c315270334d991828bb774af60584523539d1"

FILES=(
  chat_template.jinja
  config.json
  generation_config.json
  hf_quant_config.json
  model.safetensors.index.json
  mtp.safetensors
  processor_config.json
  special_tokens_map.json
  tokenizer_config.json
  tokenizer.json
  "${SHARD}"
)

log() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v curl >/dev/null 2>&1 || die "curl not found"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum not found"

log "downloading pinned rev ${REV} into ${DEST} (about 19 GB; re-running resumes)"
mkdir -p "${DEST}"

for f in "${FILES[@]}"; do
  part="${DEST}/${f}.part"
  target="${DEST}/${f}"
  if [ -s "${target}" ]; then
    log "  have: ${f}"
    continue
  fi
  log "  get:  ${f} ..."
  # -f fail on http errors; -L follow HF's resolve redirects (without -L
  # curl stores a ~1 KB redirect page instead of the file); -C - resumes
  curl -fL -C - --retry 5 --retry-delay 10 --connect-timeout 20 \
    -o "${part}" "${BASE}/${f}"
  mv -f "${part}" "${target}"
done

got=$(sha256sum "${DEST}/${SHARD}" | cut -d' ' -f1)
[ "${got}" = "${SHARD_SHA}" ] \
  || die "shard sha256 mismatch: got ${got} expected ${SHARD_SHA}"
log "shard sha256 OK: ${SHARD}"

for f in "${FILES[@]}"; do
  case "${f}" in
    *.json)
      python3 -c "import json;json.load(open('${DEST}/${f}'))" \
        || die "${f} is not valid JSON"
      ;;
  esac
done

log "checkpoint complete: ${DEST}"
