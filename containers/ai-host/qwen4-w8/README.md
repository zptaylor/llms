# qwen4-w8 — Qwen4-35B-A3B W8A16 on card 1 (host :8095)

LIVE on card 1 since 2026-12-12: the `qwen4-w8` container owns :8095 and the
LiteLLM `card1-llm`/`qwen4` rows point at it (VLLM-063). Boot default since
2026-12-12: `qwen4-w8.service` has `wantedBy = [ "default.target" ]`.
`xe-serve` (XeBit4.9) is stopped and on demand.

## What this lane is

Xenithium (nxtlvlyt/b-line, pinned `0e8b35d`, engine build from the vendored
Containerfile), one GPU (card 1), serving **qwen4-35b-a3b-w8**:

- INT8-row expert weights (`w8r1`, per-row FP32 quant scales), BF16 activations
- int8-v4 KV cache (`XEN_KV=int8-v4`)
- Context **524,288** (user choice; 262,144 NOT a fallback unless load refuses)
- One slot (`XEN_SLOTS=1`), TP1, adaptive speculative depth
- DFlash2 drafter (`XEN_DRAFTER_MODEL`), `XEN_DRAFTER_TREE=7`, `XEN_ADAPTIVE_DEPTH=1`
- `XEN_RESERVE=1.6` (the one-card reserve the preset refuses otherwise)
- Expert exchange (`XEN_EXPERT_EXCHANGE=on`), `XEN_HOT_RANK=auto`
- `XEN_PLE_RESIDENT=0` — the PLE n-gram table stays in host page cache
- Vision off; `XEN_W8_ONE_CARD=1`; `XEN_EXPERT_EXCHANGE=on`

Explicitly **not** the short-context-speed lane. Read-time values:
the model is 25.1 GiB (experts+dense INT8), engram 21.1 GiB (page-cache resident),
DFlash2 drafter weight (~0.8 GiB), weights at /data/models.

## Flip steps (do not skip the gate)

**Pinned rev note:** the checkpoint is verified at 0e8b35d (Dec 10). The original
staged pin cef0952 (Dec 8) failed its own upstream host-test gate (launch #10:
XEN_W8_ONE_CARD missing from the launcher schema, and thinking-budget-host #18:
4 sub-checks). Upstream fixed both in c40b70c / cc4da9a / 88a769d, all of which
land in 0e8b35d. The checkpoint rev used for the download is the HF revision
2cbb88a9619d1c8455d9f6b290d703a784acd087 (what install.sh pins), not the engine
build rev.

1. Build the image (once per checkout):
   ```
   podman build -f containers/ai-host/qwen4-w8/Containerfile \
     --build-arg XEN_BUILD_REV=0e8b35d \
     -t localhost/qwen4-w8:0e8b35d .
   ```
   Digest-pin the tag after the build (mirror the xe-serve practice).

2. Install the checkpoint (once):
   ```
   git clone nxtlvltech/Qwen4-35B-A3B-B-Line-int8 /data/models/qwen4-35b-a3b-w8
   cd /data/models/qwen4-35b-a3b-w8
   # integrity: manifest qwen4-35b-a3b-bline-int8.sha256, min B-Line commit 7cf0ed9
   ```
   And the DFlash2 drafter (once):
   ```
   git clone RadixArk/Qwen4-35B-A3B-Dflash2 /data/models/qwen4-35b-a3b-dflash2
   ```
   Either way this is a big download (~60 GiB weights + ~0.8 GiB drafter);
   `scripts/install.sh` in the upstream repo is the canonical installer.

3. Edit `server.env` to taste (it is git-ignored; do not commit it).

4. First launch probe (scheduled — one go-ahead per start/stop):
   ```
   systemctl --user start qwen4-w8
   # watch for the engine's own rejection text; capture the exact line
   ```
   Gate: if the engine refuses 524,288, the only recorded fallback is 262,144 —
   update XEN_CONTEXT in `server.env` and restart. If it loads, capture the
   per-session ceiling and the aggregate pool, then continue to the bench gate.

5. The bench gate (one go-ahead per engine start/stop):
   run the standard suite against :8095 (see the xe-serve ladder in
   docs/xe-serve-implementation.md). Only after the gate passes:

6. The flip (one commit, in one step):
   - Paste `systemd-unit.nix` into `hosts/ai-host/configuration.nix`
     (`systemd.user.services.qwen4-w8`), with
     `wantedBy = [ "default.target" ]`.
   - Add `"qwen4-w8.service"` to every card-1 Conflicts= array
     (1068 / 1105 / 1145 / 1172 / 1199) AND to xe-serve's Conflicts= list.
   - Drop xe-serve's `wantedBy = [ "default.target" ]` (the lane stays on disk
     but the old lane is no longer the boot default).
   - Update `register-card-lanes.sh` CARD1_SERVED/CARD1_WINDOW/CARD1_MAX_IN/
     CARD1_MAX_PARALLEL.
   - Update the `qwen4` group and `card1-llm` in `local_models.py` (BACKEND_WINDOW).
   - Update the lane guard (scripts/test-support/test-xe-serve-lane.sh) to
     assert the qwen4-w8 lane.
   - `nixos-rebuild switch --flake .#ai-host` and verify the group.

## Revert

   systemctl --user stop qwen4-w8
   systemctl --user start xe-serve
   # xe-serve still exists in the tree (staged lane is residual). Restore its
   # wantedBy in the same commit that restores its Conflicts entries.

## Files

- `docker-compose.yml` — deploys the engine (host network, no ports:, restart no)
- `server.env` — engine settings (git-ignored; not committed)
- `Containerfile` — vendored upstream build (source of truth, not edited)
- `register-with-litellm.sh` — upserts the pinned `qwen4` group via LiteLLM admin API
- `switch-lane.sh` — up/down/register/status helpers
- `systemd-unit.nix` — the boot unit (wantedBy = [ "default.target" ])
