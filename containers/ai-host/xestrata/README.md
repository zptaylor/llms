# xestrata — Qwen3.8-Flash-Next on card 1 (test lane)

Strata is a separate inference engine. It runs the 125B Mixture-of-Experts
Qwen3.8-Flash-Next. Since 2026-12-02 this stack runs the **Gyro-M** pack on the
second Arc Pro B70 (the Coder IQ1_M pack stays on disk as the revert target).

| | |
|---|---|
| Engine | XeStrata xe0.2.20-1 (updated 2026-12-02 from 0.2.2), Intel SYCL backend |
| Model | Qwen3.8-Flash-Next **Gyro-M** (TQ2_0 trellis, all 24,576 experts), 92 GB download, 43 GB RAM |
| Card | B70 #2 (`--gpu 1`; the check lists card 0 first) |
| API | OpenAI + Anthropic on `0.0.0.0:8095` |
| Data | `/data/xestrata` (the model does not fit on the 40 GB root LV) |
| Units | `xestrata.service` (on demand, `Restart = "no"`) |

Measured 2026-12-02, idle, direct `:8095`: decode **68.8-75.5 tok/s** with the
dflash2 draft pack speculating (~67% acceptance); prefill **1,922 tok/s** on a
200,061-token prompt (104 s); expert cache 16,522/24,576 experts (67%),
94.5% hit (99.2% on long prompts); ~10 GiB RAM free after load. The previous
Coder IQ1_M pack measured 70-80 tok/s decode (no drafts - GSQ-RCO packs carry
no MTP layer), 99%+ cache hit, ~18 GiB RAM free.

## Build and download

```bash
bash containers/ai-host/xestrata/setup.sh
```

The script clones XeStrata to `/data/xestrata-src/XeStrata`, builds the image
`localhost/xestrata`, and runs the setup (it still installs the Coder IQ1_M).
For Gyro-M run the same `podman run ... --setup --yes --no-start` command with
`--family gyro --model Gyro-M` (92 GB into `/data/xestrata`). After a gyro
setup: re-add the four `--conversation-cache-*` args to
`~/.config/xestrata/xestrata-gyro-gyro-m.json` (setup drops them), and check
`settings.json` `vram_free_mib` - a warm-up that ran while another lane held
the RAM records a starved value there (fix it to 30696).

## Update the engine

```bash
cd /data/xestrata-src/XeStrata && git pull --ff-only
cd container && PODMAN_COMPOSE_PROVIDER=podman-compose podman-compose build
systemctl --user stop xestrata && podman rm -f xestrata
systemctl --user start xestrata
```

`podman-compose up -d` alone does NOT recreate the container when only the
image changed - remove the container first (measured 2026-12-02).

## Switch card 1

The Strata lane is on demand. Card-1 lane identity (which engine owns :8095, boot status): `containers/ai-host/qwen4-w8/README.md`. The engine swap is manual; the script
prints the commands and never stops or starts an engine.

```bash
bash containers/ai-host/xestrata/switch-lane.sh up      # print the Strata steps
bash containers/ai-host/xestrata/switch-lane.sh down    # print the 27B steps
bash containers/ai-host/xestrata/switch-lane.sh register up    # after :8095
bash containers/ai-host/xestrata/switch-lane.sh register down  # after :8010
bash containers/ai-host/xestrata/switch-lane.sh status
```

`xestrata` is **on demand** (`wantedBy = []`; qwen4-w8 is the card-1 boot
default). When you start it by hand it runs `switch-lane.sh register up` after
the model loads. `register up` creates `qwen3.8-flash`, points `qwen3.8-compact` and
`compact` at Strata, and keeps the hermes default at `qwen3.8`.
`register down` points them at the 27B, deletes `qwen3.8-flash`, and sets the
default back to `qwen3.8`.

Never start the lane with `systemd-run`. A transient `xestrata.service` shadows
the flake unit and skips `register up` (measured 2026-11-14). Clear it:

```bash
systemctl --user stop xestrata.service
systemctl --user daemon-reload
```

To move to the 27B by hand:

1. `systemctl --user stop xestrata.service`
2. `systemctl --user start vllm-qwen38-compact.service`
3. Wait until `:8010` answers (~100 s).
4. `switch-lane.sh register down`.

Only one engine can use card 1. Strata and the vLLM lanes carry reciprocal
`Conflicts=`.

Reverting to the Coder IQ1_M: with two configs in `~/.config/xestrata/` the
shim starts the newest one - rename `xestrata-gyro-gyro-m.json` (e.g. to
`.bak`) and restart the lane.

## Clients

- LiteLLM group: `qwen3.8-flash` (pinned, no fallbacks; exists only while Strata is up).
- Hermes: default `qwen3.8`; use `hermes -m qwen3.8-flash` or `/model qwen3.8-flash`.
  Delegation and compaction follow `qwen3.8-compact`, which `register up` points at Strata.
- pi: `qwen3.8-flash` and `qwen3.8-flash-split` in `models.json`.
- dsh: generated from the pi models.
- HOST-E: provider `ai-host-litellm-flash-next`.

Strata runs `"parallel": 2` in the model config. The lane serves two concurrent
children. Its `qwen3.8-compact` group allows three requests in flight, so the
hermes summariser can also queue as a third request.

## Limits

- The host has 62 GiB RAM. Gyro-M needs 43 GB (45 GB in low-RAM mode). Do not
  run the 27B lane on card 1 at the same time.
- The first load after another lane freed its RAM can hit a GPU hang: RAM
  fragmentation makes the kernel compact and move the 29 GiB expert arena under
  the GPU mapping (measured 2026-12-02: 2,470 compactions, then
  `GPU wait exceeded the hang limit`). A plain `podman start xestrata` retry
  loads clean.
- The engine serves 262,144 tokens. The KV cache streams to RAM at 13.7 KB per
  context token per slot (~3.5 GB at the full window). Only 32,768 tokens per
  layer stay in VRAM (`--kv-resident`). Verified 2026-12-02: a 200,061-token
  prompt serves fine on Gyro-M.
- Drafts: Gyro-M speculates with the dflash2 draft pack (`--draft auto`). The
  Coder IQ1_M (GSQ-RCO) has no MTP layer and never drafts.
- The model download and the first load take time. Strata reads 20-30 GB into
  RAM at start.
- The API key lives in `containers/ai-host/xestrata/.env` (git-ignored). The
  hermes agent masks this file.
