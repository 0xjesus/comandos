# ComandOS guards

[Español](GUARDS.es.md) · Related: [REFERENCES.md](REFERENCES.md) · [BENCHMARKS.md](BENCHMARKS.md) · [SECURITY.md](../SECURITY.md) · [README](../README.md)

This document lists the limits, locks and checks that ComandOS enforces, with the exact value of each one and the place in the code where it lives. It also lists what is not protected.

- **Verified at:** commit `82d02ec5`, on 2026-12-24. Every value below was read in the source file at that commit.
- **How to read the tables:** *Guard* is what is protected. *Exact value* is the number or rule in the code. *Where* is the path from the repository root plus the symbol (constant, function or unit key); there are no line numbers because they change with every commit. *Notes* holds caveats.
- **Scope:** the Rust workspace, the Flutter app under `mobile/`, the scripts under `scripts/` and the units under `systemd/`. Files that are not in the repository are marked as such.
- A value that says "on this machine" was observed on the maintainer's machine on that date. It is not a property of the code.

## Quick reference

| Area | Guard | Exact value |
|---|---|---|
| Context Guard | Warning, high and critical levels | 220,000 / 350,000 / 420,000 tokens; it warns and never blocks |
| Context Guard | Clean handoff document | At most 6,000 bytes, mode 0600; 100 files or 30 days kept |
| Context Guard | Live handoff | 7 phases, one job per pane, refused with `409` while one of 21 busy programs runs |
| Context Guard | Process cleanup (`proc_tree`) | `SIGTERM`, 2 s, `SIGKILL`, check of up to 1 s; exact pids with matching start time only |
| Performance | Live surfaces in the desktop app | 4, least recently used is disposed |
| Performance | Server limits | 256 connections, 64 WebSockets, 8 blocking threads, 2 transcript reads at a time |
| Performance | Build cache | 16 GiB allocated, 16 GiB free, one build at a time |
| Security | Network surface | `127.0.0.1:4777` only; Host allowlist, Origin equal to Host, 32-byte token; Tailscale Serve, never Funnel |
| Security | `unsafe` Rust | Forbidden in the workspace; one exception, the macOS app (35 uses, all in `ffi/`) |
| Operations | Popups | 8 at most; none for `context_limit`, `info` or `done` while ComandOS has focus |

## 1. Context Guard

The Context Guard watches how many tokens each agent pane carries and pushes the person towards a clean handoff before the session gets expensive. **It never blocks**: no route refuses a prompt because of its token count. "2B" and "3E" in the code are names of interface variants (2B is the merged chip and popover on the right of the pane header; 3E is the foldable guard inside the pane). They are not levels.

### 1.1 Levels and measurement

