#!/usr/bin/env bash
# Register the card-1 Strata lane as the LiteLLM group `qwen3.8-flash`.
#
# Strata serves an OpenAI-compatible API on :8095 and accepts any model name.
# The group is PINNED (no fallbacks): a Strata request must never land on a
# vLLM engine that happens to be awake. Idempotent: patches an existing row.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LITELLM_PORT="${LITELLM_PORT:-4000}"
API="http://127.0.0.1:${LITELLM_PORT}"
PORT="${STRATA_PORT:-8095}"
UPSTREAM="${UPSTREAM:-http://host.docker.internal:${PORT}/v1}"
NAME="${NAME:-qwen3.8-flash}"
SERVED="${SERVED:-qwen3.8-flash}"
WINDOW="${WINDOW:-262144}"
MAXOUT="${MAXOUT:-16384}"
MAXIN=$((WINDOW - MAXOUT))
MAXPAR="${MAXPAR:-2}"

log() { printf '%s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

if [ -z "${LITELLM_MASTER_KEY:-}" ] && [ -f "$ROOT/containers/ai-host/litellm/.env" ]; then
  LITELLM_MASTER_KEY="$(grep -h '^LITELLM_MASTER_KEY=' "$ROOT/containers/ai-host/litellm/.env" | cut -d= -f2-)"
fi
if [ -z "${STRATA_API_KEY:-}" ] && [ -f "$HERE/.env" ]; then
  STRATA_API_KEY="$(grep -h '^STRATA_API_KEY=' "$HERE/.env" | cut -d= -f2-)"
fi
[ -n "${LITELLM_MASTER_KEY:-}" ] || die "LITELLM_MASTER_KEY not set"
[ -n "${STRATA_API_KEY:-}" ] || die "STRATA_API_KEY not set (containers/ai-host/xestrata/.env)"
command -v curl >/dev/null 2>&1 || die "curl required"

curl -sf -m 5 -H "Authorization: Bearer ${STRATA_API_KEY}" "http://127.0.0.1:${PORT}/v1/models" >/dev/null \
  || warn "Strata on :${PORT} not reachable yet (start the lane and wait for the model to load)"

id_of() {
  curl -s "$API/model/info" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
    | python3 -c "import sys,json
d=json.load(sys.stdin)
for m in d.get('data',[]):
    if m.get('model_name')==\"$NAME\": print(m.get('model_info',{}).get('id','')); break" 2>/dev/null || true
}

body() {
  cat <<JSON
{
  "model_name": "$NAME",
  "litellm_params": {
    "model": "openai/$SERVED",
    "api_base": "$UPSTREAM",
    "api_key": "$STRATA_API_KEY",
    "max_parallel_requests": $MAXPAR,
    "timeout": 1800,
    "stream_timeout": 1800,
    "num_retries": 1
  },
  "model_info": {
    "max_input_tokens": $MAXIN,
    "max_output_tokens": $MAXOUT,
    "input_cost_per_token": 0,
    "output_cost_per_token": 0,
    "fallbacks": []
  }
}
JSON
}

existing="$(id_of)"
if [ -n "$existing" ]; then
  log "'$NAME' already registered ($existing) — patching upstream/window/limits."
  resp="$(curl -s -X PATCH "$API/model/$existing/update" \
    -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
    -d "$(body)")"
else
  log "registering '$NAME' -> $UPSTREAM (window $WINDOW) ..."
  resp="$(curl -s -X POST "$API/model/new" \
    -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
    -d "$(body)")"
fi
printf '%s\n' "$resp" | head -c 400; echo

curl -s "$API/v1/models" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  | python3 -c 'import sys,json; print("  listed:" if any(m["id"]=="'"$NAME"'" for m in json.load(sys.stdin).get("data",[])) else "  NOT listed", "'"$NAME"'")'
