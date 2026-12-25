# xe-serve lane -- Qwen4-35B-A3B-XeBit4.9 on card 1 (:8095)

Engine `v0.18.0`. Runtime `docker-compose.yml`.
Status: STOPPED since 2026-12-12. The `qwen4-w8` lane
(`containers/ai-host/qwen4-w8/`) took :8095 and the LiteLLM card-1 rows (VLLM-063).
Kept on disk as the fallback lane; re-register the old served id
(`qwen4-35b-a3b-xebit4.9`) if it comes back.

## Why this lane

Card 1 runs one engine at a time. This lane replaced `xestrata` at runtime;
qwen4-w8 is the card-1 boot default (since 2026-12-12). `xe-serve` is the v0.18.0 staged replacement: verified Qwen4
support, one OpenAI-compatible server, and the `qwen4` LiteLLM group.

## Files

| File | Role |
|---|---|
| `Containerfile` | Fedora 45 base, pinned `v0.18.0`, prebuilt kernel pack, fail-closed version+kernel-SHA assertion |
| `docker-compose.yml` | runtime command, env, devices, memlock, budget comment |
| `setup.sh` | base build, engine build, image commit, weight download, probe, receipt |
| `systemd-unit.nix` | unit definition (empty `wantedBy`, `Conflicts=` with card-1 units) |
| `switch-lane.sh` | swap xestrata -> xe-serve, then register the LiteLLM group |
| `README.md` | this file |

`hosts/ai-host/configuration.nix` carries the live systemd unit (same content as
`systemd-unit.nix`; keep both in sync).

## v0.18.0 upgrade (from v0.6.0) - landed 2026-12-20

Pinned `v0.6.0` -> `v0.18.0`. Same model (XeBit4.9), same flags, same card.
Weights are unchanged: the upstream compatibility matrix keeps XeBit/EXL3
checkpoints 100% compatible across the v0.x line. The kernel pack is new and
mandatory: `xe-serve-kernels-v0.18.0.tar.gz`, sha256 `a2c1b5ecb1ae257c...`,
verified by install.sh. The Containerfile now asserts both the version string
and the kernel-pack sha (the v0.17.0 line had a P0 prefill miscompile, fixed in
v0.17.1; v0.18.0 is past it - see upstream docs/AGENT-UPGRADE-v0.17.1.md).

Speed-relevant changes since v0.6.0 for THIS lane (Qwen4-35B-A3B XeBit4.9,
`--max-concurrent 4`, `--mtp-k 0`, `--kv-quant int8`, no drafter):

| Area | Change | Source |
|---|---|---|
| Decode | v0.14.0 fixed a kernel-lookup typo that silently disabled the fast MoE decode path on XeBit4.9; restoring it is a pure decode win, no flag change | upstream CHANGELOG 0.14.0 |
| Decode | v0.16.0 cached-MoE route overlap is ON by default (+3.79% decode, `ndiff=0`) | upstream CHANGELOG 0.16.0 |
| Prefill | v0.15.0 XeBit4.9: 4K prefill +3.7%, 256K +22.6% vs v0.14.0 | upstream BENCHMARKS.md |
| Correctness | v0.13.0 fixed plain batched decode diverging above 8 concurrent requests; `ndiff=0` now holds at C=9..32 | upstream CHANGELOG 0.13.0 |
| Speculative (opt-in, NOT enabled here) | XeBit4.9 serial decode ~132 -> MTP-K2 ~175-189 -> DFlash-2 ~183 tok/s (1x B70); needs a drafter checkpoint + flag change | upstream BENCHMARKS.md |
| KV (opt-in, NOT changed here) | `--kv-quant int4` / `k8v4` free VRAM for a wider window or more slots; int8 stays as landed | upstream CLI-REFERENCE |

These are upstream 1x-B70 figures, not receipts from this card. Re-benchmark the
lane on v0.18.0 before quoting a new number. The v0.6.0 baseline stays on
record: 245.6 tok/s aggregate / 64-68 tok/s per stream warm (bench 2026-12-07).

Multi-slot concurrency stays as landed: DFlash-2 is off, so `--max-concurrent 4`
rides the native continuous-batching scheduler. No looped checkpoint needed.
Per-stream decode is the base rate (no speculative drafting).

Rebuild: `bash containers/ai-host/xe-serve/setup.sh` builds the versioned tag
`localhost/xe-serve:v0.18.0`. The old `localhost/xe-serve:latest` is the v0.6.0
image and stays in the store. Rollback: revert the compose `image:` to `:latest`
and restart. Gate before reviving the lane: card-1 handover (qwen4-w8 owns
:8095), `--list-devices`, the fail-closed VRAM budget, then the bench and
tool-call gates.

