"""Single source of truth for the local model groups on the Arc B70.

WHY THIS FILE EXISTS
--------------------
Before this, the same group names were hand-copied into four places and kept
drifting:

  1. config.yaml                          router_settings.{fallbacks,context_window_fallbacks}
  2. the DB row "router_settings"         (overrides #1 at runtime!)
  3. custom_callbacks.py                  _FALLBACK_OVERRIDES / _CONTEXT_WINDOW_*_OVERRIDES
  4. context_compressor.py                a hardcoded model.startswith("qwen3.8")
  5. dotfiles/pi-agent/agent/models.json.tpl   per-model contextWindow

That drift is the bug: the router matches a context_window fallback by EXACT
string equality on the model-group name (litellm/router.py:6960,
`list(item.keys())[0] == model_group`). A group that is missing a key -- or
spelled differently in one of the five files -- silently falls through to
`raise original_exception`, and the client sees a hard HTTP 400. There is no
warning; the only tell is `Received Model Group=<name>` /
`Available Model Group Fallbacks=None` in the router log.

So: declare each group ONCE here, and have the callbacks/compressor read it.
`scripts/gen-model-group-config.py --check` fails if anything drifts.

ADDING A MODEL
--------------
Append one entry to PRIMARY_GROUPS (routes to the :8000 B70 backend) or
SMALL_GROUPS (the little fallback) or EXTERNAL_GROUPS (a lane that is neither
a primary :8000 backend nor a child target -- e.g. the card-1 Strata lane),
rebuild the proxy, done. Everything that
matters -- the compressor gate, the fallback maps, the /fallback wiring -- is
derived from this table.

Keep it dependency-free: this module is imported by litellm callbacks inside
the container, which has no repo on sys.path beyond this directory.
"""
from __future__ import annotations

# The card-1 lane doubles as the escalation target. hermes-3-8b went away with
# the GTX 1070, so the live group on the other card takes its place.
SMALL_MODEL = "qwen3.8-flash"

# The card-1 lane: boot default is the 27B EXL3 (:8010, containers/ai-host/
# vllm-qwen3.8-compact); the 4B (:8004, containers/ai-host/vllm-compact) is the
# fast swap-in. Both serve the same two group names, so a lane swap means
# re-running register-compact.sh with that lane's port/served id.
# A SMALL group on purpose: no vram_swap rewriting, and the compressor must never
# touch a summarization request. pi reaches it through the `qwen3.8-split` virtual
# model, which routes only `reason: "direct"` requests here.
COMPACT_MODEL = "compact"

# The card-1 lane (xe-serve :8095 XeBit4.9 boot default; strata/compact on
# demand) is also hermes' delegation target, so a child keeps tool calling and
# stops billing the :8000 KV pool. The 4B lane serves the same
# group name but has NO tool parser — never make it the child target.
# `qwen3.8-flash` is the on-demand Strata lane (Qwen3.8-Flash-Next, :8095); it
# supports tools and /v1/responses, so it is a valid child/agent target.
# `card1-llm` is that same lane under the stable slot name (see PRIMARY_GROUPS).
CHILD_GROUPS = ("qwen3.8-compact", "qwen3.8-flash", "card1-llm")

# Card-1 Strata lane (containers/ai-host/xestrata). It is NOT a vLLM :8000
# backend: the output cap reads :8000 metrics, so it must not be treated as a
# primary group, and the compressor must not touch its requests.
EXTERNAL_GROUPS = ("qwen3.8-flash", "card1-llm")

PRIMARY_GROUPS = (
    # Card-0 slot alias (see docs/hermes-card-lanes.md): resolves to whatever
    # owns :8000 -- the 27B stock/EXL3 route or Inkling-2-Mini -- so the live
    # hermes config can name one group that follows the manual unit swap.
    # A down :8000 must fail loudly, not silently answer from the other card.
    "card0-llm",
)

SMALL_GROUPS = (
    SMALL_MODEL,
    COMPACT_MODEL,
)

DEFAULT_BACKEND_WINDOW = 163840  # live :8000 (Inkling-2-Mini, 2026-12-11, SIM-007)
BACKEND_WINDOW: dict[str, int] = {
    # Strata lane (on demand): setup's --max-context. qwen4-w8 is the boot
    # default on :8095 and serves 524,288 (int8-v4 KV pool; see
    # containers/ai-host/qwen4-w8/README.md).
    "qwen3.8-flash": 262144,
    "card1-llm": 524288,
    "qwen4": 524288,
}


def backend_window(model: str) -> int:
    """Total token window of the backend a group resolves to."""
    return BACKEND_WINDOW.get(model, DEFAULT_BACKEND_WINDOW)


# What the :8000 engine holds *in flight* -- not what one request may be. The live pool
# (Inkling-2-Mini, adopted 2026-12-11, SIM-007) is 180,832 KV tokens at
# vllm.gpu_memory_utilization=0.95, max_model_len 163840, batch 1024, drafter, max_num_seqs=1.
# Measured: sim.jsonl SIM-007 and the vllm-inkling2-mini container README.
# One sequence is admitted at once, so a client that sizes its window for one
# session puts one x window on this pool. The guard in
# scripts/test-support/test-hermes-agent-wiring.py checks that product.
B70_KV_POOL_TOKENS = 180832
B70_MAX_NUM_SEQS = 1


ESCAPE_GROUP: str | None = None

COMPRESS_GROUPS = tuple(g for g in PRIMARY_GROUPS if g != ESCAPE_GROUP)

CONTEXT_WINDOW_FALLBACKS: dict[str, list[str]] = {
    # No group on :8000 has more headroom than the primary, so an oversized
    # prompt escalates to the other card. card1-llm is the boot lane
    # (qwen4-w8, 524,288), so the escalation stays routable; a downgraded
    # lane (xe-serve 131,071 / 27B :8010) fails loudly again, by design.
    # Over a full window, the card-0 slot escalates to a card-1 lane name.
    "card0-llm": ["card1-llm"],
    # pi's compact-router sends agent-loop requests to the qwen3.8 alias of
    # the same :8000 slot -- it escalates to the same lane (VLLM-064).
    "qwen3.8": ["card1-llm"],
}

FALLBACKS: dict[str, list[str]] = {
    # Card 1 down: compaction still has to run or the session hits the window.
    # Falling back to the session engine is slower, not wrong.
    COMPACT_MODEL: ["card0-llm"],
}


def is_primary_group(model: object) -> bool:
    """True if `model` names a group served by the primary B70 backend.

    Exact match first (the router's own semantics), then the qwen3.8 family
    prefix so a future `qwen3.8-128k` is covered without editing this table.
    """
    if not isinstance(model, str):
        return False
    if model in EXTERNAL_GROUPS:
        return False
    return model in PRIMARY_GROUPS or model.startswith("qwen3.8")


def should_compress(model: object) -> bool:
    """True if the compression pre-call hook should consider this request."""
    if not isinstance(model, str):
        return False
    if model in SMALL_GROUPS or model in EXTERNAL_GROUPS:
        return False
    return model in COMPRESS_GROUPS or model.startswith("qwen3.8")
