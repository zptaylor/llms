#!/usr/bin/env bash
# Download the compaction-lane checkpoint into ~/models (mounted at /model by
# docker-compose.yml). Run on ai-host, as USER.
set -euo pipefail

MODEL_REPO="Qwen/Qwen3-4B-Instruct-2507"
HF_REVISION_DEFAULT="cdbee75f17c01a7cc42f958dc650907174af0554"
MODEL_DIRNAME="qwen3-4b-instruct-2507"
MODELS_DIR="${MODELS_DIR:-$HOME/models}"
TARGET_DIR="$MODELS_DIR/$MODEL_DIRNAME"
HF_REVISION="${HF_REVISION:-$HF_REVISION_DEFAULT}"

HF_VENV_DIR="${HF_VENV_DIR:-$HOME/.hf-cli-venv}"

log() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Only used to find an optional HF token; a checkout without a root
# secrets.yaml (the file is normally out of tree) must still download — the
# checkpoint is public.
repo_root() {
  local dir
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  while [ "$dir" != "/" ]; do
    if [ -d "$dir/.git" ]; then
      printf '%s\n' "$dir"
      return 0
    fi
    dir="$(dirname "$dir")"
  done
  return 1
}

# A sharded checkpoint is complete only with the index and at least one shard.
model_present() {
  [ -f "$TARGET_DIR/config.json" ] \
    && [ -f "$TARGET_DIR/model.safetensors.index.json" ] \
    && ls "$TARGET_DIR"/model-0000*.safetensors >/dev/null 2>&1
}

REVISION_MARKER="$TARGET_DIR/.hf-revision"

revision_matches() {
  [ -f "$REVISION_MARKER" ] && [ "$(cat "$REVISION_MARKER")" = "$HF_REVISION" ]
}

ensure_hf_cli() {
  if command -v hf >/dev/null 2>&1; then
    HF_CLI="hf"
    return 0
  fi
  if command -v huggingface-cli >/dev/null 2>&1; then
    HF_CLI="huggingface-cli"
    return 0
  fi

  if [ ! -x "$HF_VENV_DIR/bin/hf" ]; then
    log "installing huggingface-hub (hf CLI) into $HF_VENV_DIR ..."
    command -v python3 >/dev/null 2>&1 || die "python3 not found; install python3 first (e.g. nix shell nixpkgs#python3)"
    python3 -m venv "$HF_VENV_DIR"
    "$HF_VENV_DIR/bin/pip" install -q --upgrade "huggingface_hub[cli]"
  fi
  HF_CLI="$HF_VENV_DIR/bin/hf"
}

load_hf_token() {
  [ -n "${HF_TOKEN:-}" ] && return 0

  local repo val
  repo="$(repo_root || true)"
  if [ -n "$repo" ] && [ -f "$repo/secrets.yaml" ] && command -v sops >/dev/null 2>&1; then
    val="$(sops --decrypt --extract '["hf_token"]' "$repo/secrets.yaml" 2>/dev/null || true)"
    case "$val" in
      HF_TOKEN=*) HF_TOKEN="${val#HF_TOKEN=}"; log "HF_TOKEN read from sops hf_token";;
      "") ;;
      *) HF_TOKEN="$val"; log "HF_TOKEN read from sops hf_token (raw value)";;
    esac
  fi
  [ -n "${HF_TOKEN:-}" ] || log "note: no HF_TOKEN found (this checkpoint is public; continuing anonymously)"
}

main() {
  if model_present; then
    if revision_matches; then
      log "already downloaded: $TARGET_DIR (revision $HF_REVISION)"
      return 0
    fi
    if [ -f "$REVISION_MARKER" ]; then
      die "$TARGET_DIR is complete but at revision '$(cat "$REVISION_MARKER")', not the pinned '$HF_REVISION'.
       Either: rm -rf '$TARGET_DIR' and re-run, or set HF_REVISION to the revision you have
       independently verified is servable."
    fi
    die "$TARGET_DIR looks complete but carries no .hf-revision marker, so its provenance
       is unknown. Either: rm -rf '$TARGET_DIR' and re-run, or record the revision you have
       verified with: printf '%s\\n' '$HF_REVISION' > '$REVISION_MARKER'"
  fi

  ensure_hf_cli
  load_hf_token

  # 8.04 GB of bf16 safetensors (3 shards)
  log "downloading $MODEL_REPO @ $HF_REVISION into $TARGET_DIR (~7.5 GiB) ..."
  HF_TOKEN="${HF_TOKEN:-}" "$HF_CLI" download "$MODEL_REPO" \
    --local-dir "$TARGET_DIR" --revision "$HF_REVISION"

  model_present || die "download finished but the checkpoint is incomplete under $TARGET_DIR (check revision / token)"
  printf '%s\n' "$HF_REVISION" > "$REVISION_MARKER"
  log "done: $MODEL_REPO present at $TARGET_DIR (revision $HF_REVISION)"
  log "it is mounted read-only as :/model by docker-compose.yml"
}

main "$@"
