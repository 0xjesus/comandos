# Contributing to ComandOS

Thank you for your interest in contributing to **ComandOS** — a local-first mission control for AI coding agents built with Rust and Flutter.

## Ground Rules

1. **Local-first and zero telemetry:** Never add hosted ComandOS backends, analytics beacons, or outbound requests that are not explicitly initiated by the user and documented in [README.md](README.md#privacy-and-network).
2. **Security invariants:** Read [SECURITY.md](SECURITY.md) and [docs/GUARDS.md](docs/GUARDS.md) before changing HTTP routes, authentication, process management, or Tailscale integration.
   - `comandos-server` must always bind to `127.0.0.1` only.
   - Remote access is strictly Tailscale Serve (tailnet-only), **never** Tailscale Funnel.
   - `unsafe` Rust is forbidden in the main workspace (`Cargo.toml`).
3. **Bilingual UI (EN/ES):** New user-facing strings in `mobile/lib/` should support English and Spanish via `mobile/lib/core/l10n.dart` (`tr(context, en: ..., es: ...)`).

## Development Setup

### Prerequisites (Linux)
- Rust 1.96+ (`rustup`), `tmux`, `git`, `build-essential`, `pkg-config`, `libgtk-3-dev`, `clang`, `cmake`, `ninja-build`
- Flutter SDK (Dart 3.10.3+)

### Running Tests

```bash
# Rust workspace tests
cargo test -p comandos-core -p comandos-store -p comandos-runtime -p comandos-server -p comandos-extensions

# Flutter analyze & tests
cd mobile
flutter pub get
flutter analyze
flutter test
```

## Pull Request Process

1. Open an issue first for architectural changes or new platforms (such as Windows native ConPTY or iOS background relays).
2. Keep PRs focused, include unit/integration tests for bug fixes and new behavior, and update relevant docs (`README.md`, `SECURITY.md`, `CHANGELOG.md`).
3. Ensure CI (`.github/workflows/ci.yml`) is green before requesting review.

## Code of Conduct

All contributors agree to follow our [Code of Conduct](CODE_OF_CONDUCT.md).

## Security Vulnerabilities

Please **do not** open public issues for security vulnerabilities. Follow the private disclosure instructions in [SECURITY.md](SECURITY.md#reporting).
