<!-- Summary: LiteLLM proxy on :4000 - DB model registry, required env keys, Redis cache, client wiring, and notes. -->
<!-- Map: 1-6 proxy, 7-25 model groups, 26-37 NVIDIA rows, 38-46 vLLM quirk, 47-62 model DB, 63-74 setup/keys, 75-90 redis/cache, 91+ client wiring & notes. -->
# LiteLLM proxy (port 4000)

OpenAI-compatible router in front of the local vLLM/llama.cpp servers and
cloud providers. All clients (pi, opencode, hermes-agent, copilot clients)
talk to this proxy; they never hit the engines directly.

**Model names live in the PostgreSQL database, not in YAML**
(`model_list: []` in `config.yaml`; `store_model_in_db: true`). The table
below is the reference set that must be present in the DB; exact
`litellm_params` to seed it are in `TODOS.md` next to this file.

## Model groups (what a client can name)

| Name | Resolves to | Purpose |
|---|---|---|
| `ai-host-llm` | trial D2=C: card1 only — `:8095` (qwen4-w8); the `:8000` row is BLOCKED (Glimmer) | **the default session group.** During the Glimmer trial (SIM-021) it resolves to the card-1 lane only. Rollback restores the :8000 row (qwen4-w8-card0) and the router load-balances across both cards. Registered by `register-card-lanes.sh` |
| `card0-llm` | slot alias: whatever owns `:8000` (trial: Muse Glimmer 1.5, `muse-glimmer-1.5-30b`) | **pinned** primary. Trial: 1,040,384 input + 8,192 output = the 1,048,576 window, cap 1 (batch-1 engine truth). Rollback (qwen4-w8-card0): 516,096 input + 8,192 output = the 524,288 window; escalates to `card1-llm` on an oversized prompt; a down engine otherwise surfaces the real error |
| `card1-llm` | slot alias: whatever owns `:8095` (qwen4-w8 serves `qwen4-35b-a3b-w8`) | card-1 lane, live since 2026-12-12; 524,288 window. `COMPACT_MODEL` and a `SMALL_GROUPS` member; falls back to `card0-llm`. Registered by `register-card-lanes.sh` |
| `qwen3.8` | legacy alias of the `:8000` slot (trial D2=C: re-pointed to `:8095` Qwen4) | compact-router agent-loop target; mirrors the slot alias. Rollback restores the :8000 mirror; escalation to `card1-llm` on an oversized prompt (VLLM-064) |
| `qwen4` | card-1 lane register-script default (`qwen4-w8/register-with-litellm.sh`) | the card-1 sessions group; `card1-llm` is the stable slot alias. Not a `PRIMARY_GROUPS` member |
| `qwen3.8-compact` | EXL3 `:8010` (`vllm-qwen3.8-compact`, on demand) | hermes summariser + two children; pinned, no fallback |
| `qwen3.8-flash` | xestrata `:8095` (on demand) | 262,144 window; registered only while the lane runs |
| `HOST-Z-llm` | HOST-Z llama.cpp — **HOST-Z is a SEPARATE MACHINE** (off-fleet tailnet laptop, RTX 3050 4 GB, not ai-host); default lane LFM2.5-24B-A2B `:8014` since 2026-12-14; qwen4 `:8011` on demand | pinned, no fallback; register from ai-host over the tailnet IP |
| `hermes` | hermes-agent gateway `:8001` | **pinned** second-brain agent. Registered by `register-hermes.sh`, no fallback in either direction |
| `copilot-*` | github_copilot (enterprise) | orchestrator tier; **not registered** — run `register-copilot-orchestrator.sh` first |
| `oc-deepseek-v4.1-flash` | OpenCode Go `deepseek-v4.1-flash` | 1M ctx. Cheap coding lane |
| `oc-deepseek-v4-pro` | OpenCode Go `deepseek-v4-pro` | 1M ctx. Strongest DeepSeek lane |
| `oc-glm-5.3` / `oc-glm-5.3-flash` | OpenCode Go | 1M ctx. Full model and fast model |
| `oc-kimi-k3` | OpenCode Go | 1M ctx. Default of the `oc-*` set |
| `oc-mimo-v2.6-pro` | OpenCode Go | 1M ctx |
| `oc-longcat-2.5` | OpenCode Go | 1M ctx. Cheap long-context lane |

