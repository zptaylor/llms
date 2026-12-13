#!/usr/bin/env bash
# Register the card-1 qwen4-w8 lane as the LiteLLM group `qwen4`.
#
# The name matters. dotfiles/pi-agent/agent/extensions/qwen38-vllm-thinking.js:16
# matches any model containing "qwen3.8" and sends presence_penalty: 1.5 on the
# non-thinking path (:30). The qwen4-w8 lane (Xenithium, qwen4-35b-a3b-w8) rejects
# non-default sampling penalties with a fail-closed HTTP 400 (same family as
# xe-serve v0.4.1+). `qwen4` never matches.
#
# The group is PINNED (no fallbacks): a Qwen4 request must never fall through to
# :8000 (VLLM-027). Idempotent: patches an existing row.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LITELLM_PORT="${LITELLM_PORT:-4000}"
API="http://127.0.0.1:${LITELLM_PORT}"
PORT="${QWEN4_W8_PORT:-8095}"
UPSTREAM="${UPSTREAM:-http://host.docker.internal:${PORT}/v1}"
NAME="${NAME:-qwen4}"
SERVED="${SERVED:-qwen4-35b-a3b-w8}"
WINDOW="${WINDOW:-524288}"
MAXOUT="${MAXOUT:-8192}"
MAXIN=$((WINDOW - MAXOUT))
MAXPAR="${MAXPAR:-1}"

log() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

if [ -z "${LITELLM_MASTER_KEY:-}" ] && [ -f "$ROOT/containers/ai-host/litellm/.env" ]; then
  # Source the env file so a quoted key is unquoted, not passed with literal quotes.
  set -a
  . "$ROOT/containers/ai-host/litellm/.env"
  set +a
fi
[ -n "${LITELLM_MASTER_KEY:-}" ] || die "LITELLM_MASTER_KEY is unset; set it in containers/ai-host/litellm/.env"

id_of() {
  curl -s -H "Authorization: Bearer $LITELLM_MASTER_KEY" "$API/model/info" \
    | python3 -c "import sys,json
d=json.load(sys.stdin)
for m in d.get('data',[]):
    if m.get('model_name')==\"$NAME\": print(m.get('model_info',{}).get('id','')); break" 2>/dev/null || true
}

# The payload is built in Python, not in inline shell interpolation, so no
# shell quoting can corrupt the JSON.
payload() {
  LITELLM_PAYLOAD_NAME="$NAME" LITELLM_PAYLOAD_SERVED="$SERVED" \
  LITELLM_PAYLOAD_UPSTREAM="$UPSTREAM" LITELLM_PAYLOAD_MAXIN="$MAXIN" \
  LITELLM_PAYLOAD_MAXOUT="$MAXOUT" LITELLM_PAYLOAD_MAXPAR="$MAXPAR" \
  python3 - <<'PY'
import json, os
g = os.environ.get
print(json.dumps({
    "model_name": g("LITELLM_PAYLOAD_NAME"),
    "litellm_params": {
        "model": "openai/" + g("LITELLM_PAYLOAD_SERVED"),
        # The OpenAI client inside LiteLLM raises OpenAIError when api_key is
        # absent, and the proxy returns HTTP 500 before the request is sent.
        # qwen4-w8 has no auth option, so this value is a placeholder and the
        # engine ignores the Authorization header.
        "api_key": "qwen4-w8-no-auth",
        "api_base": g("LITELLM_PAYLOAD_UPSTREAM"),
        "max_parallel_requests": int(g("LITELLM_PAYLOAD_MAXPAR")),
        "timeout": 1800,
        "stream_timeout": 1800,
        "num_retries": 1,
    },
    "model_info": {
        "max_input_tokens": int(g("LITELLM_PAYLOAD_MAXIN")),
        "max_output_tokens": int(g("LITELLM_PAYLOAD_MAXOUT")),
        "input_cost_per_token": 0,
        "output_cost_per_token": 0,
        "fallbacks": [],
    },
}))
PY
}

existing="$(id_of)"
if [ -n "$existing" ]; then
  log "'$NAME' already registered ($existing) - patching upstream/window/limits."
  resp="$(curl -s -X PATCH "$API/model/$existing/update" \
    -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
    -d "$(payload)")"
else
  log "registering '$NAME' -> $SERVED (window $WINDOW) ..."
  resp="$(curl -s -X POST "$API/model/new" \
    -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
    -d "$(payload)")"
fi
printf '%s\n' "$resp" | head -c 400; echo

rid="$(id_of)"
if [ -n "$rid" ]; then
  log "  registered row id: $rid"
else
  log "  WARNING: row not found in /model/info"
fi
