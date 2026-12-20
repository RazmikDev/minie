# ADR-0016: Select an installed Ollama model

**Status:** Accepted. Extends ADR-0001 and the offline policy in ADR-0015.

Apple's system model remains the default. The CLI can select a local Ollama model
by tag for chat, single requests and diagnostics. The adapter connects to the
Ollama daemon on IPv4 loopback, disables proxies and redirects, and inspects the
tag for local model metadata before sending a prompt. Model installation is a
separate user action.

Both adapters implement the same model interface. Ollama returns incremental text
and accepts JSON Schema for structured decisions. Tool calls continue through the
existing dispatcher and its permission checks.
