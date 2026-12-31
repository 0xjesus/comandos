# Changelog

All notable changes to **ComandOS** are documented in this file.

## [Unreleased] — 2026-12-31

### Security
- **Auth gating (`comandos-core`):** Added `GET /fs/find`, `GET /project-icons`, and `/auth/` to `API_GET` so remote tailnet requests require a valid access token and matching `Origin`.
- **Path containment (`comandos-server`):** Restricted `GET /chat/media` and `POST /chat/open-file` to canonicalized paths inside `$HOME` or the system temp directory, blocking sensitive credential directories (`.ssh`, `.gnupg`, `.aws`, `.kube`, `.netrc`, `dash-token`, `dash-tokens.json`, `cc-notify.conf`, `.credentials.json`). SVG media remains sandboxed with strict CSP.
- **Security response headers (`comandos-server`):** Added default `X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy: no-referrer`, and `Content-Security-Policy` headers while preserving stricter per-route policies.
- **Auth rate limiting & per-device revocable tokens (`comandos-server`):** Added sliding-window `429 Too Many Requests` rate limiting on repeated remote `401` failures, plus revocable per-device tokens (`~/.claude/hooks/dash-tokens.json`, `0600`, optional TTL) managed via `GET/POST/DELETE /auth/tokens`.
- **Tailscale Funnel guard (`comandos-server`):** `POST /remote-on` and `POST /remote-webterm-on` now check `tailscale serve status --json` and refuse to modify Serve when `AllowFunnel` is active on port 443 or any ComandOS handler.
- **Private hook state files (`comandos-runtime`):** Changed `state/<project>.json` permissions from `0644` to `0600`.
- **News prompt boundary hardening (`comandos-runtime`):** Escaped `<fuente` / `</fuente` tags inside untrusted fetched text in `summary_prompt` and `sources_payload`.

### iOS & Android
- **iOS App Store readiness (`mobile/ios/`):**
  - Replaced `flutter_pty` with a desktop-only local override (`mobile/packages/flutter_pty`) so iOS builds never compile forbidden `fork()`/`execvp()` calls and Android APKs drop the unused `libflutter_pty.so`.
  - Implemented `pickFile` (`UIDocumentPickerViewController`), `prepareMediaPlayback` (`AVAudioSession`), and `watchRunning` in `AppDelegate.swift`, plus bilingual EN/ES QR scanner overlay.
  - Added mandatory `PrivacyInfo.xcprivacy` privacy manifest and `Runner.entitlements`, wired into `Runner.xcodeproj`.
- **Android release signing (`mobile/android/`):** Added support for real upload keystores via `android/key.properties` or `COMANDOS_KEYSTORE_*` environment variables (keeping local debug fallback only when no release keystore is configured).

### Localization, CI & Governance
- Added bilingual **English / Spanish** (`EN`/`ES`) locale support (`mobile/lib/core/l10n.dart`) with automatic OS detection and manual language selector in Settings.
- Added GitHub Actions CI (`.github/workflows/ci.yml`), `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `CHANGELOG.md`, and issue/PR templates.

## [2.4.66] — 2026-12-31
- Tab renaming via double-click, context menu, pane header title, and mobile long-press peek card.
- Immediate account badge refresh on live account switch across desktop and mobile.
- R2 file upload attachment flow and user message contrast improvements.
