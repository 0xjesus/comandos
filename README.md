# ComandOS — Local-First Mission Control for AI Coding Agents

Run Claude Code, OpenAI Codex CLI, Gemini CLI, OpenCode, Grok Build and other coding agents side by side in persistent tmux terminals. ComandOS tells you which one needs you, lets you answer from a Linux desktop app or an Android phone, manages direct SSH sessions and watches your plan usage. It is local-first: a Rust server on `127.0.0.1`, a Flutter app and a tmux server on your own computer, with no hosted ComandOS backend, no telemetry and no SSH proxy.

[![license](https://img.shields.io/badge/license-MIT-2EE59D?style=flat-square)](./LICENSE)
[![GitHub Sponsors](https://img.shields.io/badge/sponsor-0xAI--Builders-f38ba8.svg?style=flat-square&logo=github-sponsors)](https://github.com/sponsors/0xAI-Builders)
[![Buy Me a Coffee](https://img.shields.io/badge/buy%20me%20a%20coffee-0xjesus-yellow.svg?style=flat-square&logo=buymeacoffee)](https://buymeacoffee.com/0xjesus)

**[Léeme en español →](./README.es.md)**

## Screenshots

There is no screenshot of the current interface yet. The image that used to open this README showed the earlier GTK app, which no longer runs, so it was removed from this page instead of being presented as today's app.

## Why

When you run many coding agents at once, the problem is not terminals. It is **knowing which one needs you and getting back to it without friction**. ComandOS turns Claude Code, Codex CLI, Gemini CLI, OpenCode and plain shell sessions into an event-driven flow: the system tells you who is waiting, shows the question with its real options, you answer with a key or a line, and you keep going.

## What you get

**Sessions and terminals**

- One tmux session per project, shown as tabs in a single row, with splits to the right or down from one segmented button.
- A native terminal in the desktop app (Dart `xterm` over a PTY, 8,000 lines of scrollback) with clickable links.
- Quick switcher with **Ctrl+K**, a new-session wizard with **Ctrl+T** (agent, account, model, folder) and reusable snippets with **Ctrl+Shift+K**.
- A sidebar with a preview and badges per session, and nine themes.
- At most 4 live surfaces are kept in memory; the least recently used one is disposed.

**Chat view**

- Every session can be read as a chat instead of a terminal: rendered Markdown, smooth scroll-back pagination, inline image/audio/video playback right inside the chat, clickable paths and links inside backticks, and "Leer" to have an answer read aloud.
- The composer autocompletes `/` from a real catalog (`GET /commands/slash`): the agent's commands plus your own skills and commands. A slash command you sent shows as a pill in the history.

**Knowing who needs you**

- AskCard: a waiting question appears with its real options as buttons. Detection goes through four levels and stops at the first that sees something; every miss of the first two levels is recorded to disk so it can be fixed.
- Actionable popups (`comandos-notifyd`): the text with rendered Markdown, option buttons, an inline reply and Copy. At most 8 are stacked.
- In-app notices on the desktop, a chime, and a spoken notice with a local Piper voice if `piper` is installed.
- On Android: opt-in background notices, and conversation notifications for Android Auto.

**Context Guard and clean handoff**

- A foldable guard in each pane warns at 220,000, 350,000 and 420,000 tokens. It never blocks a prompt.
- "Clean handoff" writes a short handoff document, closes the agent, cleans its process tree (`proc_tree`) and relaunches a fresh agent in the same pane with that document. The job has 7 phases and survives the client closing.
- A progress strip shows the phase in the desktop app, on the phone and in the web dashboard, with retry and force actions when a phase fails.

**Accounts, usage and tools**

- Plan usage per account, and Reparto, a view of how quota is shared across accounts ([docs/reparto.md](docs/reparto.md), in Spanish).
- Account, model and effort switching per pane. Only Claude Code supports switching the account of a live session.
- An MCPs · Skills shelf per pane ([docs/pane-extensions.md](docs/pane-extensions.md), in Spanish) and one MCP broker shared by all sessions, so tools are looked up on demand instead of loading every catalog into each agent's context.
- An SSH manager over `~/.ssh/config`, and a reader for news about skills and MCP servers, deduplicated by URL.

**Voice**

- Dictation transcribed on your own computer with Whisper. On the phone, "Enviar" keeps transcribing and sends in the background when you switch tab or pane.
- "Leer" reads an answer aloud on desktop, web and phone.
- "Modo auto" on Android: a hands-free call with an orchestrator session that asks for a "sí" before it sends anything.

Bilingual **English / Spanish** UI support (`EN`/`ES`, automatic OS locale detection with a Settings toggle) is wired into the Flutter app; full translation of legacy secondary dialogs is ongoing.

## How it is built

ComandOS is a set of local processes. The earlier Python + GTK/WebKit implementation no longer runs; parts of it remain in the repository only as the reference for parity tests.

| Process | Role | Code | Listens on |
|---|---|---|---|
| `comandos dash` (unit `cc-dash.service`) | Rust server: reads your agents' sessions from tmux and their transcripts, serves the API, the web dashboard and the terminal under `/term/` | `crates/comandos-server`, entered through `crates/comandos-cli` | `127.0.0.1:4777` |
| `comandos_desktop` (link `cc-app`) | 100% pure Flutter/GPU desktop app for Linux (zero WebView/Electron); native Dart `xterm` terminal and live build status (`GET /app/version`) | `mobile/` | nothing; it is a client |
| Android APK | The same Flutter codebase built for Android (`--split-per-abi`, `24.9 MiB` arm64); all settings, Remote QR, Servers and News views are native Flutter | `mobile/` | nothing; it reaches the server through Tailscale Serve |
| `comandos-notifyd` | Rust daemon that draws the popups. Its windows are still GTK 3 widgets: it is the only interface still written against GTK (the Flutter runner for Linux also links GTK 3) | `crates/comandos-notifyd` | `127.0.0.1:4778` |
| `comandos ext broker` | MCP broker shared by every session | `crates/comandos-extensions` | Unix socket `broker-v2.sock` |
| `comandos-voice-gpu` | On-demand local voice gateway (`50 MiB` PSS, `0 MiB` idle VRAM): spawns a CUDA Whisper/Kokoro worker on request and terminates it after 15 min idle | `scripts/comandos-voice-gpu.py` | `127.0.0.1:4782` |
| Web dashboard and WASM terminal | Kept and served by the server; the APK opens its terminal at `/term/` | `crates/comandos-web*`, `crates/comandos-term-web` | through port 4777 |
| tmux server | Holds every session and outlives all of the above (`GLIBC_TUNABLES` + `history-limit 15000` prevent multi-GB malloc arena bloat) | `systemd/tmux.service`, `config/tmux.conf` | Unix socket |

The `cc-*` command names are aliases of the single `comandos` binary, resolved by `argv[0]`.

## Why this technology stack

Every component was chosen to keep dozens of live AI agents responsive while consuming a fraction of the RAM of a single browser window:

| Layer | Technology | Why it was chosen |
|---|---|---|
| **Control plane & API** | Rust (`tokio`, SQLite, single binary) | Low, predictable memory (`89 MiB` PSS) with no GC pauses and no Python/Node runtime per daemon. Indexed SQLite queries, incremental unread caches and byte-offset JSONL cursors keep hot endpoints at `0.7–12.6 ms` p50 across 60+ sessions. `unsafe` Rust is forbidden in the main workspace. |
| **Desktop & Android UI** | Pure Flutter / GPU (Dart, zero Electron, zero WebView) | One codebase renders both Linux desktop (`200 MiB` PSS) and Android (`24.9 MiB` split arm64 APK) directly on GPU with a native Dart `xterm` PTY, a 4-surface LRU cap and `3×` unfocused poll backoff — avoiding Chromium/WebKit process bloat (`6–7×` lighter than Chrome or Brave). |
| **Session persistence** | `tmux` + `GLIBC_TUNABLES` | Agent CLIs live inside `tmux`, so they outlive UI crashes, upgrades and disconnects. Capping `glibc` malloc arenas (without exporting to child shells) plus `scripts/comandos-clean-restart` keeps 61 sessions at `18 MiB` PSS instead of multi-GB fragmentation. |
| **Local state & history** | Local SQLite + append-only transcripts | Zero hosted database and zero cloud latency. Additive read indexes and incremental cursors avoid re-reading hundreds of megabytes of transcript history on every poll. |
| **Local voice (STT / TTS)** | On-demand CUDA gateway (`comandos-voice-gpu`) | Keeps Whisper transcription and Kokoro/Edge speech local without permanently locking ~3 GiB of GPU VRAM: the worker spawns on demand and unloads after 15 minutes of inactivity (`0 MiB` idle VRAM). |
| **Remote access** | Tailscale Serve (never Funnel) | Encrypted peer-to-peer access from Android inside your own tailnet, with zero open public ports and zero third-party SSH or API proxy. |

## Requirements

- Linux, x86_64 or aarch64, with systemd user services. The daily machine is an x86_64 Ubuntu 22.04 laptop on X11 with tmux 3.2a; nothing else is tested.
- System packages (Debian/Ubuntu): `sudo apt install tmux git build-essential pkg-config libgtk-3-dev clang cmake ninja-build python3`. The Flutter guide for Linux also asks for `liblzma-dev` and `libstdc++-12-dev`.
- Rust 1.96 or newer (install with rustup), plus `rustup target add wasm32-unknown-unknown`, `cargo install --locked wasm-bindgen-cli --version =0.2.129` and `cargo install --locked wasm-opt --version =0.116.1`.
- The Flutter SDK with Dart 3.10.3 or newer.
- For the phone: Tailscale on the computer and on the phone, and optionally `qrencode` to print the pairing QR in the terminal.
- At least one agent CLI installed and signed in (see Supported agents).

`cmake`, a C++ compiler and libclang are needed because the server compiles whisper.cpp for dictation. GTK 3 headers are needed by `comandos-notifyd` and by the Flutter Linux build.

## Install

```bash
git clone https://github.com/0xjesus/comandos.git
cd comandos
./install.sh --dry-run   # checks prerequisites and prints the plan; writes nothing
./install.sh
```

`install.sh` is the installer of the Rust + Flutter system for Linux.

- **What it does.** It checks the prerequisites and lists exactly what is missing. It builds the Rust binaries and the web bundle in one turn of the shared build cache, then the Flutter Linux bundle. It copies them to a new release under `~/.local/share/comandos/releases/<commit>/` and `<commit>-flutter/`, copies the user units `tmux`, `cc-dash`, `cc-notifyd` and `comandos-broker-v2` if they are missing, and atomically switches `current`, `previous` and the links `comandos`, `cc-dash`, `comandos-notifyd`, `cc-notifyd` and `cc-app` in `~/.local/bin`. If the switch fails halfway it restores the previous links.
- **What it does not do.** It does not use sudo or install system packages. It does not restart services or touch tmux: it prints the `systemctl --user` commands for you to run. It does not install the APK. It does not register agent hooks, touch `~/.claude`, create the `.desktop` launcher or create the other `cc-*` aliases (`comandos install --link NAME` creates one). It refuses to run on macOS, on Windows and as root.
- **Useful flags.** `--dry-run` writes nothing. `--prefix DIR` installs under `DIR` as if it were `$HOME`, to try it out. `--skip-build` installs artifacts that already exist. `--units` replaces existing units with the ones in the repository and keeps a `.bak-<date>` copy. `./install.sh --help` lists the rest.
- **How far it has been tested.** Only in a sandbox: with `--dry-run`, and with `--skip-build --artifacts … --prefix …` into a temporary directory, plus its own test script with fake build tools. A real build through the script, an install into a real `$HOME`, starting the services and an install on a clean machine have **not** been tested.

Two things a new machine needs that the script does not set up:

- `comandos dash` serves the dashboard files from `~/.claude/hooks/dash` or from `COMANDOS_DASH_DIR` (for example the `dash/` folder of this repository). The script does not create that directory.
- The unit in `systemd/cc-dash.service` starts `cc-dash 4777 --no-open`. The maintainer's machine adds `--background front --web-native --term native --webterm-compat 4779,4780` in a systemd drop-in that is not in this repository. Without `--term native` the server does not serve the terminal under `/term/`.

## First steps

```bash
systemctl --user daemon-reload
systemctl --user enable --now tmux.service cc-dash.service cc-notifyd.service comandos-broker-v2.service
cc-app                           # the desktop app
comandos x my-project            # tmux session for ~/codebase/my-project
comandos x -a codex my-project   # the same, with another agent
comandos agents setup            # connect the agent CLIs you have installed
comandos doctor                  # diagnostics
```

Use the exact `systemctl` lines that `install.sh` prints at the end. Never restart `tmux.service` or the tmux server: your sessions live there.

In the app, **Ctrl+T** opens a new session and **Ctrl+K** jumps to any session. When an agent asks something, the question appears as an AskCard with its options.

## Supported agents

Capabilities as declared in `config/providers.json`.

| Agent | How it connects | Models | Effort | Accounts | Resume |
|---|---|---|---|---|---|
| **Claude Code** | hook `comandos hook claude` | yes | yes | yes, also on a live session | yes |
| **Codex CLI** | lifecycle hooks plus `notify` fallback (`comandos agents setup`) | yes | yes | yes | yes |
| **Grok Build** | hooks (`comandos agents setup`) | yes | yes | yes | yes |
| **OpenCode** | plugin (`comandos agents setup`) | yes | no | no | no |
| **Gemini CLI** | hooks (`comandos agents setup`) | no | no | no | no |
| **Antigravity** (`agy`) | hooks (`comandos agents setup`) | yes | yes | no | yes |
| **Oh My Pi** (`omp`), **Muse Code** (`muse`) | launched and watched from tmux; no hook adapter | yes | yes | no | yes |
| **ComandOS ACP** (`comandos acp`) | ComandOS as an ACP client ([docs/acp.md](docs/acp.md), partly out of date) | yes | yes | no | yes |
| **Shell** | plain terminal | no | no | no | no |

`comandos agents` shows what is connected and `comandos agents setup` connects what is installed. The Claude Code hook is the alias `cc-notify.sh` of the `comandos` binary; `install.sh` neither creates it nor registers it in `~/.claude/settings.json`. The old `POST /event` endpoint and the operator chat (`/operator`) are retired and answer 410.

## Phone and tablet

Android only. There is no iOS app.

1. **Build the APK.** `cd mobile && flutter build apk --release`. The exact release command, with one APK per ABI, is in [mobile/README.md](mobile/README.md) (in Spanish). The APK is signed with the local debug key and is not in any store: copy it to the device or use `adb install -r`.
2. **Turn remote access on.** Run `comandos mobile on`, or open "Remoto" in the desktop app. This publishes the server to your tailnet with Tailscale Serve and shows a QR with a link like `https://<machine>.<tailnet>.ts.net/?token=<TOKEN>`.
3. **Pair.** In the app, scan the QR or paste the link. Always use the `…ts.net` name, never the Tailscale IP: the server rejects it.
4. `comandos mobile status` shows the state and `comandos mobile off` stops publishing it.

The phone gets the session list, the chat with AskCards, voice, the handoff strip and the real terminal, which is the WASM terminal served by your computer at `/term/`. The terminal receives the existing access token as a per-connection launch capability, and the server validates it before opening tmux. The web dashboard is also reachable from a browser at the same `…ts.net` address.

## Benchmarks

Measured on **2026-12-28** on the live system (server/cli/broker `98d5815c613b`, desktop app `95566d02` · `v2.4.63 · b2113`; 28 logical CPUs, load average `4.59`, **61 tmux sessions / 62 panes / 55 active agent CLIs**). Full tables, raw capture, plain-language glossary and caveats: [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

**1. Live footprint per process (2026-12-28, 61 sessions / 55 active CLIs)**

| Process | RSS | PSS (real proportional RAM) | Swap | Idle VRAM | CPU (1 core) | % of 28-core host |
|---|---|---|---|---|---|---|
| `comandos dash` (`cc-dash.service`, Rust) | 98 MiB | **89 MiB** | 0 kB | 0 MiB | 6.19% | 0.22% |
| `comandos_desktop` (`cc-app`, Flutter/GPU) | 277 MiB | **200 MiB** | 0 kB | 0 MiB | 4.40% | 0.16% |
| `comandos-notifyd` (Rust + GTK 3) | 39 MiB | **12 MiB** | 556 kB | 0 MiB | 0.00% | 0.00% |
| `comandos-broker-v2` (Rust MCP hub) | 16 MiB | **8 MiB** | 0 kB | 0 MiB | 0.00% | 0.00% |
| `comandos-voice-gpu` (on-demand gateway) | 54 MiB | **50 MiB** | 0 kB | **0 MiB** | 0.20% | 0.01% |
| `tmux: server` (61 sessions / 62 panes) | 21 MiB | **18 MiB** | 0 kB | 0 MiB | 3.66% | 0.13% |
| **Entire ComandOS + tmux stack** | **505 MiB** | **376 MiB** | **556 kB** | **0 MiB** | **14.45%** | **0.52%** |

**2. Before → After optimization (2026-12-24 → 2026-12-28) & legacy Python/WebKit2 baseline**

| Metric | Today (2026-12-28) | Before pass (2026-12-24) | Legacy Python + WebKit2 | Gain |
|---|---|---|---|---|
| Server memory (PSS) | **89 MiB** | 663 MiB | 688 MiB (4 h) | **7.5× lighter** vs 12-24 (~7.7× vs Python) |
| Desktop app memory (RSS / PSS) | **277 MiB / 200 MiB** (1 proc) | 265 MiB / 176 MiB | 1,161 MB (3 procs) | **~4.2× less RSS** vs Python/WebKit2 |
| `tmux` server (PSS + swap) | **18 MiB, 0 swap** (61 sessions) | 4,949 MiB + 1,914 MiB swap | — | **~269× less RSS/PSS** (malloc arena fix) |
| Voice GPU VRAM (idle) | **0 MiB** (unloads after 15 min) | ~3,050 MiB resident | — | **100% idle VRAM freed** |
| `GET /notifs/count` (p50) | **10.2 ms** (p95 14.7 ms) | 349.6 ms (open regression) | 30 ms | **34× faster** vs 12-24 (~3× vs Python) |
| `GET /notices?limit=20` (p50) | **12.6 ms** (p95 15.4 ms) | 334.5 ms | 33 ms | **26× faster** vs 12-24 |
| `GET /usage/state` (p50) | **30.9 ms** (p95 767.0 ms) | 157.5 ms (max 2,420.5 ms) | 144 ms (isolated) | **5.1× faster p50** |
| `GET /state` (p50 / p95, 1.24 MB) | **0.7 ms / 2.0 ms** (cached) | 1.3 ms / 42.9 ms | 171 / 276 ms (isolated) | Sub-millisecond cached response |
| Android arm64 APK (`--split-per-abi`) | **24.9 MiB** (0% WebView) | 75.7 MB | none | **3× smaller** |

**3. Same-machine comparison against everyday apps (live 2026-12-28)**

| Application (measured live on same host) | Processes | RSS | PSS (real proportional RAM) | Relative to ComandOS + tmux |
|---|---|---|---|---|
| **ComandOS full stack + `tmux` (61 sessions, 55 CLIs)** | **6** | **505 MiB** | **376 MiB** | **1.0×** |
| Google Chrome (open user session) | 32 | 5,331 MiB | 2,303 MiB | **6.1× heavier** |
| Brave Browser (open user session) | 25 | 5,007 MiB | 2,773 MiB | **7.4× heavier** |

Quick glossary: **PSS** is the honest, addable RAM figure (private memory + fair share of shared OS libraries); **RSS** counts shared libraries in full per process; **p50/p95** are median and 95th-percentile response times.

Honest caveats:

- **`/usage/state` still has a `767 ms` cold-cache tail** (`p95`) when the cache expires and queries the live usage SQLite database (down from `2,420.5 ms` max on 12-24).
- **Short post-deploy uptimes on 12-28:** `cc-app` had 7 min uptime and `tmux` had 72 min after the clean restart; a 24-hour app soak and 7-day `tmux` soak are still needed to confirm long-horizon flatness. Startup time, key-to-screen latency, FPS and Android battery have never been measured.

## Safety rails

The Context Guard warns at 220,000, 350,000 and 420,000 tokens with a folded, non-blocking guard in the pane, and offers a clean handoff in 7 phases. It never blocks: a session can keep growing past the last level.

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

Full list, with the place of each value in the code and the known gaps: [docs/GUARDS.md](docs/GUARDS.md).

## Privacy and network

ComandOS runs on your computer. Its state lives in local tmux sessions, in JSON and configuration files under `~/.claude/hooks/`, and in local SQLite databases (`~/.claude/hooks/comandos-usage.sqlite`, `~/.local/share/comandos/comandos.sqlite3` and `~/.local/state/comandos/app-state.sqlite3`). Releases and the speech model are under `~/.local/share/comandos/`. There is no hosted ComandOS backend, external ComandOS database, telemetry service or ComandOS SSH proxy.

SSH hosts are read from `~/.ssh/config`, and the installed OpenSSH client connects directly from your computer to the server you pick. ComandOS does not upload your SSH configuration or private keys anywhere. If you ask for passwordless setup, `ssh-copy-id` copies only the public key you chose to that server.

What crosses the network, and when:

- Agent CLIs talk to their own AI providers under those providers' terms.
- Plan-usage monitoring queries the provider's usage endpoint directly when matching credentials exist.
- Remote access through Tailscale Serve is optional and stays inside your tailnet.
- "Leer" uses Microsoft Edge's online voice through the `edge-tts` command: the text being read goes to Microsoft. Without that command the phone and the browser fall back to their own voice.
- Dictation runs locally with Whisper, but its model (574,041,195 bytes) is downloaded once from Hugging Face. The phone can use OpenAI for transcription or voice only if you turn that on and enter your own key.
- The news reader fetches public feeds.
- `comandos doctor --fix` may download an optional Piper voice when you ask it to repair voice support.
- ComandOS no longer includes a Telegram bot: notifications do not pass through the Telegram Bot API. An old `telegram.env` is left untouched on disk.

## Security

The server controls tmux, edits `~/.ssh/config` and can type into your agents, so treat its access token like a password. It binds to `127.0.0.1` only, checks the Host and Origin headers, and asks remote requests for a 32-byte token kept in `~/.claude/hooks/dash-token`. Remote access is Tailscale Serve inside your tailnet, never Funnel.

The threat model, defenses, and remaining limitations are in [SECURITY.md](SECURITY.md). All API GET routes (including `/fs/find`, `/project-icons`, and `/auth/`) are token-gated, responses include CSP/frame/referrer security headers, remote auth failures are rate-limited (`429`), `/remote-on` refuses active Tailscale Funnel, and revocable per-device tokens (`POST`/`DELETE /auth/tokens`) are supported alongside `dash-token`.

## Platforms

| Platform | Status |
|---|---|
| **Linux** (Flutter desktop + native Rust) | Active and tested. Daily use on x86_64 Ubuntu 22.04 with X11. The installer accepts aarch64, which has not been tried |
| **Android** (Flutter APK) | Active and tested. Supports release upload keystores (`android/key.properties` or `COMANDOS_KEYSTORE_*`), with local debug fallback for personal sideloads |
| **iOS** (Flutter IPA) | Native Swift bridge (`AppDelegate.swift` with QR scanner, local notifications, `pickFile`, audio playback), `PrivacyInfo.xcprivacy`, `Runner.entitlements`, and desktop-only `flutter_pty` stripping are in place; physical-device TestFlight / App Store verification pending |
| **macOS** | Not officially supported yet (`crates/comandos-app-mac` and `mobile/macos` exist; unnotarized) |
| **Windows** | Not supported yet (`mobile/windows` not scaffolded; Rust daemon currently depends on `tmux`/Unix APIs — see [docs/research/2026-12-31-comandos-grants-launch-budget.md](docs/research/2026-12-31-comandos-grants-launch-budget.md)) |

## Project status and known limitations

ComandOS is one person's daily tool, published as it is.

- The installer has only been tested in a sandbox (see Install). Until it existed, releases were deployed by hand, and it has no rollback command: it keeps the `previous` link.
- CI runs in GitHub Actions (`.github/workflows/ci.yml`); automated signed binary release pipelines are next.
- Tab snapshots for recovery after a restart are not written by the current app or server; the server only reads old ones.
- The server marks the critical level at 420,000 tokens, but the clients still label a pane critical from 250,000 and some texts still show older thresholds.
- Core app chrome supports English and Spanish (`mobile/lib/core/l10n.dart`); some legacy desktop modals are still being translated, and updated screenshots are pending.
- `/usage/state` still has a `767 ms` cold-cache tail, and multi-day soak re-checks for `tmux` under `GLIBC_TUNABLES` and `cc-app` are still pending (see Benchmarks). Time to first window, key-to-screen latency, FPS and Android battery use have never been measured.
- Legacy Python remains in the repository as the oracle for parity tests, and several legacy tests still describe the previous installer.
- [docs/GUARDS.md](docs/GUARDS.md) lists 20 known gaps and [SECURITY.md](SECURITY.md) lists the security ones.

## Documentation

[docs/README.md](docs/README.md) is the index of `docs/`. Most files there were written for the Python version or during the migration and are kept as a record; the index says which ones describe the current system. Start with [docs/GUARDS.md](docs/GUARDS.md), [docs/REFERENCES.md](docs/REFERENCES.md), [docs/BENCHMARKS.md](docs/BENCHMARKS.md), [SECURITY.md](SECURITY.md) and, for the Flutter app, [mobile/ARCHITECTURE.md](mobile/ARCHITECTURE.md).

## Support

If it saves you time, buy me a coffee: [Buy Me a Coffee](https://buymeacoffee.com/0xjesus) · [GitHub Sponsors](https://github.com/sponsors/0xAI-Builders)

## Art credits

Third-party pixel art and its licenses are listed in [assets/pomodoro/CREDITS.md](assets/pomodoro/CREDITS.md) and [assets/pixel-packs/CREDITS.md](assets/pixel-packs/CREDITS.md). The logos of the agent CLIs are credited in [assets/brand-logos/CREDITS.md](assets/brand-logos/CREDITS.md); those trademarks belong to their owners.

## License

[MIT](./LICENSE)
