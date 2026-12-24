# Engineering References & Prior Art

[Español](REFERENCES.es.md) · Related: [GUARDS.md](GUARDS.md) · [BENCHMARKS.md](BENCHMARKS.md) · [SECURITY.md](../SECURITY.md) · [README](../README.md)

This document records the primary sources, research papers, specifications, and systems-programming references behind every major mechanism in ComandOS. For each approach it states **what comes from external prior art** and **what is specific to ComandOS**.

Every URL below was verified live on 2026-12-24.

---

## 1. Deterministic Anchored Handoff v2 (`<= 6,000` bytes, zero-LLM)

- **Code:** `crates/comandos-server/src/dash/native/context_guard.rs` · `extract_anchored_digest`, `build_anchored_handoff_v2`, `HANDOFF_MAX_BYTES` (`6000`), `fresh_reopen_command`.
- **Problem:** Long-running agent sessions degrade in quality and cost as context grows. Asking the bloated session itself to summarize its own history adds 15–40 s of latency, risks dropping exact file paths/decisions, and can fail outright when the context window is nearly full.
- **Prior art & primary sources:**
  - Anthropic, *Effective Context Engineering for AI Agents* (2025) — structured external note-taking, treating the context window as a finite attention budget, and resetting/compacting long-horizon sessions: <https://www.anthropic.com/research/effective-context-engineering-for-ai-agents>
  - Factory, *Evaluating Context Compression for AI Agents* (2025) — anchored structured summaries with explicit sections (intent, modified files, decisions, next steps) so load-bearing operational anchors are not silently dropped: <https://factory.com/news/evaluating-compression>
- **What is specific to ComandOS:**
  - **Zero-LLM deterministic extraction in Rust:** instead of invoking a model to prose-summarize 200k+ tokens, `extract_anchored_digest` parses the on-disk `.jsonl` transcript directly in milliseconds, extracting the active goal, touched file paths, and the last 8 turns (clipped to 240 chars each), then combines them with live `git status` and the visible tmux pane tail.
  - **Hard 6 KB cap & private atomic write:** strictly truncated to `<= 6,000` bytes (`mode 0600`) and paired with a `.meta.json` pointer to the previous transcript so the fresh session starts cleanly at 0k tokens.

---

## 2. On-Demand Bounded Transcript Query (`query_previous_session`)

- **Code:** `crates/comandos-extensions/src/hub.rs` · `QUERY_HANDOFF_TOOL` (`query_previous_session`, legacy alias `consultar_sesion_anterior`), `query_previous_session`, `HANDOFF_QUERY_MAX_BYTES` (`4800`), `HANDOFF_TRANSCRIPT_TAIL_BYTES` (`8 MiB`).
- **Problem:** If a fresh session immediately reads the old multi-megabyte `.jsonl` transcript to verify one earlier decision, it re-inflates right back to 200k+ tokens.
- **Prior art & primary sources:**
  - Charles Packer, Sarah Wooders, Kevin Lin, Vivian Fang, Shishir G. Patil, Ion Stoica, and Joseph E. Gonzalez, *MemGPT: Towards LLMs as Operating Systems* (arXiv:2310.08560, 2023) — virtual context management separating active in-context memory from external archival/recall storage queried via tool calls: <https://arxiv.org/abs/2310.08560>
  - Anthropic, *Effective Context Engineering for AI Agents* (2025) — just-in-time retrieval over pre-loading full history: <https://www.anthropic.com/research/effective-context-engineering-for-ai-agents>
- **What is specific to ComandOS:**
  - Bounded tail read (`8 MiB`), keyword + recency scoring across Claude/Codex/Gemini/Antigravity JSONL formats, automatic inclusion of the 2 turns *immediately following* the top match (so later corrections/revisions are not missed), strict `4,800`-byte response cap, and canonicalized home-directory confinement preventing path traversal.

---

## 3. Provider-Aware Context Guard & Claude 5-Minute Cold-Cache Notice

