"""Single source of truth for the local model groups on the Arc B70 pair.

WHY THIS FILE EXISTS
--------------------
Before this, the same group names were hand-copied into four places and kept
drifting:

  1. config.yaml                          router_settings.{fallbacks,context_window_fallbacks}
  2. the DB row "router_settings"         (overrides #1 at runtime!)
  3. custom_callbacks.py                  _FALLBACK_OVERRIDES / _CONTEXT_WINDOW_*_OVERRIDES
  4. context_compressor.py                should_compress()
  5. dotfiles/pi-agent/agent/models.json.tpl   per-model contextWindow

That drift is the bug: the router matches a context_window fallback by EXACT
string equality on the model-group name (litellm/router.py:6960,
`list(item.keys())[0] == model_group`). A group that is missing a key -- or
spelled differently in one of the five files -- silently falls through to
`raise original_exception`, and the client sees a hard HTTP 400. There is no
warning; the only tell is `Received Model Group=<name>` /
`Available Model Group Fallbacks=None` in the router log.

So: declare each group ONCE here, and have the callbacks/compressor read it.

Live state (muse dual replica, containers/ai-host/muse-dual-replica):
muse-deep (:8110, card 0, 524,288) and muse-wide (:8111, card 1, 262,144)
both serve muse-glimmer-1.5. The old memswap pair (qwen3.8 on :8000 /
nex-n2.5-mini on :8003) and the card-1 Strata/qwen4 lanes are retired; no
group in this file may name them.

ADDING A MODEL
--------------
Append one entry to PRIMARY_GROUPS (a primary session group, muse-deep/muse)
or SMALL_GROUPS (the aux rows) or EXTERNAL_GROUPS (a lane that is neither a
primary session group nor a child target), rebuild the proxy, done.
Everything that matters -- the compressor gate, the fallback maps, the
/fallback wiring -- is derived from this table.

Keep it dependency-free: this module is imported by litellm callbacks inside
the container, which has no repo on sys.path beyond this directory.
"""
from __future__ import annotations

# The small/aux lane: the cap-1 aux rows. hermes' auxiliary work
# (compression, title, review) rides these, not the primary session groups.
SMALL_MODEL = "muse-aux"

# The compaction lane: the wide replica, muse (:8111, 262,144). The old
# on-demand `compact` group (:8004/:8010) is unregistered; re-run
# register-compact.sh to bring it back. A primary group on purpose: no
# vram_swap rewriting, and the compressor must never touch a summarization
# request (see SMALL_GROUPS / should_compress).
COMPACT_MODEL = "muse"

# Delegation/child targets: any live group that sets a tool parser and does
# not share the primary session's KV pool. The muse-wide replica (:8111) is
# the delegation target; the aux rows are valid child targets too.
CHILD_GROUPS = ("muse", "muse-aux", "muse-deep-aux")

# Aux rows: the compressor must never touch their requests, and the output
# cap gates on is_primary_group (which excludes these).
EXTERNAL_GROUPS = (
    "muse-aux",
    "muse-deep-aux",
)

PRIMARY_GROUPS = (
    # muse-deep/muse: the dual-replica session groups. Main rows must not be
    # in SMALL/EXTERNAL. The output cap gates on is_primary_group and reads
    # :8000 metrics, so muse rows fail open by design; the row max_tokens
    # 16384 bounds output.
    "muse-deep",
    "muse",
)

# Aux rows only. COMPACT_MODEL ("muse") is a primary session group, so it is
# deliberately NOT here: should_compress must stay live for its sessions.
SMALL_GROUPS = (
    "muse-aux",
    "muse-deep-aux",
)

DEFAULT_BACKEND_WINDOW = 262144  # wide-replica window; conservative default for unknown groups
BACKEND_WINDOW: dict[str, int] = {
    # muse dual-replica: engine windows.
    "muse-deep": 524288,
    "muse-deep-aux": 524288,
    "muse": 262144,
    "muse-aux": 262144,
}


def backend_window(model: str) -> int:
    """Total token window of the backend a group resolves to."""
    return BACKEND_WINDOW.get(model, DEFAULT_BACKEND_WINDOW)


# Legacy single-sequence guard constants, kept for
# scripts/test-support/test-hermes-agent-wiring.py, which bounds the
# client window by pool / max_num_seqs - max_tokens. The live muse engines
# run 4/8 slots, so these are the conservative bound, not the engine shape.
B70_KV_POOL_TOKENS = 524288
B70_MAX_NUM_SEQS = 1


ESCAPE_GROUP: str | None = None

COMPRESS_GROUPS = tuple(g for g in PRIMARY_GROUPS if g != ESCAPE_GROUP)

CONTEXT_WINDOW_FALLBACKS: dict[str, list[str]] = {
    # muse dual-replica: muse -> muse-deep is a real escalation
    # (262,144 -> 524,288); muse-deep -> muse is the loud-fail formality.
    "muse-deep": ["muse"],
    "muse": ["muse-deep"],
}

FALLBACKS: dict[str, list[str]] = {
    # Wide replica (COMPACT_MODEL) down: compaction still has to run or the
    # session hits the window. muse-deep (card 0) is the fallback; different
    # model, slower decode, but summarization still runs.
    COMPACT_MODEL: ["muse-deep"],
    # muse dual-replica: group fallbacks land in the router_settings DB row
    # at cutover via gen-model-group-config.py --emit-sql (not per-row).
    "muse-deep": ["muse"],
}


def is_primary_group(model: object) -> bool:
    """True if `model` names a primary session group (muse-deep / muse).

    Exact match only -- the router's own semantics. Non-string models and
    aux (EXTERNAL) groups are never primary.
    """
    if not isinstance(model, str):
        return False
    if model in EXTERNAL_GROUPS:
        return False
    return model in PRIMARY_GROUPS


def should_compress(model: object) -> bool:
    """True if the compression pre-call hook should consider this request."""
    if not isinstance(model, str):
        return False
    if model in SMALL_GROUPS or model in EXTERNAL_GROUPS:
        return False
    return model in COMPRESS_GROUPS
