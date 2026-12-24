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
| A malicious website `fetch()`-ing `http://127.0.0.1:4777` (drive-by CSRF → RCE) | **Origin allowlist**: any gated request (every non-GET, and every GET under a protected prefix) with a cross-site `Origin` is rejected (403). Browsers always send `Origin` on cross-origin requests. |
| DNS-rebinding a domain to `127.0.0.1` | **Host header allowlist** (loopback + `*.ts.net` only). |
| A tailnet peer (or anyone reaching the port) operating the dashboard | **Access token** (`~/.claude/hooks/dash-token`, `0600`, compared in constant time). Local *direct* clients don't need it; remote/proxied requests do. Delivered via `X-Comandos-Token` header (from localStorage), `Authorization: Bearer`, a `cc_token` cookie, or `?token=` query. The static shell (HTML/JS/icons/manifest) is served without a token — it holds no secrets; every non-GET action and every GET under a protected prefix (`/state` and the rest of `API_GET`) are gated. Two GET routes are still outside that list: see Known gaps. The cookie is optional, so it also works in the Android app's WebView. |
| `~/.ssh/config` injection (`ProxyCommand` → RCE on connect) | `hostname`/`user`/`port`/`identity` are validated; newlines and control chars are rejected. |
| Popup spoofing / approval social-engineering (`cc-notifyd`) | Loopback-only + Origin-gated; concurrent popups capped. |
| Web terminal (embedded) | The terminal listeners bind to loopback and are exposed tailnet-only as `/term`, with `:8443` as a fallback. With `--term native` the terminal is served by `comandos dash` itself; `comandos install` sets that flag, but the unit in `systemd/cc-dash.service` that `install.sh` copies does not, and without it `/term/` is not served. `--term ttyd` is the legacy mode. The browser passes the dashboard token as a launch capability, and the native terminal handler (`cc-webterm-attach` in `ttyd` mode) validates it before opening tmux. There is no second password prompt; WireGuard/tailnet policy remains the network boundary. |
| Secrets on disk | `cc-notify.conf`, `dash-token` are `chmod 600`. The Telegram bot was retired; an old `telegram.env` is left untouched. |

The Markdown renderers escape agent/hook text before building HTML. The only
attributes filled from that text belong to links and are escaped too: the
target, limited to `http(s)` and `mailto:` URLs (`rel="noopener noreferrer"`)
and local file paths, and the link title. Other schemes stay plain text, so AI
output cannot inject script.

## What is intentionally powerful

`/send` and `/key` are **designed** to type into your agents
and run commands — that is the product. They are all behind the auth gate.
Anyone with your access token can drive agents through the dashboard/API and
open an interactive terminal when the optional web terminal is enabled. The
native terminal handler checks the token on every connection; in `ttyd` mode the
attach helper rejects connections without that token. Tailscale policy limits
which peers can reach the terminal. Treat the token like a password and keep the
terminal limited to trusted tailnet peers; `cc-mobile off` disables both
ComandOS Serve endpoints.

## Known gaps

Open in the current tree. The enforced rules and thresholds are listed in
[docs/GUARDS.md](docs/GUARDS.md).

- GET routes are gated by a list of protected prefixes (`API_GET` in
  `crates/comandos-core/src/dashboard_access.rs`), so a new GET route is open
  until someone adds it. `GET /fs/find` (folder names under `$HOME`) and
  `GET /project-icons` are outside the list today: they answer a tailnet peer
  without a token and do not check `Origin`.
- `GET /chat/media` (token-gated) serves any absolute path with an image or PDF
  extension, SVG included, and `POST /chat/open-file` hands any existing path
  to `xdg-open`. Neither is restricted to a project root.
- There is one long-lived token: no expiry, no rate limit on attempts and no
  per-device revocation (replacing `dash-token` unpairs every device). The
  pairing QR carries it in the URL (`/?token=…`).
- The dashboard sends no `Content-Security-Policy` or `X-Frame-Options` header.
- `cc-mobile` refuses to change Serve when Tailscale `AllowFunnel` is active
  on port 443 or on a ComandOS endpoint; the dashboard's own remote toggle
  (`/remote-on`) does not make that check.
- Secret redaction is narrow: it covers the Grok adapter's events and the
  process labels of handoff survivors. Transcripts, pane captures, popups and
  push notifications are not redacted, and `state/<project>.json` is written
  with mode `0644`.
- The news reader wraps fetched text in `<fuente>` without escaping it. A page
  that contains `</fuente>` leaves the mark; the sentence in the prompt is the
  only defense.
- This document does not yet cover the Android app, voice, the MCP broker or
  the model gateway.

## Reporting

Found something? Open a private security advisory on the repo, or email the
maintainer. Please don't file public issues for exploitable bugs.
