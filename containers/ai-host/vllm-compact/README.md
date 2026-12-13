# vllm-compact — pi's compaction lane on the second Arc Pro B70

pi has **no compaction-model setting**. Auto-compaction, `/compact`, branch
summaries and the `session_before_compact` hygiene hook all use `ctx.model`.
This container exists because the second B70 was idle and compaction on the
session engine is the slowest part of a long pi session.

A virtual model in pi (`litellm-ai-host/qwen3.8-split`,
`dotfiles/pi-agent/agent/extensions/compact-router.js`) routes requests pi labels
`reason: "direct"` — compaction summaries and other out-of-loop calls — to
`litellm-ai-host/compact`, i.e. this engine on `:8004`. Every agent-loop request
still goes to `qwen3.8` on `:8000`. The two cards never share KV.

| | |
|---|---|
| Checkpoint | `Qwen/Qwen3-4B-Instruct-2507` @ `cdbee75f17c01a7cc42f958dc650907174af0554` |
| Architecture | dense `Qwen3ForCausalLM`, 4.0B, 36 layers / 32 Q / 8 KV heads, 262,144 native, non-thinking |
| Quant | bf16 (config dtype), 8.04 GB in 3 shards, tied embeddings |
| Engine | `vllm/vllm-openai-xpu@sha256:fc0e112a…` (v0.30.0, the same base the int4 davetha path pins) |
| Card | B70 #1 (`ZE_AFFINITY_MASK=1`, `ONEAPI_DEVICE_SELECTOR=level_zero:0` — see the trap below) |
| Port | host `:8004`, served id `compact` |
| Served at | `max_model_len 262144`, `gpu_memory_utilization 0.90`, `kv-cache-dtype fp8`, `max_num_seqs 1`, `max_num_batched_tokens 8192` — expected KV pool ≈279K tokens (18.0 GiB at 72 KiB/token) |

The window fits this time: 7.5 GiB of weights plus 18.0 GiB of fp8 KV at
262,144 leaves ~3 GiB of the 32 GB card for activations at 0.90. The 30B-A3B
AWQ this replaced could not do it — 16.9 GiB of weights left 7.23 GiB of KV at
0.90 and the engine refused with "12.0 GiB KV cache is needed … estimated
maximum model length is 157824"; at 0.96 it clamped to 180,224 (VLLM-030).

Device selection trap: `ZE_AFFINITY_MASK=1` re-indexes the surviving card to 0
inside the process, so `ONEAPI_DEVICE_SELECTOR` must say `level_zero:0`. With
`level_zero:1` the engine dies at init with "No XPU devices are available".

## Why this model

A compaction pass is **prefill(the span being cut) + decode(the summary)**. The
summarizer receives the whole span pi is cutting (up to ~221,760 tokens at pi's
full window) and writes 8–16K, so the window is a hard requirement, not a
nice-to-have.

The 30B-A3B AWQ this replaced could not meet it on a 32 GiB card: 48 KiB/token
× 262,144 = 12 GiB of KV beside 16.9 GiB of weights, so vLLM clamped
`max_model_len` to **180,224** (VLLM-030). A dense 4B is the efficient point
instead:

- **7.5 GiB of weights** (vs 16.9) and 72 KiB/token (36 layers × 8 KV heads ×
  128 dim × 2) → 262,144 tokens need 18.0 GiB of KV, and the pool at 0.90 is
  ~19 GiB. It serves the full native window.
- Dense prefill avoids the MoE expert-gather; decode streams 8 GB of weights per
  step instead of 17 GB. Both halves of a compaction are faster.
- The trade-off is summary quality: a 4B is weaker than the 27B session model.
  The structured prompt + `previousSummary` chain in
  `compaction-loop-hygiene.js` carry most of the fidelity; measure before
  trusting it with long sessions.

Only one card-1 lane is resident. This container and the EXL3 27B
(`vllm-qwen3.8-compact`, `:8010`, same checkpoint as `:8000`, 262K real) carry
reciprocal `Conflicts=`; the EXL3 lane is the boot default because hermes
compaction needs it continuously. Start this one by hand to prefer speed.

