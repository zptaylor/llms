#!/usr/bin/env bash
# Register the Inkling-2-Mini route with LiteLLM as its own model group.
#
# Current lane assignment (2026-11-27): card 0 = Inkling-2-Mini (:8000),
# card 1 = xestrata / qwen3.8-flash. The card-1 twin row is opt-in:
#   LANE=both ./register-with-litellm.sh   (adds the :8011 row too)
#
# local_models.py has the exact group entry, so the hermes/config.yaml fallback
# maps exist; no DB edit is needed for /model serving: the engine serves
# --served-model-name /model. The proxy is bridge-networked, so the engine
# address from the proxy's side is http://host.docker.internal:$PORT/v1
# (127.0.0.1 inside the litellm container is NOT the host).
set -euo pipefail

ADMIN_TOKEN="${LITELLM_ADMIN_TOKEN:-${LITELLM_MASTER_KEY:-}}"
[ -n "${ADMIN_TOKEN}" ] || { echo "set LITELLM_ADMIN_TOKEN (or LITELLM_MASTER_KEY)"; exit 1; }
PROXY="http://127.0.0.1:${LITELLM_PORT:-4000}"

CARD0_PORT="${CARD0_PORT:-8000}"
CARD1_PORT="${CARD1_PORT:-8011}"
GROUP="${GROUP:-inkling2-mini}"
CARD1_ID="${CARD1_ID:-inkling2-mini-card1}"
LANE="${LANE:-card0}"

WINDOW="${WINDOW:-262144}"
MAX_INPUT=$(( WINDOW - 8192 ))

register() {
  local NAME="$1"
  local PORT="$2"
  NAME="$NAME" PORT="$PORT" ADMIN_TOKEN="$ADMIN_TOKEN" \
  WINDOW="$WINDOW" MAX_INPUT="$MAX_INPUT" PROXY="$PROXY" python3 - <<'PY'

import json, os, sys, urllib.request
name = os.environ.get("NAME", "")
port = os.environ.get("PORT", "")
admin = os.environ.get("ADMIN_TOKEN", "")
window = os.environ.get("WINDOW", "")
maxin = int(os.environ.get("MAX_INPUT", "0"))
proxy = os.environ.get("PROXY", "http://127.0.0.1:4000")
mi = dict(max_input_tokens=maxin, max_output_tokens=8192,
          max_context_window_tokens=int(window),
          input_cost_per_token=0, output_cost_per_token=0,
          cache_creation_token_cost=0, cache_read_token_cost=0)
body = json.dumps({
    "model_name": name,
    "litellm_params": dict(
        model="openai//model",
        api_base="http://host.docker.internal:" + port + "/v1",
        api_key=admin),
    "model_info": mi,
}).encode()
req = urllib.request.Request(proxy + "/model/new", data=body, headers={
    "Authorization": "Bearer " + admin,
    "Content-Type": "application/json"})
try:
    urllib.request.urlopen(req, timeout=20)
    print("posted", name, "-> host.docker.internal:" + port + "/v1 (window " + window + ")")
except Exception as e:
    msg = b""
    if hasattr(e, "read"):
        msg = e.read()[:200]
    print("FAIL", name, port, e, msg, file=sys.stderr)
    sys.exit(1)

PY
}

# Warn, never fail: an engine may be down while its rows stay registered.
probe() {
  local PORT="$1"
  if ! curl -sf "http://127.0.0.1:${PORT}/v1/models" >/dev/null; then
    echo "WARN: no engine answers http://127.0.0.1:${PORT}/v1/models yet;"
    echo "      its row registers anyway and resolves once the unit starts."
  fi
}

probe "${CARD0_PORT}"
register "${GROUP}" "${CARD0_PORT}"
if [ "${LANE}" = "both" ]; then
  probe "${CARD1_PORT}"
  register "${CARD1_ID}" "${CARD1_PORT}"
fi

IDS=$(curl -sf -H "Authorization: Bearer ${ADMIN_TOKEN}" "${PROXY}/v1/models" || true)
case "$IDS" in
  *"${GROUP}"*) ;;
  *) echo "verify failed: ${GROUP} not in the list"; exit 1 ;;
esac
if [ "${LANE}" = "both" ]; then
  case "$IDS" in
    *"${CARD1_ID}"*) ;;
    *) echo "verify failed: ${CARD1_ID} not in the list"; exit 1 ;;
  esac
  echo "registered: ${GROUP} and ${CARD1_ID}"
else
  echo "registered: ${GROUP} on the card-0 lane"
fi
