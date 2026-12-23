#!/usr/bin/env bash
set -euo pipefail

# Builds ComandOS Flutter Desktop for Linux x64 release.
# On Ubuntu/Debian systems where `clang` is installed without `lld`, Flutter 3.38's
# native_assets lookup expects `ld` or `ld.lld` next to the resolved `clang++` binary.
# When absent there, we provide a tiny temporary PATH shim forwarding to system
# clang/clang++/llvm-ar/ld.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MOBILE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FLUTTER_BIN="${FLUTTER_BIN:-/home/someguy/flutter_global_3_27_4/flutter/bin/flutter}"

SHIM_DIR=""
cleanup() {
  if [[ -n "$SHIM_DIR" && -d "$SHIM_DIR" ]]; then
    rm -rf "$SHIM_DIR"
  fi
}
trap cleanup EXIT

CLANG_REAL="$(readlink -f "$(command -v clang++)")"
CLANG_DIR="$(dirname "$CLANG_REAL")"
if [[ ! -x "$CLANG_DIR/ld.lld" && ! -x "$CLANG_DIR/ld" ]]; then
  SHIM_DIR="$(mktemp -d /tmp/comandos-flutter-cc.XXXXXX)"
  cat > "$SHIM_DIR/clang++" <<'EOF'
#!/bin/sh
exec /usr/bin/clang++ "$@"
EOF
  cat > "$SHIM_DIR/clang" <<'EOF'
#!/bin/sh
exec /usr/bin/clang "$@"
EOF
  cat > "$SHIM_DIR/ld" <<'EOF'
#!/bin/sh
exec /usr/bin/ld "$@"
EOF
  cat > "$SHIM_DIR/ar" <<'EOF'
#!/bin/sh
exec /usr/bin/ar "$@"
EOF
  chmod +x "$SHIM_DIR/clang++" "$SHIM_DIR/clang" "$SHIM_DIR/ld" "$SHIM_DIR/ar"
  export PATH="$SHIM_DIR:$PATH"
fi

cd "$MOBILE_DIR"
exec "$FLUTTER_BIN" build linux --release "$@"
