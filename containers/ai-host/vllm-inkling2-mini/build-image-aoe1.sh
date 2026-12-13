#!/usr/bin/env bash
# Build the AOT opt-in image for the Inkling-2-Mini :8000 lane:
#
#   localhost/vllm-openai-xpu:v0.34.0.dev1133-inkling2-aoe1
#     = everything in v0.34.0.dev1133-inkling2 (stock XPU base digest, the
#       guide-pinned 0.34 dev wheel stack, vllm-inkling2-xpu plugin @2e9d28b,
#       PR #69186 lm_head fast path, inkling2 configs.py shim)
#     + the cookbook AOT opt-in chain, all flag-gated and default-OFF:
#       XPU vision patch (anchor prereq for Apply 5; inert under
#       --language-model-only), SYCL M=1 decode attention, ESIMD XMX decode
#       attention + hybrid prefix SDPA, NVFP4/MXFP8 CUTLASS Xe2 MoE, and the
#       exact-tail single-slot ring prefix cache.
#
# Kernel sources are vendored in ./vendor/cutlass (cookbook @7456d35); icpx
# comes from the oneAPI apt repo (upstream verified with 2026.1.1), ocloc
# 26.27.39122.11 already ships in the base image. The build needs network
# (oneAPI apt, two pinned header clones) and roughly 20-40 minutes.
set -euo pipefail

REPO_URL="https://github.com/mgaruccio/vllm-inkling2-xpu.git"
COMMIT="${COMMIT:-2e9d28b04ff23f5d9996a221ffaa0ae3a440d8f9}"
IMAGE_TAG="${IMAGE_TAG:-localhost/vllm-openai-xpu:v0.34.0.dev1133-inkling2-aoe1}"
SRC_DIR="${SRC_DIR:-$HOME/vllm-inkling2-xpu-build}"
ROUTE_DIR="${ROUTE_DIR:-$HOME/nixos-config/containers/ai-host/vllm-inkling2-mini}"

log() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v podman >/dev/null 2>&1 || die "podman not found (run this on the ai-host host)"
command -v git >/dev/null 2>&1 || die "git not found"

if podman image exists "$IMAGE_TAG" 2>/dev/null; then
  log "image already present: $IMAGE_TAG -- nothing to do (rm it first to rebuild)"
  exit 0
fi

if [ ! -d "$SRC_DIR/.git" ]; then
  log "cloning $REPO_URL into $SRC_DIR ..."
  git clone --filter=blob:none --single-branch "$REPO_URL" "$SRC_DIR"
fi

log "checking out $COMMIT ..."
git -C "$SRC_DIR" checkout --detach "$COMMIT"
got=$(git -C "$SRC_DIR" rev-parse HEAD)
[ "$got" = "$COMMIT" ] || die "plugin HEAD is $got, expected $COMMIT"
[ -f "$SRC_DIR/pyproject.toml" ] || die "plugin has no pyproject.toml at $COMMIT"

BUILD_DIR="$SRC_DIR/build-context"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/plugin"
# plugin sources only, no .git: a pinned snapshot the Dockerfile can COPY
git -C "$SRC_DIR" archive --format=tar "$COMMIT" | tar -x -C "$BUILD_DIR/plugin"

cp "$ROUTE_DIR/Dockerfile.aoe1" "$BUILD_DIR/Dockerfile"
cp "$ROUTE_DIR/pr69186-logits-processor.patch" "$BUILD_DIR/"
mkdir -p "$BUILD_DIR/vendor"
cp "$ROUTE_DIR/vendor/configs.py" "$BUILD_DIR/vendor/configs.py"
cp -r "$ROUTE_DIR/vendor/cutlass" "$BUILD_DIR/vendor/cutlass"

grep -q 'fc0e112afb64e3a06fe8daff34652435822a629412f38efce8f0f67a46636b8d' "$BUILD_DIR/Dockerfile" \
  || die "Dockerfile.aoe1 lost the base digest pin"

[ -f "$BUILD_DIR/vendor/cutlass/build-nvfp4-cutlass-xe2.sh" ] \
  || die "vendor/cutlass incomplete: re-copy from the cookbook clone"

log "building $IMAGE_TAG (oneAPI apt + pinned clones + icpx AOT: 20-40 min) ..."
podman build -f "$BUILD_DIR/Dockerfile" -t "$IMAGE_TAG" "$BUILD_DIR"

log "done. verify before starting any unit:"
podman image inspect "$IMAGE_TAG" --format '{{.Id}} {{.Size}} bytes'
