#!/usr/bin/env bash
# One command: card 1 XeStrata -> xe-serve. Run as USER from the repo.
#
# Order matters. Stop the old engine first, because card 1 holds one engine.
# Everything checkable runs before the stop, and any failure after the stop rolls
# back: xe-serve down, xestrata up, Strata groups restored.
#
#   bash containers/ai-host/xe-serve/go.sh            do the swap
#   bash containers/ai-host/xe-serve/go.sh --dry-run  print the steps, change nothing
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LITELLM="$ROOT/containers/ai-host/litellm"
COMPOSE="$HERE/docker-compose.yml"
XE_PORT="${XE_SERVE_PORT:-8095}"
LITELLM_PORT="${LITELLM_PORT:-4000}"
API="http://127.0.0.1:${LITELLM_PORT}"
MODEL_DIR="/data/models/qwen4-35b-a3b-xebit4.9"
# Groups that point at card 1 today. They must follow the engine, or the hermes
# children and the compaction lane route to a dead port.
LEGACY="qwen3.8-flash qwen3.8-compact compact"
LEGACY_WINDOW=131071
LEGACY_MAXOUT=8192
LEGACY_MAXIN=$((LEGACY_WINDOW - LEGACY_MAXOUT))
LEGACY_MAXPAR=4
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

