# Security

ComandOS runs a local HTTP server (`cc-dash`, `127.0.0.1:4777`) that controls
tmux sessions, edits `~/.ssh/config`, and can type into your agents. That is
powerful, so the security model matters — especially once you expose the
dashboard to your phone.

## Threat model & defenses

**The server binds to `127.0.0.1` only.** It is never opened to `0.0.0.0`.
Remote access happens exclusively through `tailscale serve` (WireGuard + TLS,
tailnet-only — never Tailscale Funnel / the public internet).

Layered protections, all on by default:

| Threat | Defense |
|---|---|
| A malicious website `fetch()`-ing `http://127.0.0.1:4777` (drive-by CSRF → RCE) | **Origin allowlist**: any gated request (every non-GET, and every GET under `API_GET`) with a cross-site `Origin` is rejected (`403`). |
| DNS-rebinding a domain to `127.0.0.1` | **Host header allowlist** (loopback + `*.ts.net` only). |
| Clickjacking, MIME sniffing, token leakage via `Referer`, or external script injection | **Default security headers** on every HTTP response (`X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy: no-referrer`, and `Content-Security-Policy`; SVG media uses a stricter `sandbox` CSP). |
| A tailnet peer operating the dashboard without auth or brute-forcing tokens | **Constant-time access tokens** (`~/.claude/hooks/dash-token`, `0600`) plus **revocable per-device tokens with optional TTL** (`~/.claude/hooks/dash-tokens.json`, `0600`, managed via `GET/POST/DELETE /auth/tokens`). Repeated remote `401` failures trigger sliding-window **`429 Too Many Requests`** rate limiting (30 failures / 60 s per peer IP). All sensitive GET endpoints — including `/fs/find`, `/project-icons`, and `/auth/` — are gated in `API_GET`. |
| Local file disclosure via `/chat/media` or `/chat/open-file` | **Canonicalized path containment**: both routes only allow files inside `$HOME` or the system temp directory and explicitly block sensitive credential locations (`.ssh`, `.gnupg`, `.aws`, `.kube`, `.netrc`, `.config/gh`, `.config/gcloud`, `dash-token`, `dash-tokens.json`, `cc-notify.conf`, `.credentials.json`). SVG previews carry a sandbox CSP. |
| Exposing ComandOS to the public internet via Tailscale Funnel | Both `cc-mobile` and `POST /remote-on` / `POST /remote-webterm-on` inspect `tailscale serve status --json` and **refuse** to modify Serve when `AllowFunnel` is active on port 443 or any ComandOS handler. |
| `~/.ssh/config` injection (`ProxyCommand` → RCE on connect) | `hostname`/`user`/`port`/`identity` are validated; newlines and control chars are rejected. |
| Popup spoofing / approval social-engineering (`cc-notifyd`) | Loopback-only + Origin-gated; concurrent popups capped. |
| Web terminal (embedded) | The terminal listeners bind to loopback and are exposed tailnet-only as `/term`, with `:8443` as a fallback. The browser/app passes the access token as a launch capability validated on every connection. |
| Prompt boundary breakout in news reader | Untrusted fetched text in `summary_prompt` and `sources_payload` escapes `<fuente` and `</fuente` markers before LLM prompt assembly. |
| Secrets and session state on disk | `cc-notify.conf`, `dash-token`, `dash-tokens.json`, and `state/<project>.json` are written with mode `0600`. |

The Markdown renderers escape agent/hook text before building HTML. The only
attributes filled from that text belong to links and are escaped too: the
target, limited to `http(s)` and `mailto:` URLs (`rel="noopener noreferrer"`)
and local file paths, and the link title. Other schemes stay plain text, so AI
output cannot inject script.

## Component security posture

- **Mobile apps (Android & iOS):** Tokens are stored in Android Keystore / iOS Keychain (`flutter_secure_storage`) and transmitted exclusively over Tailscale TLS (`*.ts.net`). Android release builds support dedicated upload keystores (`android/key.properties` or `COMANDOS_KEYSTORE_*`). iOS strips `flutter_pty` at build time (no `fork()`/`execvp()`) and ships a `PrivacyInfo.xcprivacy` manifest declaring zero tracking.
- **Voice (`comandos-voice-gpu`):** Listens on `127.0.0.1:4782` only; Whisper transcription runs locally on-device. Online Edge TTS (`edge-tts`) is optional and only invoked when explicitly triggered by "Leer".
- **MCP Broker (`comandos-extensions`):** Listens on a user-private Unix domain socket (`broker-v2.sock`), never TCP; enforces per-session extension allowlists.
- **Model Gateway:** Loopback-only; routes agent CLI traffic without storing third-party API keys in telemetry or remote servers.
- **`comandos-notifyd` (`gtk3-rs 0.18`):** Documented exception in `crates/comandos-notifyd/Cargo.toml` — `RUSTSEC-2024-0411..0420` are unmaintained archival notices (not exploitable vulnerabilities), `RUSTSEC-2024-0429` (`glib::Variant`) is unreachable, and workspace-wide `unsafe_code = "forbid"` remains enforced.

## What is intentionally powerful

`/send` and `/key` are **designed** to type into your agents
and run commands — that is the product. They are all behind the auth gate.
Anyone with an active access token can drive agents through the dashboard/API
and open an interactive terminal when the optional web terminal is enabled.
Use per-device tokens (`POST /auth/tokens`) so any lost phone can be revoked
individually (`DELETE /auth/tokens`) without unpairing other devices.

## Remaining known limitations

Open in the current tree. The enforced rules and thresholds are listed in
[docs/GUARDS.md](docs/GUARDS.md).

- GET routes are gated by a prefix list (`API_GET` in
  `crates/comandos-core/src/dashboard_access.rs`); any newly added GET API
  route must be added to `API_GET` (verified in PR checklist and unit tests).
- Legacy pairing QR still carries a token in the URL query (`/?token=…`) for
  zero-friction compatibility with existing clients; migrating to a single-use
  short-lived pairing code exchange is planned next.
- Secret redaction covers the Grok adapter's events and handoff survivor
  process labels; full redaction across raw transcripts, pane captures, and
  notifications is not yet universal.

## Reporting

Found something? Open a private security advisory on GitHub, or email the
maintainer. Please don't file public issues for exploitable bugs.
