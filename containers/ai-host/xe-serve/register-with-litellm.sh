#!/usr/bin/env bash
# Register the card-1 xe-serve lane as the LiteLLM group `qwen4`.
#
# The name matters. dotfiles/pi-agent/agent/extensions/qwen38-vllm-thinking.js:16
# matches any model containing "qwen3.8" and sends presence_penalty: 1.5 on the
# non-thinking path (:30). xe-serve v0.4.1+ rejects non-default sampling
# penalties with a fail-closed HTTP 400. `qwen4` never matches.
#
# The group is PINNED (no fallbacks): a Qwen4 request must never fall through to
# :8000 (VLLM-027). Idempotent: patches an existing row.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LITELLM_PORT="${LITELLM_PORT:-4000}"
API="http://127.0.0.1:${LITELLM_PORT}"
PORT="${XE_SERVE_PORT:-8095}"
UPSTREAM="${UPSTREAM:-http://host.docker.internal:${PORT}/v1}"
NAME="${NAME:-qwen4}"
SERVED="${SERVED:-qwen4-35b-a3b-xebit4.9}"
WINDOW="${WINDOW:-131071}"
MAXOUT="${MAXOUT:-24576}"
MAXIN=$((WINDOW - MAXOUT))
MAXPAR="${MAXPAR:-4}"

log() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

if [ -z "${LITELLM_MASTER_KEY:-}" ] && [ -f "$ROOT/containers/ai-host/litellm/.env" ]; then
  LITELLM_MASTER_KEY="$(grep -h '^LITELLM_MASTER_KEY=' "$ROOT/containers/ai-host/litellm/.env" | cut -d= -f2-)"
fi
[ -n "${LITELLM_MASTER_KEY:-}" ] || die "LITELLM_MASTER_KEY is unset; set it in containers/ai-host/litellm/.env"

id_of() {
  curl -s -H "Authorization: Bearer $LITELLM_MASTER_KEY" "$API/model/info" \
    | python3 -c "import sys,json
d=json.load(sys.stdin)
for m in d.get('data',[]):
    if m.get('model_name')==\"$NAME\": print(m.get('model_info',{}).get('id','')); break" 2>/dev/null || true
}

# The payload is built in Python, not in a heredoc, so no shell interpolation can
# break the JSON quoting.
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
        # xe-serve has no auth option, so this value is a placeholder and the
        # engine ignores the Authorization header.
        "api_key": "xe-serve-no-auth",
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
  log "registering '$NAME' -> $UPSTREAM (window $WINDOW) ..."
  resp="$(curl -s -X POST "$API/model/new" \
    -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
    -d "$(payload)")"
fi
printf '%s\n' "$resp" | head -c 400; echo

curl -s "$API/v1/models" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  | python3 -c 'import sys,json; print("  listed:" if any(m["id"]=="'$NAME'" for m in json.load(sys.stdin).get("data",[])) else "  NOT listed", "'$NAME'")'
