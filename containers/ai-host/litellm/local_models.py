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

# The compaction/child lane: card1-llm (muse-dual wide replica, :8111, 262,144). The old
# on-demand `compact` group (:8004/:8010) is unregistered; re-run
# register-compact.sh to bring it back. A SMALL group on purpose: no
# vram_swap rewriting, and the compressor must never touch a summarization
# request. pi reaches it through the split virtual model, which routes only
# `reason: "direct"` requests here.
COMPACT_MODEL = "card1-llm"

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
EXTERNAL_GROUPS = (
    "qwen3.8-flash",
    "card1-llm",
    # muse aux rows: the compressor must never touch a summarisation
    # request (DECISIONS doc F6).
    "muse-deep-aux",
    "muse-aux",
)

PRIMARY_GROUPS = (
    # ai-host-llm: the coding-agent default session group. Glimmer trial (D2=C,
    # 2026-12-19): the :8000 row is BLOCKED, so the group is card-1 Qwen4 only
    # (524,288); restore both rows at rollback.
    "ai-host-llm",
    # muse-deep/muse: dual-replica trial lanes
    # (docs/muse-dual-replica-plan.md rev 3). Main rows must not be
    # in SMALL/EXTERNAL (DECISIONS doc F6). The output cap gates on
    # is_primary_group and reads :8000 metrics, so muse rows fail open
    # by design; the row max_tokens 16384 bounds output.
    "muse-deep",
    "muse",
)

SMALL_GROUPS = (
    SMALL_MODEL,
    COMPACT_MODEL,
    "muse-deep-aux",
    "muse-aux",
)

DEFAULT_BACKEND_WINDOW = 524288  # card-1 lane window; the qwen3.8 alias serves qwen4-35b-a3b-w8 on :8095 during the Glimmer trial (2026-12-19)
BACKEND_WINDOW: dict[str, int] = {
    # Strata lane (on demand): setup's --max-context. qwen4-w8 is the boot
    # default on :8095 and serves 524,288 (int8-v4 KV pool; see
    # containers/ai-host/qwen4-w8/README.md).
    "qwen3.8-flash": 262144,
    "card1-llm": 262144,  # muse-dual wide replica, :8111
    "ai-host-llm": 524288,
    # muse dual-replica (plan rev 3): engine windows.
    "muse-deep": 524288,
    "muse-deep-aux": 524288,
    "muse": 262144,
    "muse-aux": 262144,
}


def backend_window(model: str) -> int:
    """Total token window of the backend a group resolves to."""
    return BACKEND_WINDOW.get(model, DEFAULT_BACKEND_WINDOW)


# What the engines hold *in flight* -- not what one request may be. :8000 runs
# Muse Glimmer 1.5 (xe-serve): KV pool 1,048,576 tokens (int4 global, batch 1 --
# the engine rejects --max-concurrent for muse_glimmer). card1 :8095 runs
# qwen4-w8 (Xenithium): KV pool 524,288 tokens (XEN_CONTEXT=524288, int8-v4
# pool, XEN_SLOTS=1, TP1). One sequence is admitted at once on each engine, so
# a client that sizes its window for one session puts one x window on the pool.
# The guard in scripts/test-support/test-hermes-agent-wiring.py checks that product.
B70_KV_POOL_TOKENS = 524288
B70_MAX_NUM_SEQS = 1


ESCAPE_GROUP: str | None = None

COMPRESS_GROUPS = tuple(g for g in PRIMARY_GROUPS if g != ESCAPE_GROUP)

CONTEXT_WINDOW_FALLBACKS: dict[str, list[str]] = {
    # ai-host-llm resolves to :8110 (muse-deep, 524,288); escalate to the
    # wide lane on oversize.
    "ai-host-llm": ["muse"],
    # muse dual-replica (plan rev 3): muse -> muse-deep is a real
    # escalation (262,144 -> 524,288); muse-deep -> muse is the
    # loud-fail formality.
    "muse-deep": ["muse"],
    "muse": ["muse-deep"],
}

FALLBACKS: dict[str, list[str]] = {
    # Card 1 down: compaction still has to run or the session hits the window.
    # muse-deep (card 0) is the fallback; different model, slower decode,
    # but summarization still runs.
    COMPACT_MODEL: ["muse-deep"],
    # muse dual-replica (plan rev 3): group fallbacks land in the
    # router_settings DB row at cutover via gen-model-group-config.py
    # --emit-sql (not per-row).
    "muse-deep": ["muse"],
    "muse": ["muse-deep"],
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
