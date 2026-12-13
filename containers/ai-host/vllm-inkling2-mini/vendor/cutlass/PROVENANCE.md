# vendor/cutlass provenance

Copied verbatim from
https://github.com/SergiioB/intel-arc-pro-b70-inference-cookbook
`patches/inkling2-mini-vllm-xpu/` at commit **7456d35377acd4c6d800cccb4ee304efa562d6e7**
(master HEAD, cloned to /tmp/b70cookbook on 2026-12-11).

These files are the cookbook's opt-in kernel chain for the pinned stack this
lane already runs (vLLM 0.34.0rc1.dev1133+g647a76866 XPU wheel, torch
2.15.0+xpu, vllm-xpu-kernels 0.1.17, plugin mgaruccio/vllm-inkling2-xpu
@2e9d28b04ff23f5d9996a221ffaa0ae3a440d8f9, PR #69186 lm_head fast path).
Every change is gated by a runtime env flag and default-OFF:

| Apply | File(s) | Runtime flag | What it adds |
|---|---|---|---|
| 3 | vision.py, ops_vision.py, vllm-inkling2-xpu-vision-fp8kv.patch, install-vision-fp8kv-xpu.sh, ops_attention_prefill.py | (inert under --language-model-only) | XPU vision tower + fp8 KV support; anchor prerequisite for Apply 5 |
| 4 | attn_decode_xe2.cpp, vllm-inkling2-xpu-sycl-decode-optin.patch, build-sycl-decode-attn-xe2.sh | INK2_SYCL_DECODE_ATTN=1 | AOT bmg_g31 SYCL M=1 paged decode attention; anchor prerequisite for Apply 5 |
| 5 | attn_esimd_xe2.cpp, inkling2-hybrid-sdpa-esimd.patch, build-esimd-decode-attn-xe2.sh | INK2_ESIMD_DECODE_ATTN=1 / INK2_HYBRID_PREFIX_SDPA=1 | ESIMD XMX PagedXmx decode (+11-33% @64K-245K) + chunked oneDNN prefix SDPA (+12.6-27.6% prefill) |
| 2 | nvfp4_xe2_ext.cpp, moe_cutlass.py, vllm-inkling2-xpu-cutlass-optin.patch, build-nvfp4-cutlass-xe2.sh | INK2_CUTLASS_MOE=1 | AOT bmg_g31 CUTLASS Xe2 NVFP4/MXFP8 grouped GEMM MoE (rel_l2 <= 5.0e-5 vs FP32 reference) |
| 6 | ring_prefix.py, prefix_tail.py, ring_prefix_worker.py, vllm-ring-prefix-cache-kvmanager.patch, vllm-inkling2-xpu-ring-prefix-optin.patch, install-ring-prefix-cache.sh | INK2_RING_PREFIX_CACHE=1 (+ --enable-prefix-caching + --max-num-seqs 1) | exact-tail single-slot prefix cache: bit-identical warm resends 0.05-0.23 s, new-turn 0.18-0.47 s |

Header-clone pins used by Apply 2 (from APPLY.md, verified upstream with icpx
2026.1.1 on 2026-11-23):
- intel/sycl-tla @ 7b56b936b87f799f80dde60c2fd8d11c1128cebb
- vllm-project/vllm-xpu-kernels @ e9b6e4b24a69886a8b384edc06e7a631ad282705

Measurements behind the flags: cookbook PR #95 (DSpark+CUTLASS ladder,
2026-11-22), results/inkling2-mini/vllm-xpu-20261123 (ESIMD/hybrid A/B
ladders, 24/24 kernel parity), results/inkling2-mini/vllm-xpu-20261124
(ring cache evidence). Upstream evidence dirs are NOT vendored here; the
local gate suite re-verifies the flag combination on this host.
