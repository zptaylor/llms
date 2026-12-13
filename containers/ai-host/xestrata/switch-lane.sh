#!/usr/bin/env bash
# Card 1 runs ONE engine at a time. The ENGINE swap is MANUAL ON PURPOSE
# (VLLM-039): this script never stops or starts an engine. It prints the exact
# commands for `up`/`down`, and wires the LiteLLM groups only when told to.
#
#   switch-lane.sh up             print the steps that move card 1 to Strata
#   switch-lane.sh down           print the steps that move card 1 to the 27B
#   switch-lane.sh register up    after :8095 answers: create `qwen3.8-flash`,
#                                 re-point `qwen3.8-compact`/`compact` at Strata
#   switch-lane.sh register down  after :8010 answers: re-point the compact
#                                 groups at the 27B and DELETE `qwen3.8-flash`
#   switch-lane.sh status         units, ports, card-1 groups, hermes default
#
# A stopped lane must not stay routable. `register down` deletes the flash
# group, so nothing can reach :8095 when Strata is down. The hermes default
# stays `qwen3.8`; use `/model qwen3.8-flash` in a session when the lane is up.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LITELLM_ENV="$ROOT/containers/ai-host/litellm/.env"
STRATA_ENV="$HERE/.env"

log() { printf '%s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -f "$LITELLM_ENV" ] || die "missing $LITELLM_ENV"
set -a; . "$LITELLM_ENV"; set +a
[ -f "$STRATA_ENV" ] && { set -a; . "$STRATA_ENV"; set +a; }

LITELLM_PORT="${LITELLM_PORT:-4000}"
API="http://127.0.0.1:${LITELLM_PORT}"

wait_http() { # <url> <seconds>
  local url="$1" end=$(( $(date +%s) + $2 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    if curl -sf -m 3 -H "Authorization: Bearer ${STRATA_API_KEY:-}" "$url" >/dev/null 2>&1; then return 0; fi
    sleep 5
  done
  return 1
}

id_of() { # <name>
  curl -s -H "Authorization: Bearer $LITELLM_MASTER_KEY" "$API/model/info" \
    | python3 -c "import sys,json
d=json.load(sys.stdin)
for m in d.get('data',[]):
    if m.get('model_name')==\"$1\": print(m.get('model_info',{}).get('id','')); break" 2>/dev/null || true
}

delete_group() { # <name>
  local name="$1" id
  id="$(id_of "$name")"
  if [ -z "$id" ]; then log "'$name' is not registered"; return 0; fi
  local resp
  resp="$(curl -s -X POST "$API/model/delete" \
    -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
    -d "{\"id\":\"$id\"}")"
  log "deleted '$name' ($id): $(printf '%s' "$resp" | head -c 160)"
}

set_default() { # <model>
  local model="$1" cfg="$ROOT/containers/ai-host/hermes-agent/hermes-config.yaml"
  if ! grep -q "^  default: ${model}$" "$cfg"; then
    sed -i "s/^  default: .*/  default: $model/" "$cfg"
  fi
  bash "$ROOT/containers/ai-host/hermes-agent/sync-config.sh" pre-start >/dev/null 2>&1 \
    || warn "hermes default is $model in the repo but the live push failed"
  log "hermes default: $model"
}

manual_up() {
  cat <<EOF
Card 1 is one engine at a time. Start Strata yourself, then wire the groups.
This script does not stop or start engines.

  systemctl --user stop vllm-qwen38-compact.service vllm-compact.service
  systemctl --user start xestrata.service
  # wait until :8095 answers (the model loads in 2-3 minutes), then:
  $0 register up

The hermes default stays qwen3.8. Use /model qwen3.8-flash in a session.
EOF
}

manual_down() {
  cat <<EOF
Card 1 is one engine at a time. Start the 27B yourself, then wire the groups.
This script does not stop or start engines.

  systemctl --user stop xestrata.service
  systemctl --user start vllm-qwen38-compact.service
  # wait until :8010 answers (~100 s), then:
  $0 register down
EOF
}

register() {
  wait_http "http://127.0.0.1:${LITELLM_PORT}/health/readiness" 120 \
    || warn "LiteLLM is not ready; the group patch may fail"
  case "${1:-}" in
    up)
      wait_http "http://127.0.0.1:8095/v1/models" 900 \
        || die "Strata did not answer on :8095 (start it first: switch-lane.sh up)"
      bash "$HERE/register-with-litellm.sh"
      VLLM_PORT=8095 SERVED=qwen3.8-flash UPSTREAM=http://host.docker.internal:8095/v1 \
        WINDOW=262144 MAXOUT=8192 PI_MAXIN=245760 API_KEY="$STRATA_API_KEY" \
        bash "$ROOT/containers/ai-host/litellm/register-compact.sh"
      # Keep the primary on card 0; the summariser is pinned to this lane.
      set_default qwen3.8
      ;;
    down)
      wait_http "http://127.0.0.1:8010/v1/models" 900 \
        || die "the 27B lane did not answer on :8010 (start it first: switch-lane.sh down)"
      bash "$ROOT/containers/ai-host/litellm/register-compact.sh"
      delete_group qwen3.8-flash
      set_default qwen3.8
      ;;
    *)
      die "usage: $0 register up|down"
      ;;
  esac
}

status() {
  systemctl --user is-active vllm-qwen38-compact vllm-compact xestrata 2>/dev/null || true
  for p in 8010 8095; do
    curl -s -m 3 -o /dev/null -w "  :$p %{http_code}\n" "http://127.0.0.1:$p/v1/models" || true
  done
  log "hermes default: $(grep -m1 '^  default:' "$ROOT/containers/ai-host/hermes-agent/hermes-config.yaml" | tr -s ' ')"
  curl -s -H "Authorization: Bearer ${LITELLM_MASTER_KEY:-}" "$API/v1/models" \
    | python3 -c 'import sys,json; print("card-1 groups:", [m["id"] for m in json.load(sys.stdin).get("data",[]) if "compact" in m["id"] or "flash" in m["id"]])'
}

case "${1:-}" in
  up) manual_up ;;
  down) manual_down ;;
  register) register "${2:-}" ;;
  status) status ;;
  *) die "usage: $0 up|down|register up|register down|status" ;;
esac
