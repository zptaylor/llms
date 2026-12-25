#!/usr/bin/env bash
# Install the xe-serve lane on ai-host: build the image, download XeBit4.9 to /data,
# resolve the bind flags. Run as USER. Nothing here starts an engine and
# nothing here touches LiteLLM.
#
# Sizes: XeBit4.9 is 22 GiB of safetensors plus a 19.37 GiB n-gram table.
# They go to /data, never to the 40 GB root LV.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${XE_SERVE_SRC:-/data/xe-serve-src}"
MODELS="${XE_SERVE_MODELS:-/data/models}"
IMG="${XE_SERVE_IMAGE:-localhost/xe-serve:v0.18.0}"
VERSION="${XE_SERVE_VERSION:-v0.18.0}"
TIER="${XE_SERVE_TIER:-SergiioB/Qwen4-35B-A3B-XeBit4.9}"
NEED_GIB="${XE_SERVE_NEED_GIB:-44}"

log() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

free_gib() { df -BG --output=avail "$1" | tail -1 | tr -dc '0-9'; }

[ "$(free_gib "$MODELS" 2>/dev/null || free_gib /data)" -ge "$NEED_GIB" ] \
  || die "/data has less than ${NEED_GIB} GiB free; free space before downloading"

mkdir -p "$MODELS"

# 1. Base image: Fedora 45 toolchain + the pinned source checkout.
#    Built on every run: podman reuses the cached layers, so an unchanged
#    Containerfile costs seconds and a changed one is picked up without a manual
#    image delete.
BASE="${XE_SERVE_BASE_IMAGE:-localhost/xe-serve-base:v0.18.0}"
log "building $BASE (v0.18.0, cmake, oneapi-level-zero 1.34, intel-compute-runtime 26.40)"
podman build -t "$BASE" -f "$HERE/Containerfile" "$HERE" || die "base image build failed"

# 2. Compile in a RUNNING container with /dev/dri attached, then commit it.
#    install.sh ends with --list-devices, which a build stage cannot satisfy.
#    HOME is /tmp: the keep-id mapping has no home directory inside the image.
if ! podman image exists "$IMG"; then
  log "compiling xe-serve in $BASE (fetches + verifies the AOT kernel pack)"
  podman rm -f xe-serve-build >/dev/null 2>&1 || true
  podman create --name xe-serve-build \
    --userns=keep-id --group-add keep-groups \
    --device /dev/dri:/dev/dri --security-opt label=disable \
    -e HOME=/tmp -e ZE_AFFINITY_MASK=1 \
    "$BASE" bash -c './install.sh && ./build/xe-serve --version && ./build/xe-serve --list-devices'
  podman start -a xe-serve-build || { podman logs xe-serve-build | tail -30; die "compile failed"; }
  podman commit --change 'ENTRYPOINT ["/opt/xe-serve/build/xe-serve"]' xe-serve-build "$IMG"
  podman rm -f xe-serve-build
  log "built $IMG"
fi

# 3. Weights. Downloads in a throwaway container so the host needs no hf CLI.
# Fixed local dir names, so compose and the unit ExecStartPre can name the model
# path without deriving it from the Hub repo id.
download() { # <repo> <local-dir-name>
  local repo="$1" dir="$MODELS/$2"
  if [ -f "$dir/config.json" ]; then log "already present: $dir"; return 0; fi
  log "downloading $repo -> $dir"
  podman run --rm -v "$MODELS:$MODELS" docker.io/library/python:3-slim \
    sh -c "pip install -q huggingface_hub && (hf download '$repo' --local-dir '$dir' || huggingface-cli download '$repo' --local-dir '$dir')"
}
download "$TIER" qwen4-35b-a3b-xebit4.9
# Optional: the LM4 PLE table saves 9.83 GiB of host RAM. Put it in
# XE_SERVE_EXTRA_ARGS as --ngram-path /data/models/qwen4-ple-table --ngram-residency ram.
download "SergiioB/Qwen4-35B-A3B-PLE-Table" qwen4-ple-table

# 4. Resolve the flags the README does not document: the bind address and
# --prefill-chunk. Store them in .env so compose reads them.
ENVF="$HERE/.env"
[ -f "$ENVF" ] || : > "$ENVF"
help="$(podman run --rm "$IMG" --help 2>&1 || true)"
bind=""
for f in "--host" "--bind" "--listen" "--address"; do
  if printf '%s' "$help" | grep -q -- "$f"; then bind="$f 0.0.0.0"; break; fi
done
if [ -z "$bind" ]; then
  log "no bind flag in --help. xe-serve binds 127.0.0.1, so LiteLLM cannot reach"
  log "it through host.docker.internal. Run a forwarder (see README) or pass"
  log "XE_SERVE_BIND_ARGS once --help shows one."
fi
# The compose file passes --host 0.0.0.0 itself, so record the detection as a
# receipt instead of a second argv value: two --host flags would fight.
grep -q '^XE_BIND_FLAG_DETECTED=' "$ENVF" || printf 'XE_BIND_FLAG_DETECTED="%s"\n' "$bind" >> "$ENVF"
grep -q '^XE_SERVE_EXTRA_ARGS=' "$ENVF" || printf 'XE_SERVE_EXTRA_ARGS=""\n' >> "$ENVF"
log "wrote $ENVF"

# 5. Device receipt. Card selection must be proven, not assumed.
log "device receipt:"
podman run --rm --userns=keep-id --group-add keep-groups \
  --device /dev/dri:/dev/dri --security-opt label=disable \
  -e ZE_AFFINITY_MASK=1 "$IMG" --list-devices