## Budget (XeBit4.9, int8 KV, 4 slots x 131,071) - landed 2026-12-07 (v0.6.0-era; re-verify on first v0.18.0 boot)

| Component | GiB |
|---|---|
| Weights (XeBit4.9, no MTP head, no vision) | 18.28 |
| 4-slot int8 KV pool (131,071 tokens/slot) | ~1.8 |
| Scratch arena (prefill 2048) + misc | ~1.3 |
| Driver reserve | 1.00 |
| **Total** | **20.52 of 30.30** |

131,071/slot is the upstream INT32 accumulator ceiling for 4-bit MoE
(docs/BENCHMARKS.md: K <= 131,071 for 4-bit, 262,143 for 3-bit). XeBit4.9 is
4-bit. The engine does not enforce it; test-xe-serve-lane.sh does.
Wider configs were probed and rejected (fail-closed `check_vram_budget`:
alloc + extra + 1.00 reserve > 30.30): 4 x 393,216 fails at every flag
combination (stock need 29.40; --no-vision / --no-mtp / --prefill-chunk 1024 /
expert LRU K=224/208 only move it ~0.1); the upstream "384K on 1x B70" figure
is single-slot - slots 1..N each allocate full per-layer QSA KV caches, so the
pool scales with slots x max_seq. 4 x 373,248: need 29.47. 4 x 262,143 stock:
need 29.36. 3 x 393,216: ~30.6. 4 x 262,143 + expert LRU K=224 boots
(27.77 GiB, 220 tok/s aggregate) but violates the INT32 guard, so it is
not used. In bf16 each 131K slot costs ~2.3 GiB and 4 slots still fit only
with int8; int8 KV stays enabled.

## Install

```
bash containers/ai-host/xe-serve/setup.sh
systemctl --user start xe-serve
bash containers/ai-host/xe-serve/switch-lane.sh status
```

`setup.sh` builds in a Fedora container, never on the host. `install.sh` probes
`ldconfig -p` for `libze_loader.so` and `/usr/include/level_zero/ze_api.h`, and
neither exists on the NixOS host. Weights go to `/data/models`, never to the
40 GB root LV.

## Free card 1 first

```
systemctl --user stop xestrata.service
bash containers/ai-host/xestrata/switch-lane.sh register down
systemctl --user start xe-serve.service
bash containers/ai-host/xe-serve/switch-lane.sh register up
```

`register down` deletes `qwen3.8-flash`, so children stop routing to a dead lane.
`xestrata` is on demand (`wantedBy = []`); qwen4-w8 is the card-1 boot default.
The gate is synthetic traffic
through LiteLLM against the `qwen4` group; no fallback to `:8000` is allowed.

## Group name

LiteLLM group is `qwen4`, pinned, no fallbacks. Do not name it `qwen3.8-*`:
`dotfiles/pi-agent/agent/extensions/qwen38-vllm-thinking.js` matches any model
containing `qwen3.8` and sends `presence_penalty: 1.5`, which v0.4.1+ rejects
fail-closed with HTTP 400. Strip the penalty keys in
`containers/ai-host/litellm/custom_callbacks.py` as the durable fix.

## Known unknowns, resolved at first launch

1. Does the bind flag `--host` exist, or does the engine take a different
   spelling? `setup.sh` probes `--help` for `--host|--bind|--listen|--address`
   and records the detected spelling in `XE_BIND_FLAG_DETECTED`. The compose
   starts with `--host 0.0.0.0`.
2. RESOLVED: `--kv-quant int8` booted clean in v0.6.0 (with and without DFlash-2).
   The flag stays; DFlash-2 is now off anyway.
3. RESOLVED: the engine reserves `--max-seq` per slot upfront. Per-slot cost:
   ~1.13 GiB at 131,071 tokens (int8); ~3.39 GiB at 393,216.
4. `ZE_AFFINITY_MASK=1` must select PCI `0000:0f:00.0`. `--list-devices` is the
   receipt; sysfs `card0` maps to `06:00.0` and `card1` to `0f:00.0`.

## Fail-closed guards

- 4-bit MoE: `--max-seq <= 131,071` is documented (INT32 accumulator overflow)
  and enforced for this lane by test-xe-serve-lane.sh (131,071 ceiling, 4-bit).
- Card 1 runs one engine at a time (`Conflicts=` between xestrata and xe-serve).
- `xestrata` is on demand (`wantedBy = []`); qwen4-w8 is the card-1 boot default.
- No auto-restart (`Restart="no"`): a dead engine stays dead so its log survives.

## Glance

No entry, following the `xestrata` precedent: an engine with no web UI and no
cheap 2xx probe has no bookmark (`containers/ai-host/glance/config/services.json`).