Removed 2026-12-12 as a full duplicate: `inkling2-mini` (identical `:8000` `/model` upstream and caps as `qwen3.8`/`card0-llm`; engine-named rows retire in favour of the slot aliases). Caution: re-running `containers/ai-host/vllm-inkling2-mini/register-with-litellm.sh` re-creates the row.


Removed because no backend answered or nothing used them: `oc-kimi-k2.7-code` (dropped from the OpenCode Go plan, 2026-12-12), and 2026-11-14:
`hermes-3-8b`, `orchestrator`, `HOST-B`, `auto`, `free` and its `*-free` names,
`deepseek`, `deepseek-reasoner`, `deepseek-flash`, `deepseek-pro`,
`openrouter`, the eight `nv-*` rows, `summarizer`, `nex-n2.5-mini`.
The GTX 1070 is gone, the DeepSeek and NVIDIA keys answer with
`AuthenticationError`, :8011 is down, and `auto`/`free` were never DB rows.

The **primary** groups (`card0-llm`, `ai-host-llm` in `PRIMARY_GROUPS`) and the
`qwen3.8` alias carry a `context_window_fallbacks` entry: an oversized prompt
escalates to `card1-llm` on the other card. `card1-llm` (`COMPACT_MODEL`) carries
a plain `fallbacks` entry to `card0-llm`. The tables are authoritative in
`local_models.py` (`CONTEXT_WINDOW_FALLBACKS`, `FALLBACKS`) — the
callbacks/compressor derive from them and `scripts/gen-model-group-config.py
--check` guards `config.yaml` against drift.

The entry **must exist for every nameable group**: the router matches by exact
string equality on the group name (`litellm/router.py:6960`), so a group with no
key silently re-raises the HTTP 400 (log tell: `Received Model Group=<name>`).

Both B70 cards now run qwen4-w8 at a 524,288 window with one decode slot each
(`XEN_SLOTS=1`). `ai-host-llm` spans both cards at that window already, so its
`card1-llm` escalation is a formality (same window), not extra headroom. Real
oversize protection is pi's `contextWindow` plus the compression hook.

Keep in mind: a prompt that *fits* but leaves no room for output does not 400 —
it comes back as `finish_reason=length` with ~1 token, which truncates tool
calls — so keep pi's `compaction.reserveTokens` conservative as well.

The `free` router fans out to the `*-free` rows (`glm-5.2-free`,
`gemma-4-31b-free`, `inkling-free`, `nemotron-super-free`, `gpt-oss-20b-free`);
the exact top-5 is refreshed when OpenRouter's free lineup changes (curl the
models API, pick the top-5 by quality, update the DB row).

## OpenCode Go (`oc-*`)

OpenCode Go is a paid subscription. It serves OpenAI-compatible chat
completions on `https://opencode.ai/zen/go/v1`. LiteLLM calls it with the SOPS
key `opencode_api_key`, which reaches the container as `OPENCODE_API_KEY`.

- Register the groups: `bash register-opencode.sh`. The script is idempotent.
- The strip is **pinned**: each `oc-*` group names one upstream model. No group
  has a fallback, in the DB or in `config.yaml`. A failover would answer as a
  different model.
- The list holds the 8 chat-completions models in use. The Go plan also serves
  responses-only models (`grok-4.7`, `gpt-6-luna`) and messages-only models
  (`qwen3.8-max`, `minimax-m3`). LiteLLM needs another adapter for those.
  Refresh the upstream list with `curl -s https://opencode.ai/zen/go/v1/models`.
- Rows carry list prices from models.dev. Go bills usage against a monthly
  dollar cap, so LiteLLM spend shows how much of the cap a session used.
- Clients cap their own window at 262,144 tokens. Upstream windows reach 1M.
  The cap bounds the cost of one turn.
