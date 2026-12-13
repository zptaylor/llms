# llms (public mirror)

Auto-mirrored (redacted) subset of the private `nixos-config` repo: the
Podman containers that serve local LLM inference on an Intel Arc B70, plus
the host-side vLLM build tree.

- Last synced from private commit `81f324cd4add`.
- How: `scripts/sync-public/sync-public-repo.sh` in the private repo runs a
  deterministic redactor (`scripts/sync-public/redact.py`) and pushes only
  when the redacted tree changes (idempotent — a no-op run commits nothing).
- The redactor strips secrets, personal identities, and network addresses of
  the source host. No secrets or private identifiers should be present.

Synced paths:
  - `containers/ai-host/vllm-qwen3.8-exl3`
  - `containers/ai-host/llama-hermes-3-8b-gguf-nvidia`
  - `containers/ai-host/litellm`
  - `containers/ai-host/memswap`
  - `vllm-qwen38`
  - `containers/ai-host/vllm-inkling2-mini`
  - `containers/ai-host/qwen4-w8`
  - `containers/ai-host/vllm-compact`
  - `containers/ai-host/vllm-qwen3.8-compact`
  - `containers/ai-host/xestrata`
  - `containers/ai-host/xe-serve`