## First deployment (on ai-host, as USER)

```bash
cd ~/nixos-config
bash containers/ai-host/vllm-compact/download-model.sh     # ~7.5 GiB, pinned revision
systemctl --user start vllm-compact                     # stops the EXL3 lane (:8010)
podman logs -f vllm-compact                             # wait for "Application startup complete"
set -a; . containers/ai-host/litellm/.env; set +a
bash containers/ai-host/vllm-compact/register-with-litellm.sh
curl -s localhost:8004/v1/models | python3 -m json.tool
```

The unit is **on demand**: no `wantedBy`, `Restart = "no"`, and
`Conflicts = [ "vllm-qwen38-compact.service" ]` (reciprocal). A crash stays
down so its log survives (`scripts/test-support/test-vllm-no-autorestart.py`).

The `compact → qwen3.8` fallback lives in the **DB** `router_settings` row (the
live copy overrides `config.yaml`), so push it once after the group exists:

```bash
python3 containers/ai-host/litellm/scripts/gen-model-group-config.py --emit-sql \
  | podman exec -i litellm-db-ai-host psql -U litellm -d litellm
```

Finally sync pi's dotfiles and restart it (`scripts/dotfiles-sync.sh sync`), so
`compact-router.js` and the `compact` model entry are installed.

## Gates to measure on first boot

There is no MoE/compressed-tensors loader risk here — dense Qwen3 is native to
vLLM 0.30. What to record (append to **docs/vllm-issue-log.md**):

1. **Window and pool** — `GET :8004/v1/models` → `max_model_len`; `GET
   :8004/metrics` → `kv_cache_size_tokens` and `cache_config_info`. Expected:
   `max_model_len 262144`, pool ≈ 260–275K tokens (18.0 GiB of KV) at 0.90. If
   vLLM clamps below 262,144, raise `gpu_memory_utilization` to 0.92 or drop
   `--max-model-len` to 245,760.
2. **Throughput** — time one real compaction: `curl :8004/metrics` around the
   pass, or the LiteLLM spend log. Record prefill tok/s at the prompt size and
   decode tok/s. Expected: a 221K pass well under the EXL3 lane's ~4–6 min; a
   50–100K pass under a minute.
3. **Card isolation** — `curl -s localhost:8000/health` during a compaction. If
   either engine reports `UR_RESULT_ERROR_DEVICE_LOST`, the pinning is wrong:
   check `podman exec vllm-compact env | rg 'ZE_AFFINITY|ONEAPI'`.
4. **Summary quality** — read the first few compaction summaries against the
   span they replaced. A dropped fact is the failure mode of the 4B; if it
   happens, move `direct` back to the EXL3 lane (`qwen3.8-compact`).

## Rollback

```bash
systemctl --user stop vllm-compact
# pi's `compact` group falls back to qwen3.8 (local_models.FALLBACKS), or point
# the virtual model's COMPACT_MODEL at qwen3.8-compact (:8010) in
# dotfiles/pi-agent/agent/extensions/compact-router.js.
```

Removing the LiteLLM row: `POST /model/delete` with the id from `/model/info`.

## Files

- `docker-compose.yml` — card pin, flags, caches.
- `download-model.sh` — pinned-revision fetch into `~/models/qwen3-4b-instruct-2507`.
- `register-with-litellm.sh` — idempotent `compact` group at `:8004`.
- Host unit: `hosts/ai-host/configuration.nix` → `vllm-compact`.
- pi: `extensions/compact-router.js`, `models.json.tpl` (`compact`), `settings.json`
  (`defaultModel: qwen3.8-split`).
- Group tables: `containers/ai-host/litellm/local_models.py` (`SMALL_GROUPS`,
  `FALLBACKS`).
- History: the 30B-A3B AWQ lane and its 180,224-token measurement are VLLM-029
  and VLLM-030.