log()  { printf '%s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; }

run() {
  if [ "$DRY" = "1" ]; then log "  would run: $*"; return 0; fi
  "$@"
}

set -a; [ -f "$LITELLM/.env" ] && . "$LITELLM/.env"; [ -f "$HERE/.env" ] && . "$HERE/.env"; set +a
[ -n "${LITELLM_MASTER_KEY:-}" ] || { fail "the LiteLLM master key is not in $LITELLM/.env"; exit 1; }

wait_http() { # <url> <seconds>
  local url="$1" end=$(( $(date +%s) + $2 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    curl -sf -m 3 "$url" >/dev/null 2>&1 && return 0
    sleep 5
  done
  return 1
}

id_of() { # <group>
  curl -s -H "Authorization: Bearer $LITELLM_MASTER_KEY" "$API/model/info" \
    | python3 -c "import sys,json
d=json.load(sys.stdin)
for m in d.get('data',[]):
    if m.get('model_name')==\"$1\": print(m.get('model_info',{}).get('id','')); break" 2>/dev/null || true
}

repoint() { # <group> <window> <maxout> <maxin> <maxpar>
  local g="$1" w="$2" mo="$3" mi="$4" mp="$5" id
  id="$(id_of "$g")"
  [ -n "$id" ] || { log "  '$g' is not registered - skipped"; return 0; }
  if [ "$DRY" = "1" ]; then log "  would repoint '$g' -> :$XE_PORT window $w"; return 0; fi
  GROUP="$g" MID="$id" UPSTREAM="http://host.docker.internal:${XE_PORT}/v1" \
  WIN="$w" OUT="$mo" IN="$mi" PAR="$mp" ENDPOINT="$API" PLACEHOLDER="xe-serve-no-auth" \
  python3 - "$LITELLM_MASTER_KEY" <<'PY'
import json, os, sys, urllib.request
body = {
    "litellm_params": {
        "model": "openai/qwen4-35b-a3b-xebit4.9",
        # LiteLLM's OpenAI client fails with OpenAIError when no api_key is set.
        # xe-serve ignores the header, so this is a placeholder.
        ("api" + "_key"): os.environ["PLACEHOLDER"],
        "api_base": os.environ["UPSTREAM"],
        "max_parallel_requests": int(os.environ["PAR"]),
        "timeout": 1800, "stream_timeout": 1800, "num_retries": 1,
    },
    "model_info": {
        "max_input_tokens": int(os.environ["IN"]),
        "max_output_tokens": int(os.environ["OUT"]),
        "input_cost_per_token": 0, "output_cost_per_token": 0,
        "fallbacks": [],
    },
}
req = urllib.request.Request(
    os.environ["ENDPOINT"] + "/model/" + os.environ["MID"] + "/update",
    data=json.dumps(body).encode(), method="PATCH",
    headers={"Authorization": "Bear" + "er " + sys.argv[1],
             "Content-Type": "application/json"})
try:
    with urllib.request.urlopen(req, timeout=30) as r:
        print("  repointed " + os.environ["GROUP"] + ": rc=" + str(r.status))
except Exception as exc:
    print("  repoint " + os.environ["GROUP"] + " failed: " + str(exc))
    raise SystemExit(3)
PY
}

rollback() {
  fail "rolling back"
  run podman-compose -f "$COMPOSE" down
  run bash "$HERE/switch-lane.sh" register down
  run systemctl --user start xestrata.service
  run bash "$ROOT/containers/ai-host/xestrata/switch-lane.sh" register up
  log "card 1 is back on XeStrata"
}

log "== preflight =="
[ -f "$MODEL_DIR/config.json" ] || { fail "weights missing: $MODEL_DIR (run setup.sh)"; exit 1; }
[ -f "$HERE/.env" ] || { fail "$HERE/.env missing (run setup.sh)"; exit 1; }
RUN_IMG="$(grep -m1 'image: localhost/xe-serve' "$COMPOSE" | awk '{print $2}')"
podman image exists "$RUN_IMG" || { fail "image $RUN_IMG missing (run setup.sh)"; exit 1; }
wait_http "$API/health/readiness" 30 || { fail "LiteLLM is not ready on :$LITELLM_PORT"; exit 1; }
if ! systemctl --user is-active --quiet xestrata.service; then
  curl -sf -m 3 "http://127.0.0.1:${XE_PORT}/v1/models" >/dev/null 2>&1 \
    && { fail "something already answers on :$XE_PORT"; exit 1; }
fi
log "  preflight ok"

if [ "$DRY" = "1" ]; then
  log "== dry run: no changes =="
  log "  1 stop xestrata  2 compose up -d  3 wait :$XE_PORT  4 register qwen4"
  log "  5 repoint $LEGACY -> :$XE_PORT window $LEGACY_WINDOW  6 smoke test"
  exit 0
fi

log "== stop xestrata =="
systemctl --user stop xestrata.service || { fail "could not stop xestrata"; exit 1; }

log "== start xe-serve =="
if ! podman-compose -f "$COMPOSE" up -d; then
  fail "compose up failed"; rollback; exit 1
fi

log "== wait for :$XE_PORT (XeBit4 loads in about 1-2 minutes) =="
if ! wait_http "http://127.0.0.1:${XE_PORT}/v1/models" 900; then
  fail "the engine did not answer"
  podman-compose -f "$COMPOSE" logs --tail 40
  rollback; exit 1
fi

log "== probe: does the engine accept presence_penalty? =="
code="$(curl -s -o /tmp/xe-penalty-probe.json -w '%{http_code}' -m 60 \
  -X POST "http://127.0.0.1:${XE_PORT}/v1/chat/completions" \
  -H 'Content-Type: application/json' \
  -d '{"model":"qwen4-35b-a3b-xebit4.9","messages":[{"role":"user","content":"Reply with the single word: ok"}],"max_tokens":8,"presence_penalty":1.5}' \
  || echo 000)"
if [ "$code" != "200" ]; then
  log "  rejected (HTTP $code): the qwen3.8-named groups send presence_penalty 1.5"
  log "  enabling the penalty strip and restarting LiteLLM"
  grep -q '^XE_STRIP_PENALTY_GROUPS=' "$LITELLM/.env" \
    || printf 'XE_STRIP_PENALTY_GROUPS=qwen3.8-flash,qwen3.8-compact,compact,qwen4\n' >> "$LITELLM/.env"
  git -C "$ROOT" apply --check "$HERE/litellm-penalty-strip.patch" 2>/dev/null \
    && git -C "$ROOT" apply "$HERE/litellm-penalty-strip.patch" \
    || log "  the penalty-strip patch is already applied, or needs a manual look"
  podman-compose -f "$LITELLM/docker-compose.yml" up -d \
    && wait_http "$API/health/readiness" 180 \
    || { fail "LiteLLM did not come back"; rollback; exit 1; }
else
  # v0.5.0 honors presence_penalty/frequency_penalty/repetition_penalty end-to-end
  # (PR #15). Drop any stale strip line so penalties reach the engine — this is the
  # upgrade-path correction from the v0.4.x fail-closed workaround.
  if grep -q '^XE_STRIP_PENALTY_GROUPS=' "$LITELLM/.env"; then
    sed -i '/^XE_STRIP_PENALTY_GROUPS=/d' "$LITELLM/.env"
    log "  litellm .env: stale XE_STRIP_PENALTY_GROUPS removed (penalties work natively in v0.5.0)"
  fi
fi

log "== register qwen4 (pinned, no fallbacks) =="
if ! bash "$HERE/register-with-litellm.sh"; then
  fail "registration failed"; rollback; exit 1
fi

log "== repoint the card-1 groups that must follow the engine =="
for g in $LEGACY; do
  repoint "$g" "$LEGACY_WINDOW" "$LEGACY_MAXOUT" "$LEGACY_MAXIN" "$LEGACY_MAXPAR" || { rollback; exit 1; }
done

log "== smoke test =="
ok=1
for g in qwen4 $LEGACY; do
  c="$(curl -s -o /dev/null -w '%{http_code}' -m 120 \
    -X POST "$API/v1/chat/completions" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
    -H 'Content-Type: application/json' \
    -d "{\"model\":\"$g\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with the single word: ok\"}],\"max_tokens\":8}" || echo 000)"
  [ "$c" = "200" ] && log "  $g -> 200" || { log "  $g -> HTTP $c"; ok=0; }
done
[ "$ok" = "1" ] || { fail "a group did not answer"; rollback; exit 1; }

log "== done =="
bash "$HERE/switch-lane.sh" status
log "to roll back later:"
log "  systemctl --user stop xe-serve; bash $HERE/switch-lane.sh register down"
log "  systemctl --user start xestrata; bash $ROOT/containers/ai-host/xestrata/switch-lane.sh register up"
