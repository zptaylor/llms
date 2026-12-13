# LiteLLM — open TODOs

Models are DB-managed (`store_model_in_db: true`); seed/row definitions live in
the `register-*.sh` scripts next to this file, not here. Historical "add model
X" items are done and were removed from this list.

1. **Memswap pair promotion** (tracked in `docs/vllm-memswap.md`): flip
   `MEMSWAP_ENABLED=true` + `autostart_members` in `docker-compose.yml`, remove
   `-mult` from service ordering, and re-run `register-memswap-models.sh` +
   `register-qwen3.8-aliases.sh` once the pair is verified awake-and-swapping.
2. **Context-window escalation has no bigger rung.** `qwen3.8-96k` resolves to
   the same `:8000` backend as `qwen3.8`, so it adds no headroom and must never
   be a `context_window_fallbacks` target. The full-window groups escalate to
   `qwen3.8-flash` on the other card, which is smaller than the 262,144 window.
   Real protection is pi's `contextWindow` plus the compression hook.
