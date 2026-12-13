#!/usr/bin/env bash
# Register the compaction lane as the LiteLLM group `compact` (:8004).
#
# `compact` is a SMALL_GROUPS member in ../local_models.py, not a primary group:
# vram_swap.py must never rewrite it onto the :8000 card, and the compressor
# must never touch it. Its one fallback (`qwen3.8`) lives in
# local_models.FALLBACKS and is pushed by gen-model-group-config.py --emit-sql.
set -euo pipefail

LITELLM_PORT="${LITELLM_PORT:-4000}"
VLLM_PORT="${VLLM_PORT:-8004}"
ADMIN_API="http://127.0.0.1:${LITELLM_PORT}/model/new"
MODELS_API="http://127.0.0.1:${LITELLM_PORT}/v1/models"
MODEL_NAME="${MODEL_NAME:-compact}"
UPSTREAM_MODEL="${UPSTREAM_MODEL:-compact}"
# 262,144 native: 245,760 input leaves the 16,384 output pi declares.
WINDOW="${WINDOW:-262144}"
MAX_INPUT_TOKENS="${MAX_INPUT_TOKENS:-245760}"
MAX_OUTPUT_TOKENS="${MAX_OUTPUT_TOKENS:-16384}"

log() { printf '%s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -n "${LITELLM_MASTER_KEY:-}" ] || die "LITELLM_MASTER_KEY not set (export it, or read it from containers/ai-host/litellm/.env)"
command -v curl >/dev/null 2>&1 || die "curl required"

if backend_ids="$(curl -sf -m 5 "http://127.0.0.1:${VLLM_PORT}/v1/models" \
      | python3 -c 'import sys,json; print(",".join(m["id"] for m in json.load(sys.stdin).get("data",[])))' 2>/dev/null)"; then
  log "backend on :${VLLM_PORT} serves: ${backend_ids:-<none>}"
  case ",${backend_ids}," in
    *",${UPSTREAM_MODEL},"*) : ;;
    *) warn "UPSTREAM_MODEL='${UPSTREAM_MODEL}' is not in that list -- the engine may still be
     loading, or --served-model-name did not take. Re-run with UPSTREAM_MODEL set to one of
     the ids above." ;;
  esac
else
  warn "backend on :${VLLM_PORT} not reachable (cold boot JITs MoE kernels for minutes)"
fi

existing="$(curl -s -X GET "$MODELS_API" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  | python3 -c 'import sys,json; print("\n".join(m["id"] for m in json.load(sys.stdin).get("data",[])))' 2>/dev/null || true)"

if printf '%s\n' "$existing" | grep -qx "$MODEL_NAME"; then
  log "'$MODEL_NAME' is already registered -- leaving it unchanged (delete/re-add to change the window)."
  exit 0
fi

log "registering '$MODEL_NAME' -> openai/$UPSTREAM_MODEL on :${VLLM_PORT} ..."
body="$(mktemp)"
code="$(curl -s -o "$body" -w '%{http_code}' -X POST "$ADMIN_API" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H 'Content-Type: application/json' \
  -d "{
    \"model_name\": \"$MODEL_NAME\",
    \"litellm_params\": {
      \"model\": \"openai/$UPSTREAM_MODEL\",
      \"api_base\": \"http://host.docker.internal:${VLLM_PORT}/v1\",
      \"api_key\": \"sk-no-key-required\",
      \"max_parallel_requests\": 1,
      \"timeout\": 1800,
      \"stream_timeout\": 1800,
      \"num_retries\": 2
    },
    \"model_info\": {
      \"max_input_tokens\": ${MAX_INPUT_TOKENS},
      \"max_output_tokens\": ${MAX_OUTPUT_TOKENS},
      \"input_cost_per_token\": 0,
      \"output_cost_per_token\": 0
    }
  }")" || code=000
cat "$body"; echo
rm -f "$body"

case "$code" in
  2*) : ;;
  000) die "could not reach the LiteLLM admin API at $ADMIN_API (is the proxy on :${LITELLM_PORT}?)" ;;
  *) warn "registration returned HTTP $code -- update it with /model/update, or drop it first." ;;
esac

listed="$(curl -s -X GET "$MODELS_API" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  | python3 -c 'import sys,json; print(",".join(m["id"] for m in json.load(sys.stdin).get("data",[])))' 2>/dev/null || true)"
if [ -z "$listed" ]; then
  warn "could not list models (proxy down, bad key, or non-JSON reply) -- re-run to verify later"
else
  case ",${listed}," in
    *",${MODEL_NAME},"*) log "  OK: '$MODEL_NAME' is registered. proxy ids now: $listed" ;;
    *) die "'$MODEL_NAME' is NOT in the proxy model list (got: $listed)" ;;
  esac
fi