| Guard | Exact value | Where | Notes |
|---|---|---|---|
| Warning level | 220,000 tokens | `crates/comandos-core/src/harness_contract.rs` · `DEFAULT_WARN_TOKENS`; `config/providers.json` · `warnTokens` | Guard status `warn` (amber chip and strip). The pane is listed in `contextWarnings` of `GET /session-feed`. Configurable per provider; the 8 entries that declare it (of 11) set 220000 today. |
| High level | 350,000 tokens | `crates/comandos-core/src/harness_contract.rs` · `DEFAULT_POPUP_TOKENS`; `config/providers.json` · `popupTokens` | Guard status `danger`. A `context_limit` alert with severity `high` enters `contextAlerts` and comes back on every new prompt while the pane stays at or above this level. |
| Critical level | 420,000 tokens, or 2 ignored prompts | `crates/comandos-server/src/dash/native/context_guard.rs` · `CRITICAL_TOKENS`, `CRITICAL_IGNORED_COUNT`, `compute_severity` | Only the severity label changes to `critical`. Nothing else is restricted. |
| Cold cache notice (Claude only) | 150,000 tokens and 300 s idle | `crates/comandos-server/src/dash/native/context_guard.rs` · `COLD_CACHE_MIN_TOKENS`, `COLD_CACHE_IDLE_SECS`, `PaneRecord::is_cold_cache` | Passive flag `coldCache` in the guard health; the status becomes `warn`. Claude's prompt cache lasts 5 minutes, so resuming after that pays the full cache write. |
| What counts as context | `input + cache_creation + cache_read` of the last turn | `crates/comandos-server/src/dash/native/context_guard.rs` · `sum_context_usage`, `JSONL_TAIL_BYTES` | Read from the last 128 KiB of the transcript. Output tokens are not counted. |
| Check cadence | Every 10 s in the background; at most once every 5 s on a poll | `crates/comandos-server/src/dash/native/context_guard.rs` · `MONITOR_INTERVAL`, `POLL_MIN_INTERVAL` | |
| It never blocks | The hook always exits 0. Modal dialogs and `cc-notifyd` popups for `context_limit` need `COMANDOS_CONTEXT_POPUPS=1` | `hooks/cc-context-guard.sh`; `crates/comandos-server/src/dash/native/context_guard.rs` · `blocking_popups_enabled` | Off by default: only chips, strips and bars. With popups on, "ignore this prompt" unlocks after 3 s (`IGNORE_COOLDOWN_SECS`) and lasts one prompt. |
| Agent-side hook | Warns at 220,000 and 350,000 tokens; reads the last 512 KiB; repeats every 10 tool calls; warns above 3 images; warns on `sleep` of 3 s or more | `hooks/cc-context-guard.sh` · `warn_tokens`, `popup_tokens`, `tail_bytes`, `debounce_calls`, `max_screenshots` | Adds text to the agent's context; it does not stop the tool. Each value can be overridden with `CC_CONTEXT_*`. |
| `query_previous_session` (alias: `consultar_sesion_anterior`) | Reply of at most 4,800 bytes; reads the last 8 MiB of the old transcript; 1 to 10 turns (6 by default) | `crates/comandos-extensions/src/hub.rs` · `QUERY_HANDOFF_TOOL`, `HANDOFF_QUERY_MAX_BYTES`, `HANDOFF_TRANSCRIPT_TAIL_BYTES` | The MCP tool a new session uses to ask the previous one, instead of reading its transcript. Exposed via `search_tools` / `call_tool` (legacy aliases `buscar_herramientas` / `usar_herramienta`). Sources: [REFERENCES.md §2](REFERENCES.md#2-on-demand-bounded-transcript-query-query_previous_session). |
| Tool search replies | 16 KiB in total; a schema takes at most 4,096 bytes when there is one result and 1,500 when there are several | `crates/comandos-extensions/src/hub.rs` · `SEARCH_TOTAL_BUDGET`, `SCHEMA_BUDGET_SINGLE`, `SCHEMA_BUDGET_MULTI` | Keeps the MCP catalog out of the agent's context. |
| Large tool replies go to disk | Over 8 KiB (8,192 bytes); the file is kept 24 h; the reply keeps the first 2,200 and last 600 characters | `crates/comandos-extensions/src/hub.rs` · `DEFAULT_SPILL_BYTES`, `SPILL_TTL_SECS`, `SPILL_PREVIEW_HEAD_CHARS`, `SPILL_PREVIEW_TAIL_CHARS` | `COMANDOS_HUB_SPILL_BYTES` changes the threshold. The folder is created with mode 0700. |

### 1.2 Clean handoff: document, lock and refusals

| Guard | Exact value | Where | Notes |
|---|---|---|---|
| Handoff document | At most 6,000 bytes, mode 0600; the newest 100 files are kept, none older than 30 days | `crates/comandos-server/src/dash/native/context_guard.rs` · `HANDOFF_MAX_BYTES`, `HANDOFF_MAX_FILES`, `HANDOFF_TTL_SECS` | The file name is reserved first and the content enters with an atomic write. |
| One job per pane | Key `(session, pane)`. A second request attaches to the running job. A click within 15 s of the end returns the finished job; a finished job stays visible 60 s | `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `HandoffJobs::claim`, `ALREADY_DONE_WINDOW`, `DONE_TTL` | A poisoned mutex is recovered instead of propagating the panic. |
| The job outlives the client and a restart | Runs in its own task. Saved to `session-handoffs/.jobs/<session>-p<pane>.json`, mode 0600 in a 0700 folder. After a dashboard restart an unfinished job becomes `error` `server_restarted` with `retry` and `dismiss` | `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `HandoffJobs::persist`, `HandoffJobs::load`, `MEMBERS_SAVED_MAX` | At most 400 process rows are saved with the job. |
| Refuses while work is running | 21 programs and 14 `git` subcommands, searched up to 6 levels below the agent: `409 busy_children` unless `force: true` | `crates/comandos-server/src/dash/native/context_guard.rs` · `find_active_busy_children` (`BUSY_BINS`, `BUSY_GIT_SUBCMDS`) | Programs: `cargo`, `rustc`, `gradle`, `gradlew`, `flutter`, `dart`, `npm`, `pnpm`, `yarn`, `bun`, `pytest`, `playwright`, `rclone`, `docker`, `make`, `cmake`, `gcc`, `g++`, `clang`, `ffmpeg`, `blender`. Git: `push`, `pull`, `fetch`, `clone`, `rebase`, `merge`, `commit`, `checkout`, `switch`, `worktree`, `cherry-pick`, `bisect`, `gc`, `fsck`. The reply names at most 5. |
| Excludes an account or model switch | Handoff answers `409 operation_in_progress`; the switch answers 409 while a job holds the pane. A journal row untouched for 180 s stops blocking | `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `CONFIG_RUNNING_STATES`, `CONFIG_RECENT_SECS`; `crates/comandos-server/src/dash/native/ops/configure.rs` · `HANDOFF_BUSY` | Both operations type `/exit` and relaunch in the same pane. |
| A split cannot be closed mid-job | `409 handoff_in_progress`; the × of the split is disabled | `crates/comandos-server/src/dash/native/terminal.rs` · `panes`; `mobile/lib/features/desktop/split_close_key.dart` · `SplitCloseKey` | |
| Protected sessions | `hub` and `control` are never ended by `exit-pane` | `crates/comandos-server/src/dash/native/context_guard.rs` · `PROTECTED_EXIT_SESSIONS` | |
| Request wait | 110 s for a synchronous request; 8 s of pre-validation for `async: true` | `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `SYNC_WAIT`, `ASYNC_WAIT` | The job keeps running after the request returns. |
| Progress strip (client) | Asks `GET /api/session/handoff-status` every 500 ms, only while a job runs and the app is visible. "Force" stays on offer 10 s after `busy_children`. A job nobody answers about for 20 s stops showing as running | `mobile/lib/features/notifications/handoff_controller.dart` · `HandoffController` (`pollInterval`, `forceWindow`, `staleAfter`); `mobile/lib/features/notifications/handoff_progress_strip.dart` · `HandoffProgressStrip` | No running job, no timer. |

### 1.3 The live handoff state machine

A handoff with relaunch goes through seven phases: `preparing → saving → closing → cleaning → starting → sending → done`. Without relaunch there are five (`preparing`, `saving`, `closing`, `cleaning`, `done`), and "End" uses four (`preparing`, `closing`, `cleaning`, `done`). Any phase can end in `error`, which carries a stable code, the literal message and the actions allowed (`retry`, `force_close`, `dismiss`). Source: `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `Phase`, `run_fresh`, `close_and_finish`, `start_and_deliver`, `finish_delivery`.

| Phase | What it does | Moves on when | Fails with |
|---|---|---|---|
| `preparing` | Checks that no account or model switch is running, that the pane exists and belongs to the session, that a recognized agent runs under it and is in the foreground of its terminal, that the engine can be relaunched (9 known) and that no busy program hangs from it | Every check passes | A rejection, with nothing touched and no job kept: `operation_in_progress`, `pane_moved`, `no_agent`, `agent_not_foreground`, `unknown_harness`, `busy_children` (409); `pane_not_found` (404); `tmux_unavailable` (503) |
| `saving` | Captures the terminal and the git state and writes the handoff document | The file exists and is not empty | `capture_failed`, `write_failed`. The agent is still open |
| `closing` | Types the agent's exit. If the agent is not in the foreground, or tmux cannot type, sends `SIGTERM` to its exact pid | Always moves on; the result is checked in `cleaning` | — |
| `cleaning` | Force-kills the agent if it is still alive, then reaps the process tree photographed in `preparing` (section 1.4) and waits for the pane: 6 s, or 900 ms when an earlier attempt already typed the relaunch | The agent is gone; with relaunch, the pane also shows a shell or is dead | `agent_stuck` (offers `force_close`), `pane_not_shell`, `pane_gone`, `agent_changed`, `tmux_unavailable` |
| `starting` | Types the relaunch command in the free shell, or uses `respawn-pane` if the pane died | A new agent process appears under the pane within 15 s | `launch_failed` (the prompt came back, the pane died, or the 15 s ran out), `pane_gone`, `tmux_unavailable` |
| `sending` | Looks for the handoff file path in the `argv` of the new agent, for up to 5 s | Always moves on. `delivery` is `argv` or `unconfirmed` | — (an unconfirmed delivery ends in `done` with a note to check the pane) |
| `done` | Clears the pane's alert and forgets the saved job | — | — |

Limits of the machine: `START_LIMIT` 15 s, `PANE_READY_LIMIT` 6 s, `PANE_RECHECK_LIMIT` 900 ms, `DELIVERY_LIMIT` 5 s; a tmux query is tried 3 times with 400 ms between tries (`TMUX_TRIES`, `TMUX_RETRY_PAUSE`); the old session's alert is ignored for 120 s after the handoff (`STALE_IDENTITY_TTL`); at most 12 survivors are listed.

### 1.4 `proc_tree`: verified cleanup of the process tree

| Guard | Exact value | Where | Notes |
|---|---|---|---|
| Photo before closing | The pane's process tree is read from `/proc` before the agent is closed. Each process is `Agent`, `Infra` or `Other` | `crates/comandos-runtime/src/proc_tree.rs` · `snapshot`, `Class` | Once the agent dies its children are re-parented and can no longer be found by ancestry. `Infra` is an MCP hub or server: `cc-extensions`, `comandos-extensions`, `mcp-server-*`, `mcp_server_*`, `*-mcp`, `*-mcp-server`, `@modelcontextprotocol` packages, and their children. |
| What is killed | Handoff with relaunch: nested agents, infrastructure and their descendants; the person's tasks (dev servers, builds) are kept and listed as survivors. "End", "force close" and closing the pane: everything under the agent | `crates/comandos-runtime/src/proc_tree.rs` · `Policy::AgentAndInfra`, `Policy::Everything`, `plan` | Never the pane's root shell. Only what descends from the agent. |
| Who can be signalled | Exact positive pids only, and only if the start time (`/proc/<pid>/stat`, field 22) still matches the photo. Never pid 1, never the dashboard itself, never a process group or a pattern | `crates/comandos-runtime/src/proc_tree.rs` · `send`, `alive` | The check runs again right before each signal, so a recycled pid is not touched. |
| Sequence and verification | `SIGTERM` (closest to the root first), 2 s of grace, `SIGKILL`, then a check of up to 1 s. Returns the ones still alive | `crates/comandos-runtime/src/proc_tree.rs` · `reap`, `wait_gone` | A zombie counts as gone. Polls every 50 ms. |
| After `kill-pane` or `kill-session` | A separate thread gives tmux's `SIGHUP` 600 ms and then reaps what is still alive from the photo | `crates/comandos-runtime/src/proc_tree.rs` · `reap_after_close` | One thread per close, alive about 4 s at most. The reply does not wait for it. |
| Secrets in process labels | Values after `--token`, `--api-key`, `NAME_TOKEN=…` and credentials in URLs become `***`; a label is at most 60 characters | `crates/comandos-runtime/src/proc_tree.rs` · `redact_cmdline`, `label` | These labels travel to the clients in `survivors`. |

## 2. Performance and resources

| Guard | Exact value | Where | Notes |
|---|---|---|---|
| Live surfaces in the desktop app (LRU) | 4: the one on screen plus the three most recent | `mobile/lib/features/desktop/live_surfaces.dart` · `LiveSurfaces.defaultCap`; `mobile/lib/features/desktop/desktop_shell.dart` · `liveSurfaceCap` | A surface is one session in one mode (terminal or chat). The one that falls out is removed from the tree, so its PTY, timers, controllers and streams are disposed. |
| Terminal scrollback | 8,000 lines | `mobile/lib/features/desktop/native_terminal_pane.dart` · `_initTerminal` | |
| Concurrent transcript reads | 2. A third waits up to 1,500 ms and then gets `429` | `crates/comandos-server/src/dash/native/chat.rs` · `gate`, `GATE_WAIT` | |
| Transcript window | 1,536 KiB, growing ×4 up to 24 MiB; 80 messages; page limit 200; 400,000 characters per message | `crates/comandos-server/src/dash/native/chat.rs` · `TAIL`, `MAX_TAIL`, `MAX_MESSAGES`, `MAX_LIMIT`, `MAX_TEXT` | |
| Server connections | 256 connections, 64 WebSockets, 64 KiB of headers | `crates/comandos-server/src/dash/mod.rs` · `limits` | |
| Server timeouts | Headers 30 s, body 30 s, handler 120 s, write 30 s | `crates/comandos-server/src/dash/mod.rs` · `limits` | |
| Request body size | 20,000,000 bytes; `/stt` 100,000,000; `DELETE` 64,000 | `crates/comandos-core/src/dashboard_access.rs` · `content_length` | Larger bodies get `413`. |
| Blocking threads | 8; an idle one retires after 2 s | `crates/comandos-server/src/dash/mod.rs` · `MAX_BLOCKING_THREADS`, `BLOCKING_KEEP_ALIVE`, `runtime` | The network runs on a single thread. |
| Message text | 200,000 characters | `crates/comandos-server/src/dash/native/message.rs` · `MAX_CHARS` | |
| `/state` cache | 1,200 ms | `crates/comandos-server/src/dash/native/states/cache.rs` · `TTL_MS` | |
| Slash command catalog | 16 sets in memory; folders looked at every 30 s at most and re-read after 600 s; 500 commands; the first 4,096 bytes of each file | `crates/comandos-server/src/dash/native/slash_catalog.rs` · `CACHE_CAP`, `CHECK_EVERY`, `HARD_TTL`, `MAX_COMMANDS`, `HEAD_BYTES` | Serves `GET /commands/slash`. It never runs a CLI. |
| Allocator tuning | `GLIBC_TUNABLES=glibc.malloc.mmap_threshold=131072:glibc.malloc.arena_max=2` | `crates/comandos-core/src/malloc_tuning.rs` · `PRODUCTION_GLIBC_TUNABLES` | The systemd drop-in that applies it is not in the repository. |
| Build cache budget | 16 GiB allocated and 16 GiB free (16,777,216 KiB each); one build at a time | `scripts/rust-build-cache` · `task_max`, `task_min_free`, `task_check_budget` | Admission control, checked before and after each command. Environment variables can only tighten it. `--target-dir` and `--config` are refused. |
| Build cache recycling | `.rlib`, `.rmeta` and `.d` files untouched for 7 days, keeping the 2 newest variants per crate and profile | `scripts/rust-cache-gc` · `MIN_AGE`, `KEEP_VARIANTS`, `ARTIFACT` | Development tool. It stops if it finds an active compiler or a process it cannot inspect. |
| Cargo profiles | `dev` and `test`: `debug = 0`, `incremental = false`. `release`: `lto = "thin"`, `codegen-units = 1`, `strip = "symbols"` | `Cargo.toml` · `[profile.dev]`, `[profile.test]`, `[profile.release]` | |
| Memory or CPU limits on the services | None on `cc-dash`, `cc-notifyd`, `tmux` or `comandos-broker-v2`. Only the superseded v1 unit `comandos-broker.service` has `MemoryMax=24G`. No unit sets `CPUQuota` | `systemd/cc-dash.service`, `systemd/cc-notifyd.service`, `systemd/tmux.service`, `systemd/comandos-broker-v2.service`, `systemd/comandos-broker.service` | `install.sh` installs `comandos-broker-v2.service`, not the v1 unit. |
| `0x-performance-intenso` review | A review gate in the development process, not a runtime mechanism. An auditor of CPU, RAM, FPS, battery, network and leaks that answers `VERDE`, `AMARILLO` or `ROJO`, can veto a change and lists up to 12 findings | `~/.agents/skills/0x-performance-intenso/SKILL.md` (outside the repository) | The commits of Waves 1 to 3 record its verdict in their message. |

## 3. Security and network

| Guard | Exact value | Where | Notes |
|---|---|---|---|
| No `unsafe` Rust | `unsafe_code = "forbid"` for the workspace. The macOS app is the one exception: `deny`, with 35 uses, all under `src/ffi/` | `Cargo.toml` · `[workspace.lints.rust]`; `crates/comandos-app-mac/Cargo.toml` · `[lints.rust]` | `xtask` has no `[lints]` section, so the workspace rule does not reach it (it has no `unsafe` today). |
| Loopback only | Binds `127.0.0.1:4777` | `crates/comandos-server/src/dash/mod.rs` · `bind`, `DEFAULT_PORT` | |
| Host allowlist | Exactly one `Host`: `127.0.0.1`, `[::1]`, `[::ffff:127.0.0.1]`, `*.localhost` or `*.ts.net`. Otherwise `403` | `crates/comandos-core/src/dashboard_access.rs` · `authority_matches`, `HOST_DENIED` | Applies to every request. |
| Origin must equal Host | At most one `Origin`, with the same host and port as `Host`. Otherwise `403` | `crates/comandos-core/src/dashboard_access.rs` · `origin_matches_host`, `ORIGIN_DENIED` | |
| Access token | 32 random bytes, file `~/.claude/hooks/dash-token` with mode 0600, constant-time comparison. Without it, `401` | `crates/comandos-server/src/dash/token.rs` · `access_token_at`, `TOKEN_FILE`; `crates/comandos-core/src/dashboard_access.rs` · `token_matches`, `security_gate` | Accepted in `Authorization: Bearer`, `X-Comandos-Token`, the `cc_token` cookie or `?token=`. A direct loopback client does not need it. |
| Token-gated `GET` routes | 66 path prefixes, among them `/state`, `/api/`, `/chat/media`, `/voice/` and `/commands/slash` | `crates/comandos-core/src/dashboard_access.rs` · `API_GET`, `request_admission` | A `GET` outside the list only passes the Host check (see Known gaps). Every other method passes the full gate. |
| Remote access | Tailscale Serve only. `cc-mobile` refuses to touch a configuration that has Funnel active on a ComandOS endpoint | `crates/comandos-server/src/dash/native/remote.rs` · `serve_path`; `crates/comandos-cli/src/mobile/config.rs` · `safe_to_change` | The server never issues a `funnel` command. |
| Popup daemon (`cc-notifyd`) | Binds `127.0.0.1`; the peer must be loopback and a cross-site `Origin` gets `403`; body of at most 200,000 bytes, 100 headers, 60 s to read | `crates/comandos-notifyd/src/entry.rs` · `listen`; `crates/comandos-notifyd/src/http.rs` · `is_loopback_peer`, `origin_allowed`, `MAX_BODY`, `MAX_HEADERS`, `READ_TIMEOUT` | Only `POST /notify` is served. |
| Web terminal, legacy `ttyd` mode | `ttyd` is started with `-i 127.0.0.1` | `crates/comandos-cli/src/webterm.rs` · `run_with` | Reached from outside only through Tailscale Serve. With `--term native` there is no `ttyd`: `comandos dash` serves `/term/` itself on port 4777. |
| News fetcher | `http` and `https` only, public addresses only, 8 redirects followed by hand and checked one by one, 2,500,000 bytes, 15 s, URL of at most 16 KiB | `crates/comandos-runtime/src/news_radar/network.rs` · `fetch`, `public_ip`, `Request::default`, `MAX_URL_BYTES` | |
| Untrusted text in news prompts | Wrapped in `<fuente>` and declared untrusted data whose instructions must not be followed | `crates/comandos-runtime/src/news_agents.rs` · `SUMMARY_INSTRUCTIONS`, `CHAT_INSTRUCTIONS` | The text is not escaped (see Known gaps). |
| SSH host fields | Alias limited to letters, digits and `. _ -`; host name, user, port and identity reject every control character | `crates/comandos-server/src/dash/native/ssh.rs` · `ssh_block` | Prevents injecting a directive such as `ProxyCommand` into `~/.ssh/config`. |
| Atomic private writes | Temporary file created exclusively with mode 0600, `fsync`, then `rename`. A new file ends as 0600; an existing one keeps its mode | `crates/comandos-store/src/files.rs` · `write_atomic` | |
| Secret redaction | Yes: events of the Grok adapter, and process labels in handoff survivors. No: transcripts, pane captures, popups, push notifications and `state/<project>.json` | `crates/comandos-runtime/src/hooks/grok_redact.rs` · `redact`; `crates/comandos-runtime/src/proc_tree.rs` · `redact_cmdline` | |
| `cc-token-doctor` | A local audit script (tokens, resources, file permissions) that the dashboard looks up in `~/.local/bin` and runs on request | `crates/comandos-server/src/dash/native/system_health.rs` · `find_doctor_bin` | The script is not versioned in this repository. |

## 4. Operations and interface

| Guard | Exact value | Where | Notes |
|---|---|---|---|
| tmux outlives the app | `KillMode=process`, `ManagedOOMPreference=avoid`, `exit-empty off`, `exit-unattached off` | `systemd/tmux.service` · `ExecStart`, `KillMode`, `ManagedOOMPreference` | On this machine the running server lives in a hand-made transient scope, not in this unit (see Known gaps). |
| Tests never touch your tmux | Own socket `-S <dir>/tmux-<uid>/default`, `-f /dev/null`, folder 0700, `TMUX` removed from the environment | `crates/comandos-server/src/dash/native/tmux.rs` · `Tmux::private`, `private_socket`; `xtask/src/parity.rs` · `private_tmux` | With `-S`, a deleted folder gives "no server running" and never reaches the person's server. |
| Atomic releases | The folder is named with 12 hex digits of the binary's SHA-256; `bin/comandos` is a symlink swapped with `rename`; `releases/previous` is a text file used for rollback; 5 releases are kept | `crates/comandos-cli/src/install/release.rs` · `hex12`, `swap_link`, `write_previous`, `rollback_release`, `KEEP` | On this machine the folders have 8-hex names and `current` and `previous` are symlinks; `release.rs` creates none of that (see Known gaps). |
| Closing a split | Confirmation dialog | `mobile/lib/features/desktop/desktop_shell.dart` · `_confirmAndCloseSplit` | |
| Ending a session from the guard bar | Second click within 8 s | `mobile/lib/features/desktop/context_guard_banner.dart` · `_arm`, `_quickExitArmed` | The popover's "End (/exit)" has no second click (see Known gaps). |
| "End and close terminal" | Two clicks, in the bar and in the popover | `mobile/lib/features/desktop/context_guard_banner.dart` · `_confirmCloseArmed`; `mobile/lib/features/desktop/pane_chip_popover.dart` · `_runExit` | In the bar the first click expires after 8 s. |
| A waiting question is never silent (AskCard) | Four levels, stopping at the first that sees something: the menu on screen; the screen plus tmux's history; Claude Code's own record in the last 256 KiB of the transcript; the raw screen (24 lines, 4,096 bytes) | `crates/comandos-server/src/dash/native/ask/cascade.rs` · `detect`, `PENDING_TAIL`, `RAW_LINES`, `RAW_BYTES` | All the captures of one detection take 2,500 ms at most (`DETECT_DEADLINE`). |
| Failure recorder for missed menus | Each time level 3 or 4 is needed the screen is kept: 40 files at most, 64 KiB each, one per pane per 60 s, never the same screen twice | `crates/comandos-server/src/dash/native/ask/cascade.rs` · `record_miss`, `MISS_FILES`, `MISS_BYTES`, `MISS_EVERY`, `MISS_DIR` | Mode 0600 in a 0700 folder, `~/.local/state/comandos/ask-misses`. The screens are stored as they are, without redaction. |
| No popup while ComandOS has focus | `context_limit`, `info` and `done` (a `done` only when it names its session). `waiting` and `hub_approval` are always shown | `crates/comandos-notifyd/src/actions.rs` · `focus_suppressible`, `focus_suppressible_notice`, `XPROP_TIMEOUT` | Focus is read with `xprop` (350 ms). Without `DISPLAY` the popup is shown. Only the popup is skipped; the notice is still recorded. |
| MCP approval from a popup | 90 s to answer, then the call is refused | `crates/comandos-extensions/src/hub.rs` · `INTERACTIVE_APPROVAL_TTL_SECS` | |
| Popup stack | 8 at most; the oldest that does not wait for an answer leaves first; a "done" closes after 10 s | `crates/comandos-notifyd/src/stack.rs` · `STACK_MAX`, `AUTO_CLOSE_SECS`, `evict_candidate` | |
| Service restart | `Restart=on-failure`, `RestartSec=3` for the dashboard and `cc-notifyd`; `RestartSec=2` for the broker | `systemd/cc-dash.service`, `systemd/cc-notifyd.service`, `systemd/comandos-broker-v2.service` | |

## 5. Known gaps

Each item was checked again at `82d02ec5`.

1. **Two read-only routes answer without a token.** `/fs/find` and `/project-icons` are not in `API_GET`, so a `GET` that arrives through Tailscale only passes the Host check. Probed on 2026-12-24 with a `GET` to `127.0.0.1:4777` and a `*.ts.net` Host header: both answered `200`, while `/fs/dirs` and `/state` answered `401`.
2. **The clients still use the old thresholds.** The server marks `critical` at 420,000, but the clients treat any pane at or above 250,000 as critical and fall back to 200,000 when no threshold arrives: `mobile/lib/core/models/session_feed.dart` · `ContextLimitAlert.isCritical`; `crates/comandos-notifyd/src/model.rs` · `popup_model`; `crates/comandos-web-view/src/session_feed.rs` · `ContextAlert::is_critical`. Several labels and comments still say 120k, 200k or 250k.
3. **Nothing blocks by tokens.** The Context Guard warns and offers the handoff. A session can keep growing past 420,000.
4. **No tab snapshots for recovery after a restart.** Neither the Flutter app nor the dashboard server writes them periodically; the server only reads them (`crates/comandos-server/src/dash/native/workspace.rs` · `read_snapshot`). On this machine the snapshot files were last written on 2026-12-23 at 12:10.
5. **The releases on disk do not follow `release.rs`.** On this machine the folders have 8-hex names and `current` and `previous` are symlinks. `release.rs` names a folder by the hash of its binary and reads `previous` as a text file; it creates neither of those links.
6. **The running tmux server lives in a hand-made scope.** On this machine `tmux.service` is `active (exited)` with no main process, and the sessions live in a transient `comandos-tmux-*.scope` that nothing in the repository creates.
7. **One-click destructive actions.** In the chip popover, "End (/exit)" and switching account act on the first click; the switch interrupts the running turn.
8. **A single permanent token.** No rate limit on attempts, no expiry and no per-device revocation. The pairing QR carries the token in its URL (`?token=`).
9. **`/chat/media` and `/chat/open-file` have no allowed root.** Behind the token, `/chat/media` serves any file on disk with an image or PDF extension up to 25 MiB, and `/chat/open-file` hands any existing path to `xdg-open`.
10. **The `<fuente>` delimiter is not escaped.** A page that contains `</fuente>` leaves the mark; the sentence in the prompt is the only defense.
11. **No browser security headers.** The server code sets no `Content-Security-Policy` or `X-Frame-Options`.
12. **Secret redaction is narrow.** It covers Grok events and process labels only. `state/<project>.json` is written with mode 0644.
13. **No hook blocks a dangerous command.** The four hooks record or warn and always let the tool run. The tmux rule is text in `CLAUDE.md`.
14. **Not versioned here:** `cc-token-doctor` and the systemd drop-in that sets `GLIBC_TUNABLES`.
15. **No watchdog and no single-instance lock.** No unit uses `WatchdogSec` and no code calls `sd_notify`, so `Restart=on-failure` does not cover a hung dashboard. The only health routes are `GET /api/system-health` and `POST /api/system-health/run-doctor`. The desktop app starts with `G_APPLICATION_NON_UNIQUE`, so two can run on the same state.
16. **No memory or CPU limits** on the dashboard, `cc-notifyd`, tmux or `comandos-broker-v2` units.
17. **`proc_tree` is Linux only.** Without `/proc` the photo is empty and nothing is signalled.
18. **`xtask` is outside the `unsafe_code` rule**, because its manifest has no `[lints]` section.
19. **The popup clips long text.** "Full text" in a `cc-notifyd` popup shows at most 16,000 characters (`crates/comandos-notifyd/src/model.rs` · `FULL_CHARS`).
20. **The dashboard's remote toggle does not check for Funnel.** `cc-mobile` refuses to change Serve when Funnel is active on port 443 or on a ComandOS endpoint (`safe_to_change`). `/remote-on` (`crates/comandos-server/src/dash/native/remote.rs`) makes no such check.

## 6. Design sources & how to check a value

The primary sources, papers, and specifications behind each guard (Context Rot, Lost in the Middle, Anthropic Prompt Caching & Context Engineering, Factory anchored compression, MemGPT, MCP Tools Specification, Linux `proc_pid_stat(5)`, RFC 6454, OWASP SSRF & LLM01, Tailscale Serve/Funnel, and `GLIBC_TUNABLES`) are documented in [REFERENCES.md](REFERENCES.md).

Every row names a symbol. To confirm a value, search for the symbol in the file of the *Where* column, for example:

```sh
grep -n 'DEFAULT_WARN_TOKENS' crates/comandos-core/src/harness_contract.rs
grep -n 'STACK_MAX' crates/comandos-notifyd/src/stack.rs
```

If the value in the code differs from this page, the code is right and this page is out of date: it describes commit `82d02ec5`.
