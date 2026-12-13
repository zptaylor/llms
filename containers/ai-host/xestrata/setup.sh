#!/usr/bin/env bash
# Install the Strata lane: build the image (once), download Gyro-Coder, write
# the run config. Run this as USER with a TTY (the setup asks questions).
#
# The model is 76 GB. It goes to /data/xestrata, never to the 40 GB root LV.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${XESTRATA_SRC:-/data/xestrata-src/XeStrata}"
DATA="${XESTRATA_DATA:-/data/xestrata}"
IMGK="${XESTRATA_IMAGE:-localhost/xestrata:latest}"

log() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -f "$HERE/.env" ] || {
  printf 'STRATA_API_KEY=%s\n' "$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')" > "$HERE/.env"
  log "wrote $HERE/.env"
}
set -a; . "$HERE/.env"; set +a
[ -n "${STRATA_API_KEY:-}" ] || die "STRATA_API_KEY is empty"

[ -d "$SRC/.git" ] || git clone --depth 1 https://github.com/MistVVK/XeStrata "$SRC"
mkdir -p "$DATA" "$HOME/.config/xestrata" "$HOME/.local/state/xestrata" "$HOME/.local/share/xestrata"

if ! podman image exists "$IMGK"; then
  log "building $IMGK (about 10 minutes, once)"
  (cd "$SRC/container" && PODMAN_COMPOSE_PROVIDER=podman-compose podman-compose build)
fi

log "starting setup: Coder IQ1_M (58 GB), context 262144, /data/xestrata, :8095"
# The conversation cache is NOT a setup flag in 0.2.2: add it to the engine
# args of ~/.config/xestrata/xestrata-*.json after this runs (see
# docs/concurrency.md). A re-run of this script writes a fresh config and drops it.
# XeStrata 0.2.2 has no Gyro-Coder family; the Coder IQ1_M is the code-focused
# IQ1_M pack in this release. Non-interactive: --yes takes the recommended
# answers for the remaining questions.
exec podman run --rm -i \
  --userns=keep-id --group-add keep-groups \
  --device /dev/dri:/dev/dri --security-opt label=disable \
  --shm-size 1g \
  -e HOME=/home/USER \
  -e STRATA_API_KEY="$STRATA_API_KEY" \
  -v /home/USER/.config/xestrata:/home/USER/.config/xestrata \
  -v /home/USER/.local/state/xestrata:/home/USER/.local/state/xestrata \
  -v "$DATA:$DATA" \
  "$IMGK" --setup --yes --no-start \
    --family coder --model IQ1_M --gpu 1 \
    --context 262144 --vision no --images no --parallel 2 \
    --data-dir "$DATA" \
    --host 0.0.0.0 --port 8095 --api-key "$STRATA_API_KEY"