- OpenCode requires `x-opencode-session` on every Go request. Without it the
  API returns `400 MissingSessionID`. LiteLLM adds the fixed value
  `x-opencode-session: litellm-proxy` through `litellm_params.extra_headers` on
  each row. reasonix, pi and hermes do not send the header themselves.
- The two `oc-deepseek-*` ids need the org region set to **Global** in the
  OpenCode console (`console/settings/privacy#regions`). Other regions get
  `400 invalid_request_error` even with a valid key. The other six ids serve
  from the default region.

## Model store (database)

- **Container DNS:** rootless aardvark (`10.x.x.x`) resolves compose service
  names but its cached upstream goes stale when the host's resolver changes
  (Tailscale MagicDNS). The symptom is `socket.gaierror: [Errno -3] Temporary
  failure in name resolution` for every cloud model while local names still
  work. The compose pins `dns: [10.x.x.x, 100.x.x.x]` so both internal
  names and external APIs resolve; do not drop either entry.
- **Add/update/delete models:** `POST /model/new`, `/model/update`,
  `/model/delete` (or the Admin UI at `/ui`), e.g.
  `curl -X POST http://localhost:4000/model/new -H 'Authorization: Bearer $LITELLM_MASTER_KEY' -H 'Content-Type: application/json' -d '{...}'`.
- All **local-only** groups (`card0-llm`, `ai-host-llm`, `card1-llm`, `qwen3.8`,
  the pinned aliases) intentionally have **no cloud fallback** — a local
  request can never be routed to a remote model.
- Fallback routing between groups (e.g. `card1-llm`: `card0-llm`) is DB-managed
  and must stay in sync with `config.yaml` `fallbacks:` + `custom_callbacks.py`
  `_FALLBACK_OVERRIDES`. The value must be a **list**; a mapping there is
  malformed and makes `GET /fallback/<group>` 500 (a stale
  `hermes: {request_timeout: 5}` entry did exactly that — and `hermes` is pinned
  now, so it has no entry at all). `scripts/test-support/test-hermes-agent-wiring.py`
  guards both.

## Setup

```bash
# .env needs LITELLM_MASTER_KEY, HERMES_API_KEY and OPENCODE_API_KEY. The
# DeepSeek, NVIDIA and OpenRouter keys were retired with their model groups on
# 2026-11-14; a new cloud group needs its own key in this file and a container
# recreate. credentials.nix writes the SOPS keys at home activation.
podman-compose up -d
```

## Master key

The master key is generated once and kept in SOPS as `pi_litellm_api_key`.
Home activation writes it to `.env` as `LITELLM_MASTER_KEY`; compose passes it
to the container. Clients use the same value as `LITELLM_API_KEY`.

Retrieve it from the proxy, never from a file in git:

```bash
grep '^LITELLM_MASTER_KEY=' containers/ai-host/litellm/.env | cut -d= -f2-
podman exec litellm-ai-host printenv LITELLM_MASTER_KEY
```

Rotate it only by changing `pi_litellm_api_key` in SOPS. Then restart
`litellm.service` and every client that uses the key.

## Redis cache

A `redis` service (`litellm-redis`) runs in the compose network as LiteLLM's
cache backend (`litellm_settings.cache: true` + `cache_params: {type: redis,
host: redis, port: 6379, db: 0}`). It is internal-only (not published) and
persists AOF data to `./redis-data` (gitignored). The litellm container waits
on the redis healthcheck via `depends_on`.

## Output cap (per-request, from the live KV pool)

`output_cap.py` plus the pre-call hook in `custom_callbacks.py` bound every
request that resolves to the `:8000` engine (`local_models.is_primary_group`).
The engine does not bound output itself and no client sets `max_tokens`
consistently, so one runaway generation holds the whole pool and preempts
everything behind it — measured 2026-10-13: two requests decoded at ~38 tok/s
for hours with `request_success_total` frozen, which the 20 s pressure probe
calls OK on every tick.

