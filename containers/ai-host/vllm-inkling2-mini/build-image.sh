#!/usr/bin/env bash
# Build the image both Inkling-2-Mini composes pin:
#
#   localhost/vllm-openai-xpu:v0.34.0.dev1133-inkling2
#     = vllm/vllm-openai-xpu:v0.30.0@sha256:fc0e112a… (stock XPU base, the same
#       digest the stock 27B row pins)
#     + guide-pinned vLLM 0.34.0rc1.dev1133 XPU wheel, torch==2.15.0+xpu,
#       triton 3.9.0+xpu, vllm-xpu-kernels==0.1.17
#     + github.com/mgaruccio/vllm-inkling2-xpu @ 2e9d28b0… (plugin, editable)
#     + PR #69186-class lm_head fast path (vendored patch, idempotent)
#
# Provenance is pinned in ./Dockerfile (base digest) and here (plugin rev). The
# build context is assembled under SRC_DIR: the repo dir supplies Dockerfile +
# the patch, the git checkout supplies ./plugin. Bump REV/COMMIT together with
# download-model.sh when upstream moves.
set -euo pipefail

REPO_URL="https://github.com/mgaruccio/vllm-inkling2-xpu.git"
COMMIT="${COMMIT:-2e9d28b04ff23f5d9996a221ffaa0ae3a440d8f9}"
IMAGE_TAG="${IMAGE_TAG:-localhost/vllm-openai-xpu:v0.34.0.dev1133-inkling2}"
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
[ "$got" = "$COMMIT" ] || die "checkout is $got, expected $COMMIT"
[ -f "$SRC_DIR/pyproject.toml" ] || die "plugin has no pyproject.toml at $COMMIT"

BUILD_DIR="$SRC_DIR/build-context"
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/plugin"
# plugin sources only, no .git: a pinned snapshot the Dockerfile can COPY
git -C "$SRC_DIR" archive --format=tar "$COMMIT" | tar -x -C "$BUILD_DIR/plugin"

cp "$ROUTE_DIR/Dockerfile" "$BUILD_DIR/Dockerfile"
cp "$ROUTE_DIR/pr69186-logits-processor.patch" "$BUILD_DIR/"
mkdir -p "$BUILD_DIR/vendor"
cp "$ROUTE_DIR/vendor/configs.py" "$BUILD_DIR/vendor/configs.py"

grep -q 'fc0e112afb64e3a06fe8daff34652435822a629412f38efce8f0f67a46636b8d' "$BUILD_DIR/Dockerfile" \
  || die "Dockerfile FROM lost the base digest pin"

# registries.conf has no unqualified-search-registries; the Dockerfile spells
# the base with docker.io explicitly, so no rewrite is needed here.
log "building $IMAGE_TAG (several minutes; downloads wheels and compiles) ..."
podman build -f "$BUILD_DIR/Dockerfile" -t "$IMAGE_TAG" "$BUILD_DIR"

log "done. verify before starting any unit:"
podman image inspect "$IMAGE_TAG" --format '{{.Id}} {{.Size}} bytes'
