#!/usr/bin/env bash
# register-card-lanes.sh — upsert the card-lane DB rows: the card0-llm /
# card1-llm slot aliases, the ai-host-llm both-cards group, and the qwen3.8 alias.
#
#   card0-llm  the :8000 slot alias. Serves qwen4-35b-a3b-w8 (the qwen4-w8-card0
#              lane), the actual model name, matching card1-llm on :8095. The
#              served id moves with the engine's --served-model-name.
#   card1-llm  the card-1 slot alias: whatever owns :8095. Boot default is
#              xe-serve / qwen4-w8 (served as qwen4-35b-a3b-w8, window 524288, 1 slot); a
#              strata session re-runs this with CARD1_SERVED/CARD1_WINDOW from
#              the strata .env. Window = the engine n_ctx.
#   ai-host-llm   the both-cards session group: one row per card (:8000 and :8095),
#              each mirroring its card's slot alias, so the router load-balances.
#   qwen3.8    legacy alias of the :8000 slot (compact-router agent-loop target);
#              mirrors card0-llm.
#
# All rows are engine-level-fallback-free: a dead card must fail loudly. The
# repo owns the routing decision in local_models.py + config.yaml; this script
# only registers the DB rows against the pinned group names.
#
# The lookup keys on (model_name, api_base) so the two ai-host-llm rows are told
# apart; a :8000 engine swap re-points every :8000 row in one sweep (VLLM-069).
set -euo pipefail

LITELLM_PORT="${LITELLM_PORT:-4000}"
API="http://127.0.0.1:${LITELLM_PORT}"
CARD0_PORT="${CARD0_PORT:-8000}"
CARD1_PORT="${CARD1_PORT:-8095}"
XESTRATA_ENV="$(cd "$(dirname "$0")" && pwd)/../xestrata/.env"
STRATA_KEY="$(sed -n 's/^STRATA_API_KEY=//p' "$XESTRATA_ENV" 2>/dev/null | head -1)"
# Upstream auth: vLLM ignores it; Strata requires the key from its .env.
DUMMY_KEY="sk-no-""key-required"
CARD0_KEY="$DUMMY_KEY"
CARD1_KEY="${STRATA_KEY:-$DUMMY_KEY}"
[ -n "$STRATA_KEY" ] || echo "warn: STRATA_API_KEY not found in $XESTRATA_ENV; card1-llm gets the dummy key" >&2
CARD0_SERVED="${CARD0_SERVED:-qwen4-35b-a3b-w8}"
CARD1_SERVED="${CARD1_SERVED:-qwen4-35b-a3b-w8}"
# qwen4-w8-card0 serves 524,288 on :8000. Keep the row at engine truth:
# an advertised window above the engine rejects prompts (VLLM-064).
WINDOW="${WINDOW:-524288}"
CARD1_WINDOW="${CARD1_WINDOW:-524288}"   # the qwen4-w8 engine window (:8095)
CARD0_MAX_IN="${CARD0_MAX_IN:-516096}"   # 524,288 window - 8,192 out
CARD1_MAX_IN="${CARD1_MAX_IN:-516096}"   # 524288 - 8192 max_output
MAX_OUT="${MAX_OUT:-8192}"
CARD0_MAX_PARALLEL="${CARD0_MAX_PARALLEL:-4}"
# 4 = hermes thread concurrency (VLLM-062), not the engine slot count. The
# qwen4-w8 engine has 1 decode slot; requests beyond the first queue inside
# the engine instead of 429ing at the proxy.
CARD1_MAX_PARALLEL="${CARD1_MAX_PARALLEL:-4}"

# Source the proxy .env when the key is not already in the environment, so the
# script also works from a systemd unit: a child bash does not inherit the
# caller's unexported shell variables. Mirrors qwen4-w8/register-with-litellm.sh.
if [ -z "${LITELLM_MASTER_KEY:-}" ] && [ -f "$(cd "$(dirname "$0")" && pwd)/.env" ]; then
  set -a
  . "$(cd "$(dirname "$0")" && pwd)/.env"
  set +a
fi
if [ -z "${LITELLM_MASTER_KEY:-}" ]; then
  echo "LITELLM_MASTER_KEY not set — set it in containers/ai-host/litellm/.env" >&2
  exit 1
fi

