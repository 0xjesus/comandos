#!/usr/bin/env bash
# Instalador de ComandOS para Linux (Rust + Flutter). Sin sudo, sin Python, sin GTK/WebKit viejo.
#
# Esquema de instalación: el mismo que corre hoy en la máquina de referencia, donde hasta
# ahora se desplegaba a mano. <id> es el commit corto de 8 hex (o --release-id):
#
#   ~/.local/share/comandos/releases/<id>/comandos          binario Rust multi-llamada
#   ~/.local/share/comandos/releases/<id>/web/              bundle web/WASM; el servidor lo
#                                                           busca junto a su ejecutable
#                                                           (crates/comandos-server/src/dash/mod.rs)
#   ~/.local/share/comandos/releases/<id>-flutter/bundle/   app Flutter de escritorio
#   ~/.local/share/comandos/notifyd/comandos-notifyd-<id>   daemon de avisos (Rust + GTK 3)
#   ~/.local/share/comandos/releases/current  -> <id>            (symlink relativo)
#   ~/.local/share/comandos/releases/previous -> <id anterior>   (symlink relativo)
#   ~/.local/share/comandos/bin/comandos -> ../releases/<id>/comandos   (lo usan las unidades)
#   ~/.local/bin/comandos          -> releases/<id>/comandos
#   ~/.local/bin/cc-dash           -> ~/.local/share/comandos/bin/comandos (alias multi-llamada)
#   ~/.local/bin/comandos-notifyd  -> notifyd/comandos-notifyd-<id>
#   ~/.local/bin/cc-notifyd        -> notifyd/comandos-notifyd-<id>
#   ~/.local/bin/cc-app            -> releases/<id>-flutter/bundle/comandos_desktop
#
# No se delega en `comandos install --stage` (crates/comandos-cli/src/install/release.rs):
# ese instalador nombra las releases con 12 hex del SHA-256, guarda `previous` como archivo
# de texto y todavía modela un artefacto `comandos-app` de un crate borrado. Nada de eso
# coincide con lo desplegado, así que aquí se reproduce el esquema vivo.
#
# Garantías: nunca borra una release, nunca reinicia servicios, nunca ejecuta tmux ni
# systemctl, nunca enlaza nada de bin/ (Python). Cada enlace se cambia con enlace temporal
# + `mv -T` (rename atómico); si algo falla a media conmutación, se restauran los enlaces
# que ya se habían cambiado.
set -euo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
RUNNER="$REPO/scripts/rust-build-cache"
TMP_TAG=".install-sh-tmp"
# Unidades de usuario del stack Rust + Flutter. Fuera a propósito: cc-dash-legacy,
# cc-model-sync y comandos-token-audit (Python), cc-proxy (binario que este script no
# compila) y comandos-broker.service (v1, sustituido por v2).
UNIT_NAMES=(tmux.service cc-dash.service cc-notifyd.service comandos-broker-v2.service)

usage() {
  cat <<'EOF'
Uso: ./install.sh [--dry-run] [--skip-build] [--artifacts DIR] [--release-id ID]
                  [--units] [--prefix DIR] [--help]

Instala ComandOS (servidor Rust, daemon de avisos, bundle web y app Flutter de
escritorio) para el usuario actual, en Linux. No usa sudo, no instala paquetes del
sistema, no reinicia servicios y no toca tmux: al final imprime los comandos que
debes correr tú.

Pasos:
  1. Comprueba prerrequisitos y lista exactamente lo que falta.
  2. Compila (salvo --skip-build). Rust y web en un solo turno de scripts/rust-build-cache:
       cargo build --release --locked -p comandos-cli -p comandos-notifyd
       cargo run --locked -q -p xtask -- web-build      (= cargo xtask web-build)
     y después: (cd mobile && flutter build linux --release)
  3. Copia los artefactos a una release nueva bajo ~/.local/share/comandos
     (releases/<id>/, releases/<id>-flutter/, notifyd/comandos-notifyd-<id>).
     <id> es el commit corto. Nunca borra ni pisa una release anterior.
  4. Copia las unidades systemd de usuario que falten (todas con --units).
  5. Cambia de forma atómica releases/current, releases/previous,
     ~/.local/share/comandos/bin/comandos y, en ~/.local/bin: comandos, cc-dash,
     comandos-notifyd, cc-notifyd y cc-app. Si falla a la mitad, los restaura.

Opciones:
  --dry-run          No escribe nada: comprueba prerrequisitos e imprime el plan.
  --skip-build       No compila; instala los artefactos que ya existan.
  --artifacts DIR    Con --skip-build (lo implica): toma los artefactos de DIR, que
                     debe traer comandos, comandos-notifyd, bundle/ y, opcional, web/.
  --release-id ID    Nombre de la release en lugar del commit corto.
  --units            Reemplaza las unidades systemd existentes por las del repo
                     (guarda la anterior como <unidad>.bak-<fecha>; respeta las enmascaradas).
  --prefix DIR       Instala bajo DIR como si fuera $HOME. Para probar.
  -h, --help         Esta ayuda.

Prerrequisitos (este script no los instala):
  Siempre     Linux x86_64 o aarch64, bash, coreutils, util-linux (flock), diffutils, tmux.
  Rust        cargo y rustc (la versión de `rust-version` en Cargo.toml; instalar con
              rustup), cc, c++, make, cmake y libclang (whisper.cpp), pkg-config,
              cabeceras de GTK 3 (las pide comandos-notifyd), git y python3 (los usa
              scripts/rust-build-cache).
  Web/WASM    rustup target add wasm32-unknown-unknown
              cargo install --locked wasm-bindgen-cli --version =0.2.129
              cargo install --locked wasm-opt --version =0.116.1
  Flutter     flutter (SDK de flutter.dev, con el Dart que pide mobile/pubspec.yaml),
              clang++, cmake, ninja, pkg-config y gtk+-3.0, glib-2.0, gio-2.0.
  Debian/Ubuntu:
              sudo apt install tmux git build-essential pkg-config libgtk-3-dev \
                               clang cmake ninja-build python3
              (la guía de Flutter para Linux pide además liblzma-dev y libstdc++-12-dev)

No hace: registrar hooks de agentes, tocar ~/.claude, ~/.tmux.conf o fuentes, crear el
lanzador .desktop, ni los alias multi-llamada cc-* distintos de cc-dash (para esos:
`comandos install --link NOMBRE`).

Android: este script no instala el APK; se construye con `cd mobile && flutter build apk --release` y se instala a mano en el teléfono.
macOS y Windows: no están en soporte activo; el script se niega a correr ahí.
EOF
}

