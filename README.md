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

- Every session can be read as a chat instead of a terminal: rendered Markdown, the full history loaded in pages, clickable paths and links inside backticks, and "Leer" to have an answer read aloud.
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

The interface is in Spanish only today.

## How it is built

ComandOS is a set of local processes. The earlier Python + GTK/WebKit implementation no longer runs; parts of it remain in the repository only as the reference for parity tests.

| Process | Role | Code | Listens on |
|---|---|---|---|
| `comandos dash` (unit `cc-dash.service`) | Rust server: reads your agents' sessions from tmux and their transcripts, serves the API, the web dashboard and the terminal under `/term/` | `crates/comandos-server`, entered through `crates/comandos-cli` | `127.0.0.1:4777` |
| `comandos_desktop` (link `cc-app`) | Flutter desktop app for Linux; the only live desktop interface | `mobile/` | nothing; it is a client |
| Android APK | The same Flutter code, built for Android | `mobile/` | nothing; it reaches the server through Tailscale Serve |
| `comandos-notifyd` | Rust daemon that draws the popups. Its windows are still GTK 3 widgets: it is the only interface still written against GTK (the Flutter runner for Linux also links GTK 3) | `crates/comandos-notifyd` | `127.0.0.1:4778` |
| `comandos ext broker` | MCP broker shared by every session | `crates/comandos-extensions` | Unix socket `broker-v2.sock` |
| Web dashboard and WASM terminal | Kept and served by the server; the APK opens its terminal at `/term/` | `crates/comandos-web*`, `crates/comandos-term-web` | through port 4777 |
| tmux server | Holds every session and outlives all of the above | `systemd/tmux.service`, `config/tmux.conf` | Unix socket |

The `cc-*` command names are aliases of the single `comandos` binary, resolved by `argv[0]`.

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

Measured on 2026-12-24 on the live release `229ca0da` (28 logical CPUs, load average between 2.6 and 5.0, 42 tmux panes, 11 agent CLIs). Full tables, method and caveats: [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

| Metric | Today (Rust + Flutter) | Earlier figure (Python + WebKit2/GTK3) | Comparable? |
|---|---|---|---|
| Desktop app memory (RSS) | 271,064 kB (265 MiB), one process, 9.7 h uptime | 1,161 MB in three processes, 22.5 h (2026-10-04) | Partly: uptimes differ |
| Server memory (PSS) | 679,422 kB (663 MiB) at 9.6 h | 688 MiB at 4 h (2026-10-04) | Yes: not lighter. One 561,064 kB block matches the size of the speech model (likely, not proven) |
| Notification daemon (RSS) | 43,096 kB (42 MiB) | "around 41 MB" | Yes: no gain |
| `GET /state` | p50 1.3 ms, p95 42.9 ms (live, cached) | p50 171 ms, p95 276 ms (isolated stack) | No: different method |
| `GET /notifs/count` | p50 349.6 ms for 16 bytes | 30 ms (2026-10-04) | Yes: open regression |
| Desktop app CPU | 0.9–1.3 % of one core (windows of 6 to 265 s) | 5.2–5.7 % (2026-09-14) | Partly: different load and pane count |
| `comandos` binary | 50,475,704 bytes | 44,315,576 bytes (2026-10-07) | Yes |
| Flutter Linux bundle / arm64 APK | 53,171,894 / 75,685,277 bytes | none | First measurement |
| Time to first window, key-to-screen latency, FPS, Android battery | never measured | never measured | No figure exists |

Two results that do not flatter the rewrite:

- **The Rust server is not lighter than the Python one.** Most of its memory is one block the size of the Whisper speech model it keeps loaded for dictation. That explanation is likely but not proven.
- **`GET /notifs/count` got slower**, from 30 ms to a p50 of 349.6 ms for a 16-byte answer. The cause has not been investigated.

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

The threat model, the defenses and the **known gaps** are in [SECURITY.md](SECURITY.md). Among the gaps listed there: two read-only routes answer a tailnet peer without a token, there is one permanent token with no per-device revocation, and the pairing QR carries it in its URL.

## Platforms

| Platform | Status |
|---|---|
| **Linux** (Flutter desktop + native Rust) | Active and tested. Daily use on x86_64 Ubuntu 22.04 with X11. The installer accepts aarch64, which has not been tried |
| **Android** (Flutter APK) | Active and tested. Built locally, not published in a store |
| **macOS** | Not supported. There is code (`crates/comandos-app-mac`) with no current maintenance or testing, and its installer test still targets the previous `install.sh`. `install.sh` refuses to run |
| **Windows** | Not supported. `install.sh` refuses to run. The earlier WSL2 instructions applied to the Python version and were removed |
| **iOS** | None. `mobile/` has no iOS target |

## Project status and known limitations

ComandOS is one person's daily tool, published as it is.

- The installer has only been tested in a sandbox (see Install). Until it existed, releases were deployed by hand, and it has no rollback command: it keeps the `previous` link.
- There is no CI and no automated release.
- Tab snapshots for recovery after a restart are not written by the current app or server; the server only reads old ones.
- The server marks the critical level at 420,000 tokens, but the clients still label a pane critical from 250,000 and some texts still show older thresholds.
- The interface is in Spanish only, and there are no screenshots of the current app.
- The server is not lighter than the Python one and `GET /notifs/count` is slower (see Benchmarks). Time to first window, key-to-screen latency, FPS and Android battery use have never been measured.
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
