# Inkling-2-Mini "Primary one-card route" — :8000 boot default

This container serves the UNMODIFIED [`thinkingmachines/Inkling-2-Mini`](https://huggingface.co/thinkingmachines/Inkling-2-Mini)
MoE checkpoint on card 0 at `:8000`. The guide calls it the "Primary one-card route"
(`intel-arc-pro-b70-inference-cookbook`, `docs/inkling2-mini/README.md`, measured 2026-11-22).
BOOT DEFAULT since 2026-11-27 per the two-engine lane plan (card 0 = Inkling-2-Mini,
card 1 = xestrata / qwen3.8-flash). The stock 27B (`vllm-qwen38-exl3`) lost its
`wantedBy` the same day and starts by hand. Its reciprocal `Conflicts=` stop any
other `:8000` owner first. `docs/vllm-issue-log.md` VLLM-050..050x record the
first successful boot chain (VLLM-056..058).

## Pinned stack (never re-resolved)
- Model: `thinkingmachines/Inkling-2-Mini` rev `ed40e7da625f594fc9c4990f5f66be24873c22d7`;
  shard `model-00001-of-00001.safetensors` sha256 `65e60f51aa1284d4fb022584908c315270334d991828bb774af60584523539d1`;
  weights live at `~/models/inkling2-mini` (shared read-only mount `/model`).
- Image: `localhost/vllm-openai-xpu:v0.34.0.dev1133-inkling2` (`2e5fd020cc38…`,
  first boot-healthy build), built by `build-image.sh` from base
  `docker.io/vllm/vllm-openai-xpu:v0.30.0@sha256:fc0e112a…`: pinned
  `vllm==0.34.0rc1.dev1133` XPU wheel + `torch==2.15.0+xpu` + `triton==3.9.0+xpu` +
  `vllm-xpu-kernels==0.1.17` + plugin `mgaruccio/vllm-inkling2-xpu` (commit
  `2e9d28b04ff23f5d9996a221ffaa0ae3a440d8f9`, editable) + vendored
  `pr69186-logits-processor.patch` (XPU fp32 `lm_head` fast path; upstream vLLM PR #69186)
  + vendored upstream `vendor/configs.py` into the wheel's `vllm/models/inkling2/`
  (VLLM-056) + the stale `/workspace/vllm` source checkout parked as
  `vllm-unused-source` (VLLM-056).
- Engine serves `/model` (`--served-model-name /model`): LiteLLM DB rows need no model-name edit.

## What the compose runs
Guide profile "256K maximum single-card" (no-spec): 262144 ctx, mbt 1024,
util 0.97, `max_num_seqs 1`, block 64, BF16 KV, `-cc.mode=none` +
`FULL_DECODE_ONLY` graphs, parsers `inkling` (reasoning + auto tool choice),
`--language-model-only`, no prefix cache, no DSpark. util 0.95 -> 0.97 (VLLM-058:
the card could not fit the 10.0 GiB KV pool for 262144 ctx at 0.95).
`VLLM_RPC_BASE_PATH=/tmp/ink2-8000` keeps the ZMQ worker socket under the
107-byte `sun_path` limit; the compose `entrypoint` shells `mkdir -p` for it
first (VLLM-057: the wheel does not create the directory). No auto-restart
(`restart: "no"`): a failed engine stays DOWN so its log survives.

## Boot ladder (automated via the unit; manual steps in order)
1. `bash download-model.sh` — pinned rev, resume-capable, prints `shard sha256 OK`.
2. `bash build-image.sh` — idempotent; aborts if the base digest is not in the store.
3. `systemctl --user start vllm-inkling2-mini` — `Conflicts=` + `after=` stop every other
   `:8000` owner first; `TimeoutStartSec = 1500` (19 GB NVMe cold load + dev JIT).
4. `bash register-with-litellm.sh` — group `inkling2-mini` on the card-0 lane;
   the card-1 twin row is opt-in (`LANE=both`). The engine address from the
   bridge-networked proxy is `http://host.docker.internal:8000/v1` (127.0.0.1
   inside the litellm container is NOT the host). Warns but never fails if an
   engine is down.
5. Probe: `curl -s localhost:8000/v1/models`, then chat via LiteLLM `:4000`.

## Stop / rollback
`systemctl --user stop vllm-inkling2-mini && systemctl --user start vllm-qwen38-exl3`
hands `:8000` back to the 27B. Guide opt-ins (effort, FP8 KV, ring prefix cache)
are guide-only: they change the flags above — read the guide before enabling any
on this host.

## Aimy-measured throughput (2026-11-27)

Direct to :8000 (`/model`), 64K-token filler prefill, temperature 0, streaming
decode, `chat_template_kwargs.reasoning_effort`:

| probe | TTFT (64K prefill) | decode tok/s |
|---|---|---|
| effort 0.2 | 9.3 s | 45.7 |
| effort 0.9 | 9.3 s | 39.7 |

The effort knob works: effort 0.9 generated ~2x the reasoning tokens of
effort 0.2 on the same prompt. Aimy prefill (~7,000 tok/s at 64K) is ~2.4x
the guide's 2,891 tok/s; ai-host decode is ~2x slower than the guide's 55-99
tok/s. Methodology differs from the guide (short numeric generation, single
sequence), so treat the decode gap as unexplained, not disproven.

## Operations runbook

Start, stop, update, rollback, monitoring, log caps and backup live in
`docs/vllm-deployment-runbook.md` (repo root). This page keeps the pins, the
boot ladder and the measured cells; that page keeps the operations path. Both
the livelock watcher and the newer lane watcher are covered there.

## 2026-12-11 aoe1 kernel rebuild (ADOPTED, SIM-007)

Same checkpoint, same served alias `/model`, new image tag
`v0.34.0.dev1133-inkling2-aoe1` (old `-inkling2` kept for rollback).
Env flags now enabled in docker-compose.yml (all default-off in the image):

- `INK2_CUTLASS_MOE=1` — AOT CUTLASS Xe2 NVFP4 MoE (cookbook Apply 2)
- `INK2_ESIMD_DECODE_ATTN=1` — ESIMD XMX decode attention (Apply 4/5)
- `INK2_HYBRID_PREFIX_SDPA=1` — hybrid SDPA prefill (Apply 5 anchor)
- `INK2_RING_PREFIX_CACHE=1` — exact-tail ring prefix cache (Apply 6)
- `--speculative-config dspark k=7` (host-proven on the caveling lane)
- CTX 262144 -> 163840, util 0.95, KV pool 180,832 (1.10x), mbt 1024, 1 seq

Measured (direct :8000, idle, gate battery in ~/models/inkling2-aoe1-gates.log):
- decode **195.1 tok/s @78K** / 117.4 @0K / 51.2 @157K (old: 45.7 @64K)
- ring cache: 73K resend 34.2 -> 3.99s byte-identical; 157K exact replay
  0.30s; new-turn 3.87s; salted resend stays cold (31.9s)
- cold prefill same-class as the old engine (73K wall 34.3 -> 32.9s)
- model-bench parser suite 0 fail; toolcall-leak 0/40; needle recall @73K
  passes at effort 0.6 (0.2-effort/256-token probes truncate the answer)

Known trades: ctx 163840 (single prompts above it lose the lane); sampled
streams differ from the no-spec baseline by design (DNR-034);
`inkling-tokspeed.py` decode_tok_s is chunk-counted and meaningless under
DSpark batching — measure decode as completion tokens / stream window
(scripts/bench/decode-probe.py, installed 2026-12-11).

Build provenance: vendor/cutlass @ cookbook `7456d35`; oneAPI icpx pinned
**2026.1.1-325** (2026.2.x clashes with the vendored UR 0.12 runtime — never
apt-install unpinned oneAPI into this stack); sycl-tla fetched by SHA
`7b56b936`, vllm-xpu-kernels by SHA `e9b6e4b2` (both off-branch).

Rollback: `git checkout docker-compose.yml` (old tag in `image:`) then
`systemctl --user restart vllm-inkling2-mini.service`.