# Un stdout/stderr roto (tubería cerrada, terminal cerrada, disco del log lleno) no debe
# matar ni dejar a medias una instalación: los mensajes no son fatales y SIGPIPE se
# ignora (más abajo, pasada la ayuda).
say()  { printf '%s\n' "$*" 2>/dev/null || true; }
warn() { printf 'aviso: %s\n' "$*" >&2 2>/dev/null || true; }
die()  { printf 'error: %s\n' "$*" >&2 2>/dev/null || true; exit 1; }
die_usage() { printf 'error: %s\n(ver ./install.sh --help)\n' "$*" >&2 2>/dev/null || true; exit 2; }

# ---------------------------------------------------------------- argumentos
DRY_RUN=0
SKIP_BUILD=0
FORCE_UNITS=0
PREFIX_ARG=""
ARTIFACTS=""
RELEASE_ID=""
ID_FROM_GIT=0

need_value() { # $1=bandera $2=cuántos argumentos quedan $3=valor
  if [ "$2" -lt 2 ] || [ -z "$3" ] || [ "${3#-}" != "$3" ]; then
    die_usage "$1 necesita un valor"
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --dry-run) DRY_RUN=1 ;;
    --skip-build) SKIP_BUILD=1 ;;
    --units) FORCE_UNITS=1 ;;
    --prefix) need_value "$1" "$#" "${2:-}"; PREFIX_ARG="$2"; shift ;;
    --prefix=*) PREFIX_ARG="${1#--prefix=}"; [ -n "$PREFIX_ARG" ] || die_usage "--prefix necesita un valor" ;;
    --artifacts) need_value "$1" "$#" "${2:-}"; ARTIFACTS="$2"; shift ;;
    --artifacts=*) ARTIFACTS="${1#--artifacts=}"; [ -n "$ARTIFACTS" ] || die_usage "--artifacts necesita un valor" ;;
    --release-id) need_value "$1" "$#" "${2:-}"; RELEASE_ID="$2"; shift ;;
    --release-id=*) RELEASE_ID="${1#--release-id=}"; [ -n "$RELEASE_ID" ] || die_usage "--release-id necesita un valor" ;;
    *) die_usage "opción desconocida: $1" ;;
  esac
  shift
done
[ -z "$ARTIFACTS" ] || SKIP_BUILD=1
trap '' PIPE

# ---------------------------------------------------------------- plataforma
case "$(uname -s 2>/dev/null || echo desconocido)" in
  Linux) ;;
  Darwin) die "macOS no está en soporte activo: este instalador solo cubre Linux (Rust + Flutter)." ;;
  MINGW*|MSYS*|CYGWIN*|Windows_NT) die "Windows no está en soporte activo: este instalador solo cubre Linux (Rust + Flutter)." ;;
  *) die "sistema no soportado ($(uname -s 2>/dev/null || echo desconocido)): este instalador solo cubre Linux." ;;
esac
case "$(uname -m)" in
  x86_64) FLUTTER_ARCH=x64 ;;
  aarch64|arm64) FLUTTER_ARCH=arm64 ;;
  *) FLUTTER_ARCH="" ;;
esac
if grep -qi microsoft /proc/version 2>/dev/null; then
  warn "WSL detectado: es Linux y el script sigue, pero esta combinación no se prueba."
fi

# ---------------------------------------------------------------- rutas e id
SANDBOX=0
if [ -n "$PREFIX_ARG" ]; then
  case "$PREFIX_ARG" in
    -*|"~"*|*$'\n'*) die_usage "--prefix inválido ('$PREFIX_ARG'): da una ruta de directorio (sin ~ sin expandir ni guion inicial)." ;;
  esac
  ROOT="$(realpath -m -- "$PREFIX_ARG")"
  [ "$ROOT" != "/" ] || die_usage "--prefix no puede ser /"
  # --prefix "$HOME" es una instalación real, no una prueba.
  if [ -n "${HOME:-}" ] && [ "$ROOT" = "$(realpath -m -- "$HOME")" ]; then
    [ "$(id -u)" -ne 0 ] || die "no lo corras como root ni con sudo."
  else
    SANDBOX=1
  fi
else
  [ "$(id -u)" -ne 0 ] || die "no lo corras como root ni con sudo: instala para el usuario actual (o usa --prefix)."
  ROOT="${HOME:-}"
  case "$ROOT" in
    /?*) ;;
    *) die "HOME no es una ruta absoluta ('$ROOT'); define HOME o usa --prefix." ;;
  esac
  ROOT="${ROOT%/}"
fi
case "$ROOT" in
  *$'\n'*) die "la ruta de instalación contiene un salto de línea." ;;
esac
BIN="$ROOT/.local/bin"
SHARE="$ROOT/.local/share/comandos"
SHARE_BIN="$SHARE/bin"
RELEASES="$SHARE/releases"
NOTIFYD_DIR="$SHARE/notifyd"
UNIT_DIR="$ROOT/.config/systemd/user"
LOCK_FILE="$SHARE/.install-sh.lock"

if [ -z "$RELEASE_ID" ]; then
  RELEASE_ID="$(git -C "$REPO" rev-parse --short=8 HEAD 2>/dev/null || true)"
  [ -n "$RELEASE_ID" ] || die "no pude leer el commit de $REPO (¿falta git o no es un checkout con commits?). Pasa --release-id ID."
  ID_FROM_GIT=1