At request time the proxy reads the pool from the engine's own metrics
(`vllm:cache_config_info{kv_cache_size_tokens=…}`, memoized 2 s) and tokenizes
the prompt through `/tokenize` (never estimated, and **including the `tools`
schemas** — the engine counts them; a budget built without them lands over the
window: 62 vs 4,159 tokens for the same messages with a 19,788-byte tools array,
which answered four hermes requests with `ContextWindowExceededError` on
2026-10-15), then sends
`max_tokens = min(the client's own, pool − prompt − margin, VLLM_OUTPUT_CAP_MAX)`,
tightened by live occupancy **only while another request is running**: with
`max_num_seqs=1` (the current qwen4-w8 engine) the engine serializes, so the
occupancy term only tightens a request that arrived while a sibling was still
decoding — never the one holding the pool. The absolute ceiling is load-bearing, not tuning:
the dynamic term alone resolves to `window − prompt` for a client that sends no
`max_tokens`, i.e. ~250K output tokens, and one such turn held the only sequence
slot for 78+ minutes (2026-10-15) while everything else queued behind it. Below
the floor the request is refused with a 429 rather than truncated — the engine is
saturated, and a retry is the useful answer. Any unreadable metric leaves the
request exactly as the client sent it (the cap fails open; a cap that breaks
traffic is worse than one that misses a request).

| env (`docker-compose.yml`) | default | meaning |
|---|---|---|
| `VLLM_OUTPUT_CAP` | `1` | `0` disables the cap without a code change |
| `VLLM_OUTPUT_CAP_MARGIN` | `2048` | tokens kept free beyond the prompt |
| `VLLM_OUTPUT_CAP_FLOOR` | `1024` | output budget below this → 429 |
| `VLLM_OUTPUT_CAP_MAX` | `24576` | absolute ceiling on one generation (`0` = off) |
| `VLLM_ENGINE_BASE` | `http://host.docker.internal:8000` | the capped engine |

Pool-independent by design: swapping the `:8000` owner (abliterated / stock /
mixedk / davetha) needs no edit here, and no pool number is hardcoded. Guard:
`scripts/test-support/test-litellm-output-cap.py`.

## Engine guards (concurrency, timeout, retries)

`apply-engine-guards.sh` keeps every DB deployment whose `api_base` targets
`:8000` on the same bouncer, including rows registered by hand. It is
idempotent; `--check` reports drift without changing anything.

| Setting | Value | Why |
|---|---|---|
| `max_parallel_requests` | `4` | A fifth concurrent call gets a 429 **before** any provider call, then the router retries it. Without it nothing bounds concurrency at the proxy and a burst piles into vLLM's scheduler. Raised from 2 on 2026-12-10 (VLLM-062): at 2, every 3-way thread overlap (chat + cron + review) exhausted the retries and the client posted a failed turn. |
| `timeout` / `stream_timeout` | `1800` | vLLM never times out a request, so a dead turn would hold one of the engine's two sequence slots indefinitely. 30 min covers a full-window prefill plus the 24,576-token output cap (~10 min at 40 tok/s measured) with margin. |
| `num_retries` | `2` | Three attempts. LiteLLM's router owns retries and pins the provider SDK's `max_retries` to `0`, so set `num_retries`, not `max_retries`. Backoff is exponential (0.5 s, 1 s, … capped at 8 s) plus jitter; a local 429 has no `Retry-After`, so this is the whole wait. |

Each `:8000` deployment (`card0-llm`, the `ai-host-llm` `:8000` row, `qwen3.8`) is
a separate deployment with its own counter, so the cap is per deployment, not
per engine — clients should share one group. The engine itself runs one decode
slot (`XEN_SLOTS=1`) with a 524,288-token KV pool, so a single full window fills
the pool and the engine serializes requests. The invariant the wiring guard
checks is `seqs x (context_length + max_tokens) <= B70_KV_POOL_TOKENS`; at one
slot that is `1 x (499,712 + 24,576) = 524,288`, which exactly fills the pool.
hermes carries its session at `context_length 499712` (see
`hermes-agent/hermes-config.yaml`). Watch `num_preemptions_total`; a step means
some client's window grew past the pool.

The register scripts seed the same values on new rows. Re-run the guard script
after adding a `:8000` alias:

