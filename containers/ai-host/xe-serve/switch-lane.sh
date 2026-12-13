#!/usr/bin/env bash
# Card 1 runs ONE engine at a time. This script never starts or stops an engine
# (same rule as containers/ai-host/xestrata/switch-lane.sh, VLLM-039). It prints the
# steps and wires LiteLLM only when told to.
#
#   switch-lane.sh up             print the steps that move card 1 to xe-serve
#   switch-lane.sh down           print the steps that move card 1 back to Strata
#   switch-lane.sh register up    after :8095 answers: create/patch `qwen4`
#   switch-lane.sh register down  delete `qwen4`, so the lane is not routable
#   switch-lane.sh status         units, ports, card-1 groups
#
# A stopped lane must not stay routable.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LITELLM_ENV="$ROOT/containers/ai-host/litellm/.env"
XE_ENV="$HERE/.env"

log() { printf '%s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -f "$LITELLM_ENV" ] || die "missing $LITELLM_ENV"
set -a; . "$LITELLM_ENV"; set +a
[ -f "$XE_ENV" ] && { set -a; . "$XE_ENV"; set +a; }

LITELLM_PORT="${LITELLM_PORT:-4000}"
API="http://127.0.0.1:${LITELLM_PORT}"
PORT="${XE_SERVE_PORT:-8095}"

wait_http() { # <url> <seconds>
  local url="$1" end=$(( $(date +%s) + $2 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    if curl -sf -m 3 "$url" >/dev/null 2>&1; then return 0; fi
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
  local name="$1" id resp
  id="$(id_of "$name")"
  if [ -z "$id" ]; then log "'$name' is not registered"; return 0; fi
  resp="$(curl -s -X POST "$API/model/delete" \
    -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
    -d "{\"id\":\"$id\"}")"
  log "deleted '$name' ($id): $(printf '%s' "$resp" | head -c 160)"
}

manual_up() {
  cat <<EOF
Card 1 is one engine at a time. Swap it yourself, then wire the group.
This script does not stop or start engines.

  systemctl --user stop xestrata.service
  bash $HERE/switch-lane.sh register down   # qwen3.8-flash must stop routing
  systemctl --user start xe-serve.service
  # XeBit3 loads in about 1-2 minutes; wait for :$PORT, then:
  $HERE/switch-lane.sh register up
EOF
}

manual_down() {
  cat <<EOF
Card 1 is one engine at a time. Move it back yourself, then restore Strata.

  systemctl --user stop xe-serve.service
  bash $HERE/switch-lane.sh register down   # qwen4 must stop routing
  systemctl --user start xestrata.service
  # wait for :8095, then:
  bash $ROOT/containers/ai-host/xestrata/switch-lane.sh register up
EOF
}

register() {
  wait_http "http://127.0.0.1:${LITELLM_PORT}/health/readiness" 120 \
    || warn "LiteLLM is not ready; the group patch may fail"
  case "${1:-}" in
    up)
      wait_http "http://127.0.0.1:${PORT}/v1/models" 900 \
        || die "xe-serve did not answer on :$PORT (start it first: switch-lane.sh up)"
      bash "$HERE/register-with-litellm.sh"
      ;;
    down) delete_group qwen4 ;;
    *) die "usage: $0 register up|down" ;;
  esac
}

status() {
  systemctl --user is-active xe-serve xestrata vllm-qwen38-compact vllm-compact 2>/dev/null || true
  for p in "$PORT" 8010 8011; do
    curl -s -m 3 -o /dev/null -w "  :$p %{http_code}\n" "http://127.0.0.1:$p/v1/models" || true
  done
  python3 - "$ROOT/containers/ai-host/litellm/.env" "${LITELLM_PORT:-4000}" <<'PY'
import json, sys, urllib.request
env = {}
for line in open(sys.argv[1]):
    line = line.strip()
    if '=' in line and not line.startswith('#'):
        k, v = line.split('=', 1)
        env[k.strip()] = v.strip().strip('"').strip("'")
req = urllib.request.Request(
    'http://127.0.0.1:%s/model/info' % sys.argv[2],
    headers={'Authorization': 'Bear' + 'er ' + env.get('LITELLM_MASTER_KEY', '')})
with urllib.request.urlopen(req, timeout=30) as r:
    data = json.loads(r.read() or b'{}')
print('  groups:', ', '.join(sorted(m['model_name'] for m in data.get('data', []))))
PY
}

case "${1:-}" in
  up) manual_up ;;
  down) manual_down ;;
  register) register "${2:-}" ;;
  status) status ;;
  *) die "usage: $0 up|down|register up|register down|status" ;;
esac
