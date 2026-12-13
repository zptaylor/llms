#!/usr/bin/env bash
# Register the OpenCode Go models as pinned LiteLLM groups (`oc-*`).
#
# OpenCode Go is a subscription that serves OpenAI-compatible chat completions
# on https://opencode.ai/zen/go/v1. The key is the SOPS secret
# `opencode_api_key_fleet`; credentials.nix writes it into this dir's .env as
# OPENCODE_API_KEY and docker-compose passes it to the container.
#
# Only the chat-completions models are listed. The Go plan also carries
# responses-only (grok-4.7, gpt-6-luna) and messages-only (qwen3.8-max,
# minimax-m3) models; LiteLLM would need a different provider adapter for them.
# Check the live list with:
#   curl -s https://opencode.ai/zen/go/v1/models
#
# PINNED on purpose: no fallback in LiteLLM and none in config.yaml. A group
# names one exact upstream model, so a silent failover would answer as another
# model. Add a fallback only when the client does not care which model answers.
#
# Every Go request needs `x-opencode-session`. Without it the API returns 400
# MissingSessionID ("cannot be routed efficiently"). LiteLLM adds the fixed
# value below through litellm_params.extra_headers; reasonix, pi and hermes do
# not send the header themselves.
#
# Run on ai-host:  bash containers/ai-host/litellm/register-opencode.sh
set -euo pipefail

LITELLM_PORT="${LITELLM_PORT:-4000}"
API="http://127.0.0.1:${LITELLM_PORT}"
ADMIN_API="$API/model/new"
LIST_API="$API/v1/models"
# OpenAI-compatible endpoint of the Go plan. models.dev names the equivalent
# base https://opencode.ai/inference/go/openai/v1; both route to the same
# service. Keep the documented one.
OPENCODE_BASE="${OPENCODE_BASE:-https://opencode.ai/zen/go/v1}"

# name|upstream id|max input|max output|input $/1M|output $/1M|cache-read $/1M
# Windows come from GET /zen/go/v1/models; prices from models.dev (opencode-go).
# Prices are list prices: the Go plan bills usage against a monthly dollar cap.
ROWS=(
  "oc-deepseek-v4.1-flash|deepseek-v4.1-flash|1000000|384000|0.15|0.60|0.003"
  "oc-deepseek-v4-pro|deepseek-v4-pro|1000000|384000|0.66|1.98|0.022"
  "oc-glm-5.3|glm-5.3|1000000|131072|1.4|4.4|0.26"
  "oc-glm-5.3-flash|glm-5.3-flash|1000000|131072|0.15|0.5|0.03"
  "oc-kimi-k3|kimi-k3|1048576|1048576|3|15|0.3"
  "oc-mimo-v2.6-pro|mimo-v2.6-pro|1048576|131072|0.435|0.87|0.003625"
  "oc-longcat-2.5|longcat-2.5|1000000|262144|0.3|1.2|0.006"
)

log()  { printf '%s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -n "${LITELLM_MASTER_KEY:-}" ] || die "LITELLM_MASTER_KEY not set (export it or put it in the litellm .env)"
command -v curl >/dev/null 2>&1 || die "curl required"
command -v python3 >/dev/null 2>&1 || die "python3 required"
[ -n "${OPENCODE_API_KEY:-}" ] || warn "OPENCODE_API_KEY is not set here; the container still needs it in its env (docker-compose .env)"

curl -sf -m 10 "$OPENCODE_BASE/models" >/dev/null \
  || warn "$OPENCODE_BASE/models is not reachable (check the outbound network)"

existing="$(curl -s -X GET "$LIST_API" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  | python3 -c 'import sys,json; print("\n".join(m["id"] for m in json.load(sys.stdin).get("data",[])))' 2>/dev/null || true)"

# per_token <price per 1M> -> JSON number for LiteLLM's cost fields.
per_token() { awk -v p="$1" 'BEGIN { printf "%.10g", p / 1000000 }'; }

for row in "${ROWS[@]}"; do
  IFS='|' read -r name upstream ctx maxout in_cost out_cost cache_cost <<< "$row"

  if printf '%s\n' "$existing" | grep -qx "$name"; then
    log "'$name' already registered — leaving it unchanged (delete via /model/delete to re-point it)."
    continue
  fi

  log "registering pinned group '$name' -> openai/$upstream ..."
  resp="$(curl -s -X POST "$ADMIN_API" \
    -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
    -H 'Content-Type: application/json' \
    -d "{
      \"model_name\": \"$name\",
      \"litellm_params\": {
        \"model\": \"openai/$upstream\",
        \"api_base\": \"$OPENCODE_BASE\",
        \"api_key\": \"os.environ/OPENCODE_API_KEY\",
        \"extra_headers\": {\"x-opencode-session\": \"litellm-proxy\"},
        \"timeout\": 900,
        \"stream_timeout\": 900,
        \"num_retries\": 2
      },
      \"model_info\": {
        \"mode\": \"chat\",
        \"max_input_tokens\": $ctx,
        \"max_output_tokens\": $maxout,
        \"input_cost_per_token\": $(per_token "$in_cost"),
        \"output_cost_per_token\": $(per_token "$out_cost"),
        \"cache_read_input_token_cost\": $(per_token "$cache_cost"),
        \"supports_function_calling\": true,
        \"supports_reasoning\": true,
        \"fallbacks\": []
      }
    }")"
  echo "$resp"
done

log ""
log "verify (one cheap completion through the proxy):"
# Verify on a model that is not region-gated. The two DeepSeek ids need the org
# region set to Global in the OpenCode console.
curl -s -X POST "$API/v1/chat/completions" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"oc-glm-5.3-flash","messages":[{"role":"user","content":"Reply with exactly: PROXY-OK"}],"max_tokens":64}' \
  | python3 -c 'import sys,json; d=json.load(sys.stdin); print("  ", d["choices"][0]["message"]["content"] if "choices" in d else d)' \
  || warn "  (completion failed — check OPENCODE_API_KEY in the container env and: podman logs litellm-ai-host | tail -40)"

log ""
log "done. All 'oc-*' groups are pinned: no fallback to another model."
