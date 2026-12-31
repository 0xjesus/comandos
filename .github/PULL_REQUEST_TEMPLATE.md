## Summary
- What changed and why?

## Security & Local-First Checklist
- [ ] Server still binds exclusively to `127.0.0.1` (no `0.0.0.0`, no Tailscale Funnel)
- [ ] Any new HTTP/GET route is gated in `crates/comandos-core/src/dashboard_access.rs`
- [ ] No telemetry or undisclosed network calls added
- [ ] No `unsafe` Rust introduced in workspace crates

## Verification
- [ ] `cargo test` passes for affected crates
- [ ] `flutter analyze` and `flutter test` pass (if `mobile/` changed)
- [ ] Updated `SECURITY.md`, `README.md`, or `CHANGELOG.md` where applicable