fi
if ! [[ "$RELEASE_ID" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
  die_usage "--release-id inválido ('$RELEASE_ID'): usa letras, dígitos, punto, guion y guion bajo (máx. 64)."
fi
case "$RELEASE_ID" in
  current|previous|*-flutter) die_usage "--release-id no puede ser 'current', 'previous' ni terminar en '-flutter' (nombres reservados)." ;;
esac

# Directorio de compilación compartido. Es el que fija scripts/rust-build-cache
# (`<repo principal>/.build/target-integration-acp`); se calcula igual que allí porque
# --skip-build sin --artifacts lee de él sin invocar al runner. Al compilar no se usa:
# el runner exporta CARGO_TARGET_DIR y de ahí se copia (ver build_all).
TARGET_DIR=""
if [ -z "$ARTIFACTS" ]; then
  git_common="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  if [ -n "$git_common" ]; then
    TARGET_DIR="$(cd -- "$(dirname -- "$git_common")" && pwd -P)/.build/target-integration-acp"
  fi
fi
if [ -n "$ARTIFACTS" ]; then
  [ -d "$ARTIFACTS" ] || die "--artifacts: '$ARTIFACTS' no es un directorio."
  ARTIFACTS="$(cd -- "$ARTIFACTS" && pwd -P)"
  SRC_COMANDOS="$ARTIFACTS/comandos"
  SRC_NOTIFYD="$ARTIFACTS/comandos-notifyd"
  SRC_BUNDLE="$ARTIFACTS/bundle"
  SRC_WEB="$ARTIFACTS/web"
else
  SRC_COMANDOS="$TARGET_DIR/release/comandos"
  SRC_NOTIFYD="$TARGET_DIR/release/comandos-notifyd"
  SRC_BUNDLE="$REPO/mobile/build/linux/$FLUTTER_ARCH/release/bundle"
  SRC_WEB="$TARGET_DIR/web"
fi
DST_RELEASE="$RELEASES/$RELEASE_ID"
DST_FLUTTER="$RELEASES/$RELEASE_ID-flutter"
DST_NOTIFYD="$NOTIFYD_DIR/comandos-notifyd-$RELEASE_ID"

# ---------------------------------------------------------------- prerrequisitos
MISSING=()
miss() { MISSING+=("$1"); }
have() { command -v -- "$1" >/dev/null 2>&1; }
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n 1)" = "$2" ]; } # $1 >= $2

check_prerequisites() {
  local tool min got sysroot flutter_real dart_file mod
  for tool in ln mv cp rm mkdir install readlink realpath cmp diff flock sort head od; do
    have "$tool" || miss "$tool (paquetes coreutils, diffutils, util-linux)"
  done
  have tmux || miss "tmux — las sesiones viven en tmux (apt: tmux)"

  if [ "$SKIP_BUILD" -eq 1 ]; then
    return 0
  fi

  # Rust: binarios `comandos` y `comandos-notifyd` a través del runner del repo.
  [ -n "$TARGET_DIR" ] || miss "checkout git de ComandOS — scripts/rust-build-cache lo exige (apt: git; clona el repo, no un tarball)"
  [ -x "$RUNNER" ] || miss "scripts/rust-build-cache ejecutable en $REPO"
  have git || miss "git — lo usa scripts/rust-build-cache (apt: git)"
  have python3 || miss "python3 — lo usa scripts/rust-build-cache para su recolector (apt: python3)"
  have cargo || miss "cargo — toolchain de Rust (https://rustup.rs)"
  have cc || miss "cc — compilador C y enlazador (apt: build-essential)"
  # whisper-rs-sys (dictado en comandos-server) compila whisper.cpp con cmake y genera
  # sus bindings con bindgen, que carga libclang.
  have c++ || miss "c++ — compilador C++ para whisper.cpp (apt: build-essential)"
  have make || miss "make — lo usa cmake al compilar whisper.cpp (apt: build-essential)"
  have pkg-config || miss "pkg-config (apt: pkg-config)"
  if have pkg-config && ! pkg-config --exists gtk+-3.0 2>/dev/null; then
    miss "cabeceras de GTK 3 (pkg-config gtk+-3.0) — las piden comandos-notifyd y Flutter Linux (apt: libgtk-3-dev)"
  fi
  if have rustc; then
    min="$(sed -n 's/^rust-version *= *"\([0-9.]*\)".*/\1/p' "$REPO/Cargo.toml" 2>/dev/null | head -n 1 || true)"
    got="$(rustc --version 2>/dev/null | sed -n 's/^rustc \([0-9][0-9.]*\).*/\1/p' || true)"
    if [ -z "$got" ]; then
      miss "rustc que funcione — \`rustc --version\` falla (¿rustup sin toolchain? rustup default stable)"
    elif [ -n "$min" ] && ! ver_ge "$got" "$min"; then
      miss "rustc >= $min (hay $got) — actualiza con: rustup update"
    fi
    sysroot="$(rustc --print sysroot 2>/dev/null || true)"
    if [ -z "$sysroot" ] || [ ! -d "$sysroot/lib/rustlib/wasm32-unknown-unknown" ]; then
      miss "target wasm32-unknown-unknown — bundle web (rustup target add wasm32-unknown-unknown)"
    fi
  else
    miss "rustc — toolchain de Rust (https://rustup.rs)"
  fi
  # Versiones exactas que exige `xtask web-build` (se leen de su fuente para no desfasarse).
  min="$(sed -n 's/^pub const WASM_BINDGEN_VERSION: &str = "\(.*\)";.*/\1/p' "$REPO/xtask/src/web_build.rs" 2>/dev/null | head -n 1 || true)"
  got="$("${WASM_BINDGEN:-wasm-bindgen}" --version 2>/dev/null | head -n 1 || true)"
  if [ -z "$got" ] || { [ -n "$min" ] && [ "${got##* }" != "$min" ]; }; then
    miss "wasm-bindgen ${min:-0.2.129} exacto (hay: ${got:-ninguno}) — bundle web (cargo install --locked wasm-bindgen-cli --version =${min:-0.2.129})"
  fi
  min="$(sed -n 's/^pub const WASM_OPT_VERSION: &str = "\(.*\)";.*/\1/p' "$REPO/xtask/src/web_build.rs" 2>/dev/null | head -n 1 || true)"
  got="$("${WASM_OPT:-wasm-opt}" --version 2>/dev/null | head -n 1 || true)"
  if [ -z "$got" ] || { [ -n "$min" ] && [[ " $got " != *" version $min "* ]]; }; then
    miss "wasm-opt versión ${min:-116} (hay: ${got:-ninguno}) — bundle web (cargo install --locked wasm-opt --version =0.116.1)"
  fi

  # Flutter Linux: lo que piden mobile/linux/CMakeLists.txt y mobile/linux/flutter/CMakeLists.txt.
  [ -n "$FLUTTER_ARCH" ] || miss "arquitectura soportada por Flutter Linux (x86_64 o aarch64; hay $(uname -m))"
  [ -f "$REPO/mobile/pubspec.yaml" ] || miss "mobile/pubspec.yaml en $REPO (proyecto Flutter)"
  if have flutter; then
    flutter_real="$(realpath -- "$(command -v flutter)" 2>/dev/null || true)"
    dart_file="$(dirname -- "$flutter_real")/cache/dart-sdk/version"
    min="$(sed -n 's/^  sdk: *["'"'"']\{0,1\}\^\{0,1\}\([0-9][0-9.]*\).*/\1/p' "$REPO/mobile/pubspec.yaml" 2>/dev/null | head -n 1 || true)"
    if [ -n "$min" ] && [ -r "$dart_file" ]; then
      got="$(sed -n '1s/^\([0-9][0-9.]*\).*/\1/p' "$dart_file" 2>/dev/null || true)"
      if [ -n "$got" ] && ! ver_ge "$got" "$min"; then
        miss "Flutter con Dart >= $min (el flutter del PATH, $flutter_real, trae Dart $got)"
      fi
    fi
  else
    miss "flutter — SDK de Flutter en el PATH (https://docs.flutter.dev/get-started/install/linux)"
  fi
  have clang++ || miss "clang++ — Flutter Linux; el paquete trae además libclang, que usa bindgen (apt: clang)"
  have cmake || miss "cmake — whisper.cpp y Flutter Linux (apt: cmake)"
  have ninja || miss "ninja — Flutter Linux (apt: ninja-build)"
  if have pkg-config; then
    for mod in glib-2.0 gio-2.0; do
      pkg-config --exists "$mod" 2>/dev/null || miss "pkg-config $mod — Flutter Linux (apt: libgtk-3-dev, libglib2.0-dev)"
    done
  fi
}