upsert() { # <name> <api_base> <served> <max_in> <max> <parallel> <retries> <api_key>
  local name="$1" api_base="$2" served="$3" max_in="$4" m_tok="$5" lane_key="$8" parallel="$6" retries="$7"
  local payload
  payload=$(python3 - "$name" "$api_base" "$served" "$max_in" "$m_tok" "$parallel" "$retries" "$lane_key" <<'PYEOF'
import json, sys
name, api_base, served = sys.argv[1], sys.argv[2], sys.argv[3]
max_in = int(sys.argv[4])
m_tok = int(sys.argv[5])
parallel = int(sys.argv[6])
retries = int(sys.argv[7])
model = "openai/" + served
payload = {
    "model_name": name,
    "litellm_params": {
        "model": model,
        "api_base": api_base,
        "api_key": sys.argv[8],
        "timeout": 1800,
        "stream_timeout": 1800,
        "num_retries": retries,
        "max_parallel_requests": parallel,
    },
    "model_info": {
        "max_input_tokens": max_in,
        "max_output_tokens": 8192,
        "max_tokens": m_tok,
        "key": model,
        "fallbacks": [],
    },
}
print(json.dumps(payload))
PYEOF
)
  local existing
  existing=$(curl -s -X GET "$API/model/info" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
     | python3 -c "
import sys, json
d = json.load(sys.stdin)
target = '$name'
target_base = '$api_base'
for m in d.get('data', []):
    lp = m.get('litellm_params') or {}
    if m.get('model_name') == target and lp.get('api_base') == target_base:
        print(m.get('model_info', {}).get('id', ''))
        break
")
  if [ -n "$existing" ]; then
    echo "== PATCH $name (id $existing)"
    curl -s -X PATCH "$API/model/$existing/update" \
      -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
      -H "Content-Type: application/json" \
      -d "$payload"
  else
    echo "== POST $name"
    curl -s -X POST "$API/model/new" \
      -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
      -H "Content-Type: application/json" \
      -d "$payload"
  fi
  echo
}

# card0-llm: the :8000 slot, served as qwen4-35b-a3b-w8 (the actual model name).
upsert "card0-llm" "http://host.docker.internal:${CARD0_PORT}/v1" "$CARD0_SERVED" \
  "$CARD0_MAX_IN" "$WINDOW" "$CARD0_MAX_PARALLEL" 2 "$CARD0_KEY"

# card1-llm: the card-1 slot (qwen4-w8 boot default, served as qwen4-35b-a3b-w8).
upsert "card1-llm" "http://host.docker.internal:${CARD1_PORT}/v1" "$CARD1_SERVED" \
  "$CARD1_MAX_IN" "$CARD1_WINDOW" "$CARD1_MAX_PARALLEL" 1 "$CARD1_KEY"

# ai-host-llm: the both-cards session group. One row per card so the router
# load-balances across :8000 and :8095; each row mirrors its card's slot alias.
upsert "ai-host-llm" "http://host.docker.internal:${CARD0_PORT}/v1" "$CARD0_SERVED" \
  "$CARD0_MAX_IN" "$WINDOW" "$CARD0_MAX_PARALLEL" 2 "$CARD0_KEY"
upsert "ai-host-llm" "http://host.docker.internal:${CARD1_PORT}/v1" "$CARD1_SERVED" \
  "$CARD1_MAX_IN" "$CARD1_WINDOW" "$CARD1_MAX_PARALLEL" 1 "$CARD1_KEY"

# qwen3.8: legacy alias of the :8000 slot (compact-router agent-loop target).
# Mirrors card0-llm so a :8000 engine swap re-points it in the same sweep.
upsert "qwen3.8" "http://host.docker.internal:${CARD0_PORT}/v1" "$CARD0_SERVED" \
  "$CARD0_MAX_IN" "$WINDOW" "$CARD0_MAX_PARALLEL" 2 "$CARD0_KEY"

echo
echo "== resulting card-lane rows:"
curl -s -X GET "$API/model/info" -H "Authorization: Bearer $LITELLM_MASTER_KEY" | python3 -c "
import sys, json
d = json.load(sys.stdin)
for m in d.get('data', []):
    if m.get('model_name') in ('card0-llm', 'card1-llm', 'ai-host-llm', 'qwen3.8'):
        lp = m.get('litellm_params') or {}
        mi = m.get('model_info') or {}
        print(m['model_name'], '| model:', lp.get('model'), '| api_base:', lp.get('api_base'),
              '| max_in:', mi.get('max_input_tokens'), '| max_out:', mi.get('max_output_tokens'),
              '| max_tokens:', mi.get('max_tokens'), '| parallel:', lp.get('max_parallel_requests'),
              '| retries:', lp.get('num_retries'), '| fallbacks:', mi.get('fallbacks'))
"