```bash
bash apply-engine-guards.sh --check   # drift report
bash apply-engine-guards.sh           # apply to every :8000 row
```

## Client wiring

- **pi / opencode:** `dotfiles/pi-agent/agent/models.json.tpl`,
  `dotfiles/.config/opencode/opencode.json.tpl` — model ids point at the proxy
  (both also carry a `hermes` id for the group above). pi also carries the
  `oc-*` ids for OpenCode Go.
- **Reasonix:** `dotfiles/reasonix/config.toml.tpl` points the
  `ai-host-litellm-flash-next` provider at this proxy (`ai-host.<tailnet>:4000/v1`, rendered
  by `dotfiles-sync.sh`); the client key is `LITELLM_API_KEY` in
  `~/.reasonix/.env`, written from the `pi_litellm_api_key` SOPS secret by
  `homes/USER/credentials.nix`. The `ai-host-litellm-opencode-go` provider
  carries the same proxy base and the `oc-*` ids.
- **hermes-agent:** `containers/ai-host/hermes-agent/hermes-config.yaml` uses
  `qwen3.8-flash` and `qwen3.8-compact`. The reverse direction is the `hermes` group
  above: the agent is itself callable *through* the proxy, so clients that are
  not on ai-host can use its memory/session/web-research tools. Its key is the SOPS
  secret `hermes_api_key`, written into `.env` as `HERMES_API_KEY` by
  `homes/USER/credentials.nix` (the row reads `os.environ/HERMES_API_KEY`).
  Re-register with `bash register-hermes.sh` (needs `LITELLM_MASTER_KEY`).
- **Throughput/latency:** `HOST-B/scripts/litellm-tokspeed.sh` — `--live`
  streams to :8000 over Tailscale; `--audit` reads the in-container SQLite DB.

> **Served name:** the `:8000` owner serves its real model name and the
> LiteLLM rows forward it (rollback qwen4-w8-card0: `openai/qwen4-35b-a3b-w8`;
> trial Muse Glimmer: `openai/muse-glimmer-1.5-30b`). The legacy `openai//model`
> convention (forwarding the mount path `/model`) belonged to the older Arc XPU
> vLLM fork that ignored `--served-model-name`; that engine is no longer the
> `:8000` owner. If a swap ever returns to a fork that serves `/model`, re-point
> the rows back to `openai//model` (see VLLM-069).

> **Guardrails:** `config.yaml` guardrails: the `pii-content-filter` regex set
> (`default_on: true`) masks credentials on all traffic; the Presidio PII/PHI
> guardrail (`presidio-phi`) is `default_on: false` and its PII/PHI categories
> are disabled, so it is opt-in, not on all traffic.
>
> **Credential masking:** both guardrails carry the same regex set — the
> `litellm_content_filter` `patterns` in `config.yaml` and Presidio's
> `hooks/secrets-recognizer.json` — covering password/passphrase assignments,
> env-style secrets, `--token` flags, `scheme://user:pass@` strings,
> bearer/JWT tokens, private-key blocks and common API-key prefixes.
> `scripts/test-support/test-litellm-credential-patterns.py` keeps the two
> lists identical and exercises each regex. Presidio bypasses routes ending in
> `-unprotected` by design.
>
> **Live-path masker (2026-11-27):** litellm 1.109 ships
> `litellm_content_filter` with a no-op `async_pre_call_hook`, and the
> `_SafePresidioHandler` patch disables Presidio input mutation — so on the
> running proxy neither guardrail masked input credentials (a probe leaked a
> fake bearer token verbatim). `custom_callbacks.py` now installs
> `SecretLeakMasker`, a plain CustomLogger pre-call hook the proxy always
> dispatches. It loads the `pii-content-filter` patterns from `config.yaml`
> and replaces every match in every message with `[REDACTED-<pattern>]`.
> The same test also asserts this wiring. Verified live: a fake
> `MY_API_KEY=<token>` line no longer reaches the engine; normal traffic on
> `qwen3.8-flash` and `card0-llm` is unchanged.

Usage:

```bash
curl http://localhost:4000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"ai-host-llm","messages":[{"role":"user","content":"hi"}]}'
```