report_missing() {
  local item
  [ "${#MISSING[@]}" -gt 0 ] || return 0
  printf 'error: faltan prerrequisitos (este script no instala paquetes ni usa sudo):\n' >&2
  for item in "${MISSING[@]}"; do printf '  - %s\n' "$item" >&2; done
  printf 'En Debian/Ubuntu, los del sistema: sudo apt install tmux git build-essential pkg-config libgtk-3-dev clang cmake ninja-build python3\n' >&2
  printf 'No se compiló ni se instaló nada.\n' >&2
  exit 1
}

# ---------------------------------------------------------------- destino
# Enlaces que se conmutan: rutas y destinos en paralelo.
LINK_PATH=()
LINK_TARGET=()
LINK_HAD=()
LINK_OLD=()
LINK_TRIED=()
OLD_CURRENT=""
WARNED_CURRENT=0

plan_links() {
  local current_raw candidate
  LINK_PATH=(); LINK_TARGET=()
  LINK_PATH+=("$SHARE_BIN/comandos");   LINK_TARGET+=("../releases/$RELEASE_ID/comandos")
  LINK_PATH+=("$BIN/comandos");         LINK_TARGET+=("$DST_RELEASE/comandos")
  LINK_PATH+=("$BIN/cc-dash");          LINK_TARGET+=("$SHARE_BIN/comandos")
  LINK_PATH+=("$BIN/comandos-notifyd"); LINK_TARGET+=("$DST_NOTIFYD")
  LINK_PATH+=("$BIN/cc-notifyd");       LINK_TARGET+=("$DST_NOTIFYD")
  LINK_PATH+=("$BIN/cc-app");           LINK_TARGET+=("$DST_FLUTTER/bundle/comandos_desktop")
  # `previous` solo cambia si `current` apunta hoy a OTRA release que sigue en disco.
  OLD_CURRENT=""
  if [ -L "$RELEASES/current" ]; then
    current_raw="$(readlink -- "$RELEASES/current")"
    candidate="$(basename -- "$current_raw")"
    if [[ "$candidate" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && [ -d "$RELEASES/$candidate" ] \
       && [ "$candidate" != "current" ] && [ "$candidate" != "previous" ]; then
      OLD_CURRENT="$candidate"
    elif [ "$WARNED_CURRENT" -eq 0 ]; then
      WARNED_CURRENT=1
      warn "releases/current está roto (apunta a '$current_raw', que no es una release en disco): se reemplaza y releases/previous no se toca."
    fi
  fi
  if [ -n "$OLD_CURRENT" ] && [ "$OLD_CURRENT" != "$RELEASE_ID" ]; then
    LINK_PATH+=("$RELEASES/previous"); LINK_TARGET+=("$OLD_CURRENT")
  fi
  # `current` va al final: dice que la conmutación terminó.
  LINK_PATH+=("$RELEASES/current"); LINK_TARGET+=("$RELEASE_ID")
}

# Primer ancestro existente de una ruta: debe ser un directorio escribible.
check_writable_parent() {
  local dir="$1"
  while [ ! -e "$dir" ] && [ ! -L "$dir" ]; do dir="$(dirname -- "$dir")"; done
  if [ ! -d "$dir" ]; then
    PROBLEMS+=("$dir no es un directorio (hace falta para crear $1)")
  elif [ ! -w "$dir" ] || [ ! -x "$dir" ]; then
    PROBLEMS+=("sin permiso de escritura en $dir (hace falta para $1)")
  fi
}

PROBLEMS=()
check_destination() {
  local i path dir
  PROBLEMS=()
  plan_links
  for dir in "$BIN" "$SHARE_BIN" "$RELEASES" "$NOTIFYD_DIR" "$UNIT_DIR"; do
    check_writable_parent "$dir"
  done
  for i in "${!LINK_PATH[@]}"; do
    path="${LINK_PATH[$i]}"
    if [ -e "$path" ] && [ ! -L "$path" ]; then
      PROBLEMS+=("$path existe y no es un enlace simbólico: no se pisa. Muévelo a mano y repite.")
    fi
  done
  if [ "${#PROBLEMS[@]}" -gt 0 ]; then
    printf 'error: el destino no está listo; no se cambió nada:\n' >&2
    for path in "${PROBLEMS[@]}"; do printf '  - %s\n' "$path" >&2; done
    exit 1
  fi
}

# ---------------------------------------------------------------- compilación
# El target de Cargo lo comparten todos los worktrees y agentes, y el runner suelta su
# candado al terminar cada comando. Por eso se compila Y se copia el resultado a un
# directorio privado dentro de UNA sola invocación del runner: así nadie puede recompilar
# encima entre el build y la copia, y lo que se instala es lo que se acaba de compilar.
BUILD_STAGE=""
# shellcheck disable=SC2016  # se expande dentro del bash que lanza el runner
BUILD_SCRIPT='set -euo pipefail
cargo build --release --locked -p comandos-cli -p comandos-notifyd
cargo run --locked -q -p xtask -- web-build
install -m 0755 -- "$CARGO_TARGET_DIR/release/comandos" "$1/comandos"
install -m 0755 -- "$CARGO_TARGET_DIR/release/comandos-notifyd" "$1/comandos-notifyd"
mkdir -- "$1/web"
cp -a -- "$CARGO_TARGET_DIR/web/." "$1/web/"
: > "$1/.completo"'

build_all() {
  local status=0
  say "Compilando (puede tardar; si otra compilación tiene el candado del runner, espera su turno):"
  if [ "$DRY_RUN" -eq 1 ]; then
    say "  [plan] en una sola invocación de scripts/rust-build-cache (un solo turno de Cargo):"
    say "  [plan]   cargo build --release --locked -p comandos-cli -p comandos-notifyd"
    say "  [plan]   cargo run --locked -q -p xtask -- web-build"
    say "  [plan]   copiar comandos, comandos-notifyd y web/ a un directorio temporal privado"
    say "  [plan] (cd $REPO/mobile && flutter build linux --release)"
    return 0
  fi
  BUILD_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/$TMP_TAG.XXXXXXXX")"
  TMP_PATHS+=("$BUILD_STAGE")
  say "  Rust + web/WASM: cargo build --release --locked; cargo xtask web-build"
  ( cd -- "$REPO" && "$RUNNER" -- bash -c "$BUILD_SCRIPT" install-sh-build "$BUILD_STAGE" ) || status=$?
  if [ "$status" -eq 75 ] && [ -e "$BUILD_STAGE/.completo" ]; then
    # El runner también comprueba el presupuesto DESPUÉS del comando: la compilación
    # terminó y ya está copiada; lo que rechaza son compilaciones nuevas.
    warn "scripts/rust-build-cache avisa de que la caché quedó fuera de presupuesto tras compilar. La instalación sigue con lo ya compilado; libera la caché como indica CLAUDE.md («Al entregar»)."
  elif [ "$status" -eq 75 ]; then
    printf 'error: scripts/rust-build-cache rechazó la compilación por presupuesto de caché\n' >&2 || true
    printf '       (más de 16 GiB usados o menos de 16 GiB libres; el detalle está arriba).\n' >&2 || true
    printf '       No se instaló nada. Libera la caché como indica CLAUDE.md («Al entregar») y repite.\n' >&2 || true
    exit 75
  elif [ "$status" -eq 64 ]; then
    die "scripts/rust-build-cache rechazó la invocación (código 64); no se instaló nada."
  elif [ "$status" -ne 0 ] || [ ! -e "$BUILD_STAGE/.completo" ]; then
    die "falló la compilación de Rust o del bundle web (código $status); no se instaló nada."
  fi
  SRC_COMANDOS="$BUILD_STAGE/comandos"
  SRC_NOTIFYD="$BUILD_STAGE/comandos-notifyd"
  SRC_WEB="$BUILD_STAGE/web"
  say "  Flutter: flutter build linux --release"
  ( cd -- "$REPO/mobile" && flutter build linux --release ) \
    || die "falló «flutter build linux --release»; no se instaló nada."
}

# ---------------------------------------------------------------- artefactos
HAVE_WEB=0
is_elf() { [ "$(head -c 4 -- "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; }

check_artifacts() {
  local bad=() item
  if [ -z "$ARTIFACTS" ] && [ -z "$TARGET_DIR" ] && [ -z "$BUILD_STAGE" ]; then
    die "no hay checkout git del que deducir el directorio de compilación; pasa --artifacts DIR."
  fi
  if [ ! -f "$SRC_COMANDOS" ] || [ ! -x "$SRC_COMANDOS" ] || ! is_elf "$SRC_COMANDOS"; then
    bad+=("binario comandos: $SRC_COMANDOS")
  fi
  if [ ! -f "$SRC_NOTIFYD" ] || [ ! -x "$SRC_NOTIFYD" ] || ! is_elf "$SRC_NOTIFYD"; then
    bad+=("binario comandos-notifyd: $SRC_NOTIFYD")
  fi
  if [ ! -f "$SRC_BUNDLE/comandos_desktop" ] || [ ! -x "$SRC_BUNDLE/comandos_desktop" ] \
     || ! is_elf "$SRC_BUNDLE/comandos_desktop" || [ ! -f "$SRC_BUNDLE/lib/libapp.so" ] \
     || [ ! -d "$SRC_BUNDLE/data" ]; then
    bad+=("bundle Flutter (comandos_desktop, lib/libapp.so, data/): $SRC_BUNDLE")
  fi
  HAVE_WEB=0
  if [ -f "$SRC_WEB/manifest.json" ]; then
    HAVE_WEB=1
  elif [ -e "$SRC_WEB" ]; then
    bad+=("bundle web sin manifest.json: $SRC_WEB")
  elif [ "$SKIP_BUILD" -eq 0 ]; then
    bad+=("bundle web (manifest.json): $SRC_WEB")
  fi
  for item in "$SRC_BUNDLE" "$SRC_WEB"; do
    if [ -d "$item" ] && [ -n "$(find "$item/" -type l -print -quit 2>/dev/null || true)" ]; then
      bad+=("$item contiene enlaces simbólicos: la release debe ser una copia completa")
    fi
  done
  if [ "${#bad[@]}" -gt 0 ]; then
    printf 'error: faltan artefactos o no son ejecutables ELF válidos; no se instaló nada:\n' >&2
    for item in "${bad[@]}"; do printf '  - %s\n' "$item" >&2; done
    if [ "$SKIP_BUILD" -eq 1 ]; then
      printf 'Compila sin --skip-build, o pasa --artifacts DIR con comandos, comandos-notifyd, bundle/ y web/.\n' >&2
    fi
    exit 1
  fi
  if [ "$HAVE_WEB" -eq 0 ]; then
    warn "sin bundle web en los artefactos: la release va sin web/ y el servidor usará <repo>/target/web, como hasta hoy."
  fi
}

# Estado de cada pieza en el destino: absent | same | differs.
state_release() {
  if [ ! -e "$DST_RELEASE" ] && [ ! -L "$DST_RELEASE" ]; then echo absent; return 0; fi
  if [ -L "$DST_RELEASE" ] || [ ! -d "$DST_RELEASE" ]; then echo differs; return 0; fi
  if ! cmp -s -- "$SRC_COMANDOS" "$DST_RELEASE/comandos"; then echo differs; return 0; fi
  if [ "$HAVE_WEB" -eq 1 ]; then
    if [ ! -d "$DST_RELEASE/web" ] || ! diff -r -q -- "$SRC_WEB/" "$DST_RELEASE/web/" >/dev/null 2>&1; then
      echo differs; return 0
    fi
  elif [ -e "$DST_RELEASE/web" ]; then
    echo differs; return 0
  fi
  echo same
}
state_flutter() {
  if [ ! -e "$DST_FLUTTER" ] && [ ! -L "$DST_FLUTTER" ]; then echo absent; return 0; fi
  if [ -L "$DST_FLUTTER" ] || [ ! -d "$DST_FLUTTER/bundle" ]; then echo differs; return 0; fi
  if diff -r -q -- "$SRC_BUNDLE/" "$DST_FLUTTER/bundle/" >/dev/null 2>&1; then echo same; else echo differs; fi
}
state_notifyd() {
  if [ ! -e "$DST_NOTIFYD" ] && [ ! -L "$DST_NOTIFYD" ]; then echo absent; return 0; fi
  if [ ! -L "$DST_NOTIFYD" ] && [ -f "$DST_NOTIFYD" ] && cmp -s -- "$SRC_NOTIFYD" "$DST_NOTIFYD"; then
    echo same
  else
    echo differs
  fi
}

ST_RELEASE=""; ST_FLUTTER=""; ST_NOTIFYD=""
check_existing_release() {
  local conflicts=() item
  ST_RELEASE="$(state_release)"; ST_FLUTTER="$(state_flutter)"; ST_NOTIFYD="$(state_notifyd)"
  [ "$ST_RELEASE" != differs ] || conflicts+=("$DST_RELEASE")
  [ "$ST_FLUTTER" != differs ] || conflicts+=("$DST_FLUTTER")
  [ "$ST_NOTIFYD" != differs ] || conflicts+=("$DST_NOTIFYD")
  if [ "${#conflicts[@]}" -gt 0 ]; then
    printf 'error: la release %s ya existe con OTRO contenido; no se pisa y no se cambió nada:\n' "$RELEASE_ID" >&2
    for item in "${conflicts[@]}"; do printf '  - %s\n' "$item" >&2; done
    printf 'Haz commit (el id sale del commit) o elige otro nombre con --release-id ID.\n' >&2
    exit 1
  fi
}

# ---------------------------------------------------------------- escritura
TMP_PATHS=()
UNITS_NEW=()
UNITS_REPLACED=()
STAGED=0
SWITCHING=0
LINKS_CHANGED=0

new_tmp() { # imprime una ruta temporal hermana de $1 (quien la usa la apunta en TMP_PATHS)
  printf '%s/%s.%s.%s' "$(dirname -- "$1")" "$TMP_TAG" "$$" "$(basename -- "$1")"
}

# Restos de una corrida anterior que murió sin limpiar (kill -9, corte de luz). Solo se
# llama con el candado tomado, así que no pueden ser de otra corrida viva.
clean_stale_tmp() {
  local dir path
  for dir in "$BIN" "$SHARE_BIN" "$RELEASES" "$NOTIFYD_DIR" "$UNIT_DIR"; do
    [ -d "$dir" ] || continue
    for path in "$dir/$TMP_TAG".*; do
      if [ -e "$path" ] || [ -L "$path" ]; then
        rm -rf -- "$path"
      fi
    done
  done
}

set_link() { # $1=ruta $2=destino; atómico. Devuelve estado, no aborta.
  local path="$1" target="$2" tmp
  tmp="$(new_tmp "$path")"; TMP_PATHS+=("$tmp")
  rm -f -- "$tmp" || return 1
  ln -s -- "$target" "$tmp" || return 1
  if ! mv -T -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    return 1
  fi
}

rollback_links() {
  local i path failed=0 manual=() line
  for (( i = ${#LINK_PATH[@]} - 1; i >= 0; i-- )); do
    [ "${LINK_TRIED[$i]:-0}" = 1 ] || continue
    path="${LINK_PATH[$i]}"
    if [ "${LINK_HAD[$i]}" = 1 ]; then
      if ! set_link "$path" "${LINK_OLD[$i]}" 2>/dev/null; then
        failed=1
        manual+=("$(printf 'ln -sfn -- %q %q' "${LINK_OLD[$i]}" "$path")")
      fi
    elif [ -L "$path" ]; then
      if ! rm -f -- "$path" 2>/dev/null; then
        failed=1
        manual+=("$(printf 'rm -f -- %q' "$path")")
      fi
    fi
  done
  # Los mensajes van después de restaurar: si stderr está roto, los enlaces ya volvieron.
  if [ "$failed" -eq 0 ]; then
    printf 'error: la conmutación de enlaces se interrumpió. Enlaces restaurados: sigue activa la instalación anterior.\n' >&2
  else
    printf 'error: la conmutación de enlaces se interrumpió y NO pude restaurar todos: la instalación quedó mezclada. Corre a mano:\n' >&2
    for line in "${manual[@]}"; do printf '  %s\n' "$line" >&2; done
  fi
}

on_exit() {
  local status=$? path
  # Aquí nada debe abortar: ni un mensaje que no se pueda escribir ni una señal.
  set +e
  trap - EXIT
  trap '' INT TERM HUP PIPE
  if [ "$SWITCHING" -eq 1 ]; then
    rollback_links
  fi
  for path in ${TMP_PATHS[@]+"${TMP_PATHS[@]}"}; do
    case "$path" in
      */"$TMP_TAG".*) rm -rf -- "$path" 2>/dev/null ;;
    esac
  done
  if [ "$status" -ne 0 ] && [ "$STAGED" -eq 1 ]; then
    printf 'nota: la release %s quedó copiada en %s pero NO activa; la próxima corrida la reutiliza.\n' \
      "$RELEASE_ID" "$RELEASES" >&2
  fi
  if [ "$status" -ne 0 ] && [ $(( ${#UNITS_NEW[@]} + ${#UNITS_REPLACED[@]} )) -gt 0 ] && [ "$DRY_RUN" -eq 0 ]; then
    printf 'nota: las unidades systemd ya copiadas o reemplazadas se quedan en %s (no tienen efecto hasta daemon-reload).\n' \
      "$UNIT_DIR" >&2
  fi
  exit "$status"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

stage_release() {
  local tmp
  tmp="$(new_tmp "$DST_RELEASE")"; TMP_PATHS+=("$tmp")
  mkdir -- "$tmp"
  install -m 0755 -- "$SRC_COMANDOS" "$tmp/comandos"
  if [ "$HAVE_WEB" -eq 1 ]; then
    mkdir -- "$tmp/web"
    cp -a -- "$SRC_WEB/." "$tmp/web/"
  fi
  mv -T -- "$tmp" "$DST_RELEASE"
}
stage_flutter() {
  local tmp
  tmp="$(new_tmp "$DST_FLUTTER")"; TMP_PATHS+=("$tmp")
  mkdir -- "$tmp" "$tmp/bundle"
  cp -a -- "$SRC_BUNDLE/." "$tmp/bundle/"
  mv -T -- "$tmp" "$DST_FLUTTER"
}
stage_notifyd() {
  local tmp
  tmp="$(new_tmp "$DST_NOTIFYD")"; TMP_PATHS+=("$tmp")
  install -m 0755 -- "$SRC_NOTIFYD" "$tmp"
  mv -T -- "$tmp" "$DST_NOTIFYD"
}

stage_piece() { # $1=estado $2=destino $3=función
  case "$1" in
    same) say "  ya instalado, idéntico: $2" ;;
    absent)
      if [ "$DRY_RUN" -eq 1 ]; then
        say "  [plan] crear $2"
      else
        "$3"
        STAGED=1
        say "  creado: $2"
      fi ;;
    pending) say "  [plan] crear $2 tras compilar (si ya existe con otro contenido, se aborta sin cambios)" ;;
  esac
}

# Enmascarada para systemd: enlace a /dev/null o archivo vacío.
unit_is_masked() { [ -e "$1" ] && [ ! -d "$1" ] && [ ! -s "$1" ]; }

install_units() {
  local unit src dst tmp backup n
  for unit in "${UNIT_NAMES[@]}"; do
    src="$REPO/systemd/$unit"
    dst="$UNIT_DIR/$unit"
    if [ ! -f "$src" ]; then
      warn "el repo no trae systemd/$unit: se omite."
      continue
    fi
    if [ -e "$dst" ] || [ -L "$dst" ]; then
      if [ "$FORCE_UNITS" -eq 0 ]; then
        say "  ya existe, se conserva: $dst (usa --units para reemplazarla)"
        continue
      fi
      if unit_is_masked "$dst"; then
        say "  enmascarada (vacía o -> /dev/null), se conserva: $dst"
        continue
      fi
      if [ -d "$dst" ]; then
        warn "$dst es un directorio: no se toca."
        continue
      fi
      if cmp -s -- "$src" "$dst"; then
        say "  ya idéntica a la del repo: $dst"
        continue
      fi
      # Copia de seguridad con nombre único: una segunda edición nunca pisa la primera.
      backup="$dst.bak-$(date +%Y%m%d-%H%M%S)"
      n=0
      while [ -e "$backup" ] || [ -L "$backup" ]; do
        n=$((n + 1)); backup="$dst.bak-$(date +%Y%m%d-%H%M%S)-$n"
      done
      if [ "$DRY_RUN" -eq 1 ]; then
        say "  [plan] reemplazar $dst (copia de la anterior en $backup)"
      else
        tmp="$(new_tmp "$backup")"; TMP_PATHS+=("$tmp")
        cp -P -- "$dst" "$tmp"
        mv -T -- "$tmp" "$backup"
        tmp="$(new_tmp "$dst")"; TMP_PATHS+=("$tmp")
        install -m 0644 -- "$src" "$tmp"
        mv -T -- "$tmp" "$dst"
        say "  reemplazada: $dst (anterior en $backup)"
      fi
      UNITS_REPLACED+=("$unit")
    else
      if [ "$DRY_RUN" -eq 1 ]; then
        say "  [plan] copiar $src -> $dst"
      else
        tmp="$(new_tmp "$dst")"; TMP_PATHS+=("$tmp")
        install -m 0644 -- "$src" "$tmp"
        mv -T -- "$tmp" "$dst"
        say "  copiada: $dst"
      fi
      UNITS_NEW+=("$unit")
    fi
  done
}

switch_links() {
  local i path target old
  LINK_HAD=(); LINK_OLD=(); LINK_TRIED=()
  for i in "${!LINK_PATH[@]}"; do
    path="${LINK_PATH[$i]}"
    if [ -L "$path" ]; then
      LINK_HAD[i]=1; LINK_OLD[i]="$(readlink -- "$path")"
    else
      LINK_HAD[i]=0; LINK_OLD[i]=""
    fi
    LINK_TRIED[i]=0
  done
  [ "$DRY_RUN" -eq 1 ] || SWITCHING=1
  for i in "${!LINK_PATH[@]}"; do
    path="${LINK_PATH[$i]}"; target="${LINK_TARGET[$i]}"; old="${LINK_OLD[$i]}"
    if [ "${LINK_HAD[$i]}" = 1 ] && [ "$old" = "$target" ]; then
      say "  sin cambio: $path -> $target"
      continue
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
      say "  [plan] $path -> $target (antes: ${old:-no existía})"
    else
      LINK_TRIED[i]=1
      set_link "$path" "$target" || die "no pude enlazar $path -> $target"
      say "  $path -> $target (antes: ${old:-no existía})"
    fi
    LINKS_CHANGED=$((LINKS_CHANGED + 1))
    # Solo para probar la restauración, y solo en un --prefix de pruebas.
    if [ "$SANDBOX" -eq 1 ] && [ "$DRY_RUN" -eq 0 ] \
       && [ "${COMANDOS_INSTALL_TEST_FAIL_AFTER:-0}" = "$LINKS_CHANGED" ]; then
      die "fallo simulado tras $LINKS_CHANGED enlace(s) (COMANDOS_INSTALL_TEST_FAIL_AFTER)"
    fi
  done
  SWITCHING=0
}

# ---------------------------------------------------------------- ejecución
say "ComandOS: instalación Rust + Flutter para Linux"
say "  repo:     $REPO"
say "  destino:  $ROOT$([ "$SANDBOX" -eq 0 ] || printf ' (--prefix: pruebas)')"
say "  release:  $RELEASE_ID"
if [ "$DRY_RUN" -eq 1 ]; then say "  modo:     --dry-run (no se escribe nada)"; fi
if [ "$ID_FROM_GIT" -eq 1 ] \
   && [ -n "$(git --no-optional-locks -C "$REPO" status --porcelain --untracked-files=no 2>/dev/null | head -n 1)" ]; then
  warn "el árbol tiene cambios sin commit: la release se llamará $RELEASE_ID aunque no sea exactamente ese commit."
fi

check_prerequisites
report_missing
check_destination

# El candado se toma ANTES de compilar: dos corridas contra el mismo destino no compilan
# ni conmutan a la vez.
if [ "$DRY_RUN" -eq 0 ]; then
  if [ ! -d "$SHARE" ]; then mkdir -p -m 700 -- "$SHARE"; fi
  mkdir -p -- "$BIN" "$SHARE_BIN" "$RELEASES" "$NOTIFYD_DIR" "$UNIT_DIR"
  exec 8>>"$LOCK_FILE"
  flock -n 8 || die "otra corrida de install.sh tiene el candado ($LOCK_FILE); espera a que termine. No se cambió nada."
  clean_stale_tmp
fi

if [ "$SKIP_BUILD" -eq 1 ]; then
  say "Compilación omitida (--skip-build); artefactos de: ${ARTIFACTS:-$TARGET_DIR y mobile/build}"
  if [ -z "$ARTIFACTS" ]; then
    warn "--skip-build instala lo último que haya en el directorio de compilación compartido; no puedo comprobar que salió del commit $RELEASE_ID."
  fi
else
  if [ -e "$DST_RELEASE" ] || [ -e "$DST_FLUTTER" ] || [ -e "$DST_NOTIFYD" ]; then
    warn "la release $RELEASE_ID ya existe en el destino: si lo compilado difiere, se abortará sin cambios (usa --release-id para otro nombre)."
  fi
  build_all
fi

if [ "$DRY_RUN" -eq 1 ] && [ "$SKIP_BUILD" -eq 0 ]; then
  # Aún no hay artefactos de esta compilación que comparar.
  ST_RELEASE=pending; ST_FLUTTER=pending; ST_NOTIFYD=pending
else
  check_artifacts
  # El destino pudo cambiar a mano durante la compilación: se vuelve a mirar.
  check_destination
  check_existing_release
fi

say "Release:"
stage_piece "$ST_RELEASE" "$DST_RELEASE$([ "$HAVE_WEB" -eq 0 ] || printf ' (comandos + web/)')" stage_release
stage_piece "$ST_FLUTTER" "$DST_FLUTTER" stage_flutter
stage_piece "$ST_NOTIFYD" "$DST_NOTIFYD" stage_notifyd

say "Unidades systemd de usuario ($UNIT_DIR):"
install_units

if [ "$STAGED" -eq 1 ]; then
  # Que la release esté en disco antes de apuntar a ella (corte de luz a media conmutación).
  sync -f -- "$RELEASES" "$NOTIFYD_DIR" 2>/dev/null || sync 2>/dev/null || true
fi

say "Enlaces:"
switch_links

say ""
if [ "$DRY_RUN" -eq 1 ]; then
  say "Plan completo. No se escribió nada."
  exit 0
fi
if [ "$LINKS_CHANGED" -eq 0 ]; then
  say "La release $RELEASE_ID ya estaba activa: no se cambió ningún enlace."
else
  say "Release $RELEASE_ID activa. Las anteriores siguen en $RELEASES."
fi
say "  current  -> $(readlink -- "$RELEASES/current")"
if [ -L "$RELEASES/previous" ]; then say "  previous -> $(readlink -- "$RELEASES/previous")"; fi

if [ "$SANDBOX" -eq 1 ]; then
  say "Instalación de pruebas bajo --prefix: no hay servicios que reiniciar."
  exit 0
fi

ENABLE_UNITS=()
for unit in "${UNIT_NAMES[@]}"; do
  if [ -s "$UNIT_DIR/$unit" ]; then ENABLE_UNITS+=("$unit"); fi
done
say ""
say "Este script no reinicia nada. Los procesos en marcha siguen con la release anterior"
say "hasta que corras, cuando te convenga:"
say "  systemctl --user daemon-reload"
if [ "${#ENABLE_UNITS[@]}" -gt 0 ]; then
  say "  systemctl --user enable --now ${ENABLE_UNITS[*]}   # no reinicia lo que ya corre"
fi
say "  systemctl --user restart cc-dash.service cc-notifyd.service comandos-broker-v2.service"
say "    (reiniciar comandos-broker-v2 corta las conexiones MCP de las sesiones abiertas)"
say "  App de escritorio: ciérrala y vuelve a abrirla (cc-app)."
say "No reinicies tmux.service ni el servidor tmux: ahí viven las sesiones."
if [ "${#UNITS_REPLACED[@]}" -gt 0 ]; then
  say "Unidades reemplazadas: ${UNITS_REPLACED[*]}. Sus drop-ins (<unidad>.d/) siguen aplicando."
fi
if [ ! -d "$ROOT/.claude/hooks/dash" ]; then
  say "Instalación nueva: \`comandos dash\` sirve el tablero desde ~/.claude/hooks/dash o desde"
  say "COMANDOS_DASH_DIR (por ejemplo $REPO/dash); este script no crea ese directorio."
fi
case ":${PATH:-}:" in
  *":$BIN:"*) ;;
  *) say "Añade $BIN a tu PATH." ;;
esac
