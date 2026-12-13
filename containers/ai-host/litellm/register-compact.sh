#!/usr/bin/env bash
# Point both card-1 LiteLLM groups at the lane that is actually resident.
#
#   qwen3.8-compact  hermes compaction + delegation children, PINNED (no fallbacks)
#   compact          pi's `reason:"direct"` target (SMALL_GROUPS, keeps its
#                    qwen3.8 fallback in the DB router_settings)
#
# Do NOT point hermes at `compact`: its qwen3.8 fallback would put a summary on
# the engine it is rescuing (VLLM-027).
#
# Since 2026-11-12 the boot default is the 27B EXL3 lane (:8010, served id
# `/model`, containers/ai-host/vllm-qwen3.8-compact). The 4B fast lane (:8004,
# served id `compact`, containers/ai-host/vllm-compact) is the manual swap-in; after
# a swap, re-run with that lane's values:
#
#   VLLM_PORT=8004 SERVED=compact UPSTREAM=http://host.docker.internal:8004/v1 \
#     bash containers/ai-host/litellm/register-compact.sh
#
# Idempotent: patches existing rows so upstream/window/limits follow the engine.
set -euo pipefail

LITELLM_PORT="${LITELLM_PORT:-4000}"
API="http://127.0.0.1:${LITELLM_PORT}"
VLLM_PORT="${VLLM_PORT:-8010}"
SERVED="${SERVED:-/model}"          # the engine's --served-model-name
UPSTREAM="${UPSTREAM:-http://host.docker.internal:${VLLM_PORT}/v1}"
WINDOW="${WINDOW:-262144}"          # == vllm --max-model-len (both card-1 lanes)

NAME="${NAME:-qwen3.8-compact}"
MAXOUT="${MAXOUT:-8192}"            # a summary is small; this only bounds a runaway
MAXIN=$((WINDOW - MAXOUT))
# 2 children + 1 summariser; the engine's max_num_seqs=2 queues the third.
MAXPAR="${MAXPAR:-3}"
# Upstream auth: vLLM ignores it; Strata requires the key from its .env.
API_KEY="${API_KEY:-sk-no-key-required}"

PI_NAME="${PI_NAME:-compact}"
PI_MAXIN="${PI_MAXIN:-245760}"      # pi declares a 16,384-token output budget
PI_MAXOUT="${PI_MAXOUT:-16384}"
PI_MAXPAR="${PI_MAXPAR:-1}"

log() { printf '%s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -n "${LITELLM_MASTER_KEY:-}" ] || die "LITELLM_MASTER_KEY not set (export it or put it in the litellm .env)"
command -v curl >/dev/null 2>&1 || die "curl required"

curl -sf -m 5 -H "Authorization: Bearer ${API_KEY}" "http://127.0.0.1:${VLLM_PORT}/v1/models" >/dev/null \
  || warn "card-1 engine on :${VLLM_PORT} not reachable yet (cold start loads the checkpoint for minutes)"

id_of() {
  curl -s "$API/model/info" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
    | python3 -c "import sys,json
d=json.load(sys.stdin)
for m in d.get('data',[]):
    if m.get('model_name')==\"$1\": print(m.get('model_info',{}).get('id','')); break" 2>/dev/null || true
}

body() { # <name> <max_input_tokens> <max_output_tokens> <max_parallel_requests>
  cat <<JSON
{
  "model_name": "$1",
  "litellm_params": {
    "model": "openai/$SERVED",
    "api_base": "$UPSTREAM",
    "api_key": "$API_KEY",
    "max_parallel_requests": $4,
    "timeout": 1800,
    "stream_timeout": 1800,
    "num_retries": 1
  },
  "model_info": {
    "max_input_tokens": $2,
    "max_output_tokens": $3,
    "input_cost_per_token": 0,
    "output_cost_per_token": 0,
    "fallbacks": []
  }
}
JSON
}

upsert() { # <name> <max_input_tokens> <max_output_tokens> <max_parallel_requests>
  local name="$1" maxin="$2" maxout="$3" maxpar="$4" existing resp
  existing="$(id_of "$name")"
  if [ -n "$existing" ]; then
    log "'$name' already registered ($existing) — patching upstream/window/limits."
    resp="$(curl -s -X PATCH "$API/model/$existing/update" \
      -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
      -d "$(body "$name" "$maxin" "$maxout" "$maxpar")")"
  else
    log "registering '$name' -> $UPSTREAM (window $WINDOW) ..."
    resp="$(curl -s -X POST "$API/model/new" \
      -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
      -d "$(body "$name" "$maxin" "$maxout" "$maxpar")")"
  fi
  printf '%s\n' "$resp" | head -c 400; echo
  curl -s "$API/v1/models" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
    | python3 -c 'import sys,json; print("  listed:" if any(m["id"]=="'"$name"'" for m in json.load(sys.stdin).get("data",[])) else "  NOT listed", "'"$name"'")'
}

upsert "$NAME" "$MAXIN" "$MAXOUT" "$MAXPAR"
upsert "$PI_NAME" "$PI_MAXIN" "$PI_MAXOUT" "$PI_MAXPAR"