- **Code:** `crates/comandos-core/src/harness_contract.rs` · `DEFAULT_WARN_TOKENS` (`220,000`), `DEFAULT_POPUP_TOKENS` (`350,000`); `crates/comandos-server/src/dash/native/context_guard.rs` · `CRITICAL_TOKENS` (`420,000`), `COLD_CACHE_MIN_TOKENS` (`150,000`), `COLD_CACHE_IDLE_SECS` (`300`), `PaneRecord::is_cold_cache`; `hooks/cc-context-guard.sh`.
- **Problem:** Long sessions suffer both accuracy decay and steep token costs—especially on Claude when an idle period expires the prompt cache and forces a full cache rewrite.
- **Prior art & primary sources:**
  - Kelly Hong, Anton Troynikov, and Jeff Huber (Chroma), *Context Rot: How Increasing Input Tokens Impacts LLM Performance* (2025) — empirical demonstration that model accuracy degrades as input length grows, even on simple retrieval and reasoning tasks: <https://www.trychroma.com/research/context-rot>
  - Nelson F. Liu, Kevin Lin, John Hewitt, Ashwin Paranjape, Michele Bevilacqua, Fabio Petroni, and Percy Liang, *Lost in the Middle: How Language Models Use Long Contexts* (TACL Vol. 12, 2024; arXiv:2307.03172) — U-shaped positional degradation and length-driven decline in long-context models: <https://arxiv.org/abs/2307.03172>
  - Anthropic Platform Documentation, *Prompt Caching* — 5-minute default ephemeral TTL (`cache_control: {"type": "ephemeral"}`), cache write premium (~1.25×) vs cache read discount (~0.1×), and full cache-write penalty after 5 minutes of inactivity: <https://platform.claude.com/docs/en/build-with-claude/prompt-caching>
- **What is specific to ComandOS:**
  - Strictly non-blocking multi-tier guard (`warn` / `danger` / `critical`), provider-configurable thresholds via `config/providers.json`, passive `coldCache` flag at `>= 150k` tokens after `300 s` idle on Claude, and a `< 15 ms` debounced shell hook (`hooks/cc-context-guard.sh`) scanning only the last `512 KiB` of the transcript.

---

## 4. Detached 7-Phase Handoff State Machine & Atomic Persistence

- **Code:** `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `Phase`, `HandoffJobs`, `run_fresh`; `crates/comandos-server/src/dash/native/context_guard.rs` · `find_active_busy_children`; `crates/comandos-store/src/files.rs` · `write_atomic`.
- **Problem:** Closing an agent, waiting for its process tree, relaunching a fresh instance in tmux, and confirming handoff delivery spans several seconds and crosses multiple failure boundaries. Running it inline inside an HTTP request breaks if the client disconnects, races with account/model switches, or kills active compilers/git pushes.
- **Prior art & primary sources:**
  - Hector Garcia-Molina and Kenneth Salem, *Sagas*, Proceedings of ACM SIGMOD 1987, pp. 249–259 (DOI: `10.1145/38713.38742`) — structuring long-lived operations as durable, observable multi-step state transitions with explicit failure/recovery states rather than holding a single fragile transaction.
  - Linux Programmer's Manual, `rename(2)` and `fsync(2)` — crash-safe atomic file replacement via temporary file creation (`O_CREAT | O_EXCL`, mode `0600`), `fsync`, and atomic `rename`: <https://man7.org/linux/man-pages/man2/rename.2.html> · <https://man7.org/linux/man-pages/man2/fsync.2.html>
- **What is specific to ComandOS:**
  - 7-phase persisted pane state machine (`preparing → saving → closing → cleaning → starting → sending → done` + typed `error` with `retry` / `force_close` / `dismiss`), one job per `(session, pane)`, cooperative locking against account/model switches (`ops/configure.rs`), busy-child refusal across 21 build/media binaries and 14 `git` subcommands, and `server_restarted` recovery on daemon restart.

---

## 5. Verified `/proc` Process-Tree Cleanup (`proc_tree`)

- **Code:** `crates/comandos-runtime/src/proc_tree.rs` · `snapshot`, `Class`, `Policy`, `reap`, `reap_after_close`, `redact_cmdline`.
- **Problem:** When a coding agent exits, its spawned child processes (MCP hubs, nested agents, orphaned servers) are re-parented to PID 1 / `systemd --user` and can no longer be discovered by walking parent PIDs. Blindly signalling recorded PIDs later risks killing an unrelated process if the OS recycled the PID.
- **Prior art & primary sources:**
  - Linux Programmer's Manual, `proc_pid_stat(5)` — field 22 (`starttime`, clock ticks since boot) uniquely identifies a process instance together with its PID to prevent PID-reuse races: <https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html>
  - Linux Programmer's Manual, `pidfd_open(2)` — the kernel's race-free process-identity design principle motivating start-time re-verification before every signal: <https://man7.org/linux/man-pages/man2/pidfd_open.2.html>
  - `systemd.kill(5)` — `KillMode=process` used by `systemd/tmux.service` so tmux sessions outlive dashboard restarts: <https://man7.org/linux/man-pages/man5/systemd.kill.5.html>
- **What is specific to ComandOS:**
  - Pre-close `/proc` ancestry snapshot classifying descendants into `Agent`, `Infra` (MCP hubs/servers), and `Other` (user builds/dev servers); `Policy::AgentAndInfra` preserves user tasks during handoff while `Policy::Everything` cleans the whole subtree on pane close; exact positive PID + `starttime` re-check right before `SIGTERM` → 2 s grace → `SIGKILL` → 1 s verification; secret redaction in survivor labels.

---

## 6. MCP Hub Progressive Disclosure, Schema Compaction & Disk Spill-Over

- **Code:** `crates/comandos-extensions/src/hub.rs` · `SEARCH` (`search_tools`), `CALL` (`call_tool`), `compact_input_schema`, `spill_large_result`, `SEARCH_TOTAL_BUDGET` (`16 KiB`), `DEFAULT_SPILL_BYTES` (`8 KiB`); `crates/comandos-extensions/src/broker/`.
- **Problem:** Loading dozens of MCP servers directly into every coding agent injects hundreds to ~1,100 tool schemas upfront (up to hundreds of thousands of tokens per turn), and large raw tool payloads quickly saturate the context window.
- **Prior art & primary sources:**
  - Anthropic, *Code Execution with MCP: Building More Efficient Agents* (2025) — progressive disclosure of MCP tools on demand and keeping large intermediate tool outputs out of the model's context window: <https://www.anthropic.com/research/code-execution-with-mcp>
  - Anthropic, *Introducing Advanced Tool Use on the Claude Developer Platform* (2025) — the *Tool Search Tool* pattern for scaling agents across large tool catalogs without preloading every JSON schema: <https://www.anthropic.com/research/advanced-tool-use>
  - Model Context Protocol Specification (`2025-06-18`), *Tools* — JSON-RPC `tools/list`, `tools/call`, and `inputSchema` protocol contract: <https://modelcontextprotocol.io/specification/2025-06-18/server/tools>
- **What is specific to ComandOS:**
  - Two-tool stdio hub (`search_tools`, `call_tool`, with legacy Spanish aliases `buscar_herramientas`, `usar_herramienta`) usable by *any* MCP client—including harnesses that lack native deferred tool search; per-server cached `tools/list` index on disk; budgeted `inputSchema` compaction (`4,096 B` single / `1,500 B` multi / `16 KiB` total); private `0700` disk spill-over for outputs `> 8 KiB` returning a head (`2,200` chars) + tail (`600` chars) preview + JSON structure summary + file path; shared Unix-socket broker (`broker-v2.sock`) avoiding duplicate server processes across sessions.

---

## 7. Human-in-the-Loop Protected Tool Guard

- **Code:** `crates/comandos-extensions/src/hub.rs` · `is_read_only_tool`, `is_protected`, `default_protected_rules`, `approve`, `consume_approval`, `request_interactive_approval` (`INTERACTIVE_APPROVAL_TTL_SECS = 90`).
- **Problem:** Autonomous agents running in permissive/yolo modes across messaging, email, financial, and cloud-infrastructure MCPs must not execute irreversible outbound or destructive actions without explicit human confirmation.
- **Prior art & primary sources:**
  - Model Context Protocol Specification (`2025-06-18`), *Tools — Security Considerations* — human-in-the-loop confirmation before sensitive tool invocations and clear parameter previews: <https://modelcontextprotocol.io/specification/2025-06-18/server/tools>
- **What is specific to ComandOS:**
  - Zero-friction read-only allowlist (`list_*`, `get_*`, `search_*`, `read_*`, etc.), glob-matched server/tool protection rules configurable via `~/.config/comandos/extensions/guard-policy.json`, file-locked (`O_NOFOLLOW`, `0600`) atomic use-counted TTL approvals (`120 s`, `1` use), and 1-click desktop/popup interactive approval (`90 s` timeout) showing exact recipient/subject/body previews.

---

## 8. Network, SSRF & Prompt-Injection Security Boundaries

- **Code:** `crates/comandos-core/src/dashboard_access.rs` · `authority_matches`, `origin_matches_host`, `token_matches`; `crates/comandos-cli/src/mobile/config.rs` · `safe_to_change`; `crates/comandos-runtime/src/news_radar/network.rs` · `fetch`, `public_ip`; `crates/comandos-runtime/src/news_agents.rs` · `SUMMARY_INSTRUCTIONS`, `CHAT_INSTRUCTIONS`.
- **Prior art & primary sources:**
  - IETF RFC 6454, *The Web Origin Concept* — exact `Origin` validation against `Host` to prevent cross-site request forgery and DNS-rebinding attacks against loopback servers: <https://datatracker.ietf.org/doc/html/rfc6454>
  - OWASP Cheat Sheet Series, *Server-Side Request Forgery (SSRF) Prevention* — strict scheme allowlist (`http`/`https`), public-IP resolution check, and manual per-hop redirect validation: <https://cheatsheetseries.owasp.org/cheatsheets/Server_Side_Request_Forgery_Prevention_Cheat_Sheet.html>
  - OWASP Top 10 for LLM Applications, *LLM01: Prompt Injection* — structural separation/delimiting of untrusted external data from system instructions (note: `docs/GUARDS.md` documents the current unescaped-delimiter gap transparently): <https://genai.owasp.org/llmrisk/llm01-prompt-injection/>
  - Tailscale Documentation, *Tailscale Serve* and *Tailscale Funnel* — keeping remote access strictly private inside the tailnet (Serve) and refusing public internet exposure (Funnel): <https://tailscale.com/docs/features/tailscale-serve> · <https://tailscale.com/docs/features/tailscale-funnel>
- **What is specific to ComandOS:**
  - Strict `127.0.0.1:4777` loopback bind, 32-byte constant-time access token (`0600`), workspace-wide `unsafe_code = "forbid"` in Rust (single documented FFI exception in `comandos-app-mac`), and explicit refusal to touch any Tailscale config with Funnel active on a ComandOS endpoint.

---

## 9. 4-Level AskCard Cascade & Failure-Corpus Capture

- **Code:** `crates/comandos-server/src/dash/native/ask/cascade.rs` · `detect`, `record_miss`, `DETECT_DEADLINE` (`2,500 ms`).
- **Design rationale:** Terminal UIs across diverse coding agents change format frequently; a single fragile parser silently drops waiting prompts. ComandOS uses a **graceful-degradation cascade** (visible screen → screen + tmux scrollback → structured transcript record → raw screen fallback within a `2,500 ms` total deadline) paired with automatic deduplicated miss recording (`~/.local/state/comandos/ask-misses`, `0600`, max 40 files) so real-world parser misses build a regression corpus. This pattern is specific to ComandOS.

---

## 10. Runtime Memory & Build-Cache Guards

- **Code:** `mobile/lib/features/desktop/live_surfaces.dart` · `LiveSurfaces` (LRU cap `4`); `crates/comandos-core/src/malloc_tuning.rs` · `PRODUCTION_GLIBC_TUNABLES`; `scripts/rust-build-cache` & `scripts/rust-cache-gc`.
- **Prior art & primary sources:**
  - GNU C Library Manual, *Memory Allocation Tunables* (`GLIBC_TUNABLES`, `glibc.malloc.mmap_threshold=131072`, `glibc.malloc.arena_max=2`) — reducing RSS fragmentation and arena bloat in multi-threaded long-running Linux services.
  - Classic LRU (Least Recently Used) eviction applied to desktop PTY/chat widget trees so inactive tabs release PTY handles, scrollback buffers, timers, and streams.
- **What is specific to ComandOS:**
  - 4-surface desktop LRU cap, server concurrency bounds (`256` connections, `64` WebSockets, `8` blocking threads, `2` concurrent transcript reads), and `16 GiB` admission-controlled Cargo build cache with automatic 7-day artifact recycling.
