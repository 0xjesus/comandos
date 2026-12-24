#!/usr/bin/env bash
# Ejercita install.sh sin compilar nada y sin tocar el HOME real: todo corre con
# --prefix (o --dry-run) sobre artefactos falsos en un directorio temporal, y la
# compilación se prueba en una copia del script con un runner y un flutter de mentira.
# Uso: bash tests/test_install_sh.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL="$ROOT/install.sh"
TMP="$(mktemp -d)"
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
export HOME="$TMP/home-que-no-debe-usarse"
unset COMANDOS_INSTALL_TEST_FAIL_AFTER

fail() { echo "FALLO: $*" >&2; exit 1; }
fake_elf() { # $1=ruta $2=contenido
  mkdir -p "$(dirname "$1")"
  { printf '\177ELF'; printf '%s\n' "$2"; } > "$1"
  chmod 755 "$1"
}
make_artifacts() { # $1=dir $2=marca de contenido $3=con web (1/0)
  fake_elf "$1/comandos" "comandos $2"
  fake_elf "$1/comandos-notifyd" "notifyd $2"
  fake_elf "$1/bundle/comandos_desktop" "app $2"
  mkdir -p "$1/bundle/lib" "$1/bundle/data/flutter_assets"
  echo "libapp $2" > "$1/bundle/lib/libapp.so"
  if [ "$3" = 1 ]; then
    mkdir -p "$1/web/abc123"
    echo "{\"marca\": \"$2\"}" > "$1/web/manifest.json"
    echo "wasm $2" > "$1/web/abc123/comandos_web_bg.wasm"
  fi
}
# Foto del árbol: nombre, tipo, destino del enlace y fecha de modificación.
snapshot() { (cd "$1" && find . -printf '%p|%y|%l|%T+\n' | sort); }
link_of() { readlink -- "$1"; }
expect_fail() { # $1=código esperado, resto=comando; deja la salida en $OUT
  local want="$1" got=0
  shift
  OUT="$("$@" 2>&1)" || got=$?
  [ "$got" = "$want" ] || fail "se esperaba código $want y salió $got: $* :: $OUT"
}

A1="$TMP/artefactos uno"   # con espacio a propósito
A2="$TMP/artefactos-dos"
make_artifacts "$A1" uno 1
make_artifacts "$A2" dos 1
P="$TMP/prefijo con espacios"
REL="$P/.local/share/comandos/releases"
BIN="$P/.local/bin"
UNITS="$P/.config/systemd/user"
run() { bash "$INSTALL" --skip-build --prefix "$P" "$@"; }

# 1. Ayuda, banderas inválidas y --dry-run sin escrituras.
bash "$INSTALL" --help | grep -q 'flutter build apk' || fail "--help no documenta el APK"
bash "$INSTALL" --help | grep -q 'macOS y Windows' || fail "--help no dice qué plataformas no se soportan"
expect_fail 2 bash "$INSTALL" --no-existe
expect_fail 2 bash "$INSTALL" --prefix
expect_fail 2 bash "$INSTALL" --dry-run --prefix "$P" --artifacts "$A1" --release-id current
expect_fail 2 bash "$INSTALL" --dry-run --prefix "$P" --artifacts "$A1" --release-id 'a/b'
expect_fail 2 bash "$INSTALL" --dry-run --artifacts "$A1" '--prefix=~/x'
expect_fail 2 bash "$INSTALL" --dry-run --artifacts "$A1" '--prefix=-n'
run --dry-run --artifacts "$A1" --release-id r1 >/dev/null
[ ! -e "$P" ] || fail "--dry-run creó $P"

# 2. Primera instalación: release, enlaces, unidades.
run --artifacts "$A1" --release-id r1 >/dev/null
[ "$(link_of "$REL/current")" = r1 ] || fail "current no apunta a r1"
[ ! -e "$REL/previous" ] && [ ! -L "$REL/previous" ] || fail "previous no debía existir en la primera instalación"
[ "$(link_of "$P/.local/share/comandos/bin/comandos")" = ../releases/r1/comandos ] || fail "bin/comandos"
[ "$(link_of "$BIN/comandos")" = "$REL/r1/comandos" ] || fail "~/.local/bin/comandos"
[ "$(link_of "$BIN/cc-dash")" = "$P/.local/share/comandos/bin/comandos" ] || fail "cc-dash"
[ "$(link_of "$BIN/cc-app")" = "$REL/r1-flutter/bundle/comandos_desktop" ] || fail "cc-app"
[ "$(link_of "$BIN/cc-notifyd")" = "$P/.local/share/comandos/notifyd/comandos-notifyd-r1" ] || fail "cc-notifyd"
for l in comandos cc-dash cc-app comandos-notifyd cc-notifyd; do
  [ -x "$BIN/$l" ] || fail "$BIN/$l no resuelve a un ejecutable"
done
cmp -s "$A1/comandos" "$BIN/cc-dash" || fail "cc-dash no es el binario instalado"
[ -f "$REL/r1/web/manifest.json" ] || fail "la release no trae web/"
for u in tmux.service cc-dash.service cc-notifyd.service comandos-broker-v2.service; do
  cmp -s "$ROOT/systemd/$u" "$UNITS/$u" || fail "unidad $u no copiada"
done
[ "$(ls "$BIN" | wc -l)" = 5 ] || fail "~/.local/bin debe tener solo los 5 enlaces gestionados: $(ls "$BIN")"
! find "$P" -lname "*$ROOT/bin/*" | grep -q . || fail "se enlazó algo de bin/ del repo"

# 3. Segunda corrida idéntica: ni un cambio, ni una fecha.
snapshot "$P" > "$TMP/antes"
run --artifacts "$A1" --release-id r1 >/dev/null
snapshot "$P" > "$TMP/despues"
cmp -s "$TMP/antes" "$TMP/despues" || fail "la segunda corrida cambió el árbol: $(diff "$TMP/antes" "$TMP/despues" | head -5)"

# 4. Mismo id con otro contenido: se niega y no cambia nada.
expect_fail 1 run --artifacts "$A2" --release-id r1
grep -q 'ya existe con OTRO contenido' <<<"$OUT" || fail "mensaje de conflicto: $OUT"
snapshot "$P" > "$TMP/despues"
cmp -s "$TMP/antes" "$TMP/despues" || fail "el conflicto de release dejó cambios"

# 5. Unidades: una existente se conserva; --units la reemplaza y guarda CADA versión
#    anterior; la enmascarada (-> /dev/null o vacía) se respeta.
echo "# mía" > "$UNITS/cc-dash.service"
rm "$UNITS/tmux.service"; ln -s /dev/null "$UNITS/tmux.service"
: > "$UNITS/cc-notifyd.service"
run --artifacts "$A1" --release-id r1 >/dev/null
[ "$(cat "$UNITS/cc-dash.service")" = "# mía" ] || fail "se pisó una unidad sin --units"
run --artifacts "$A1" --release-id r1 --units >/dev/null
cmp -s "$ROOT/systemd/cc-dash.service" "$UNITS/cc-dash.service" || fail "--units no reemplazó cc-dash.service"
echo "# mía, segunda edición" > "$UNITS/cc-dash.service"
run --artifacts "$A1" --release-id r1 --units >/dev/null
cat "$UNITS"/cc-dash.service.bak-* > "$TMP/copias"
grep -qx '# mía' "$TMP/copias" && grep -qx '# mía, segunda edición' "$TMP/copias" \
  || fail "--units perdió una versión anterior de la unidad: $(ls "$UNITS")"
[ "$(link_of "$UNITS/tmux.service")" = /dev/null ] || fail "--units desenmascaró tmux.service"
[ ! -s "$UNITS/cc-notifyd.service" ] || fail "--units desenmascaró una unidad vacía"

# 6. Release nueva: previous pasa a la anterior y no se borra nada.
run --artifacts "$A2" --release-id r2 >/dev/null
[ "$(link_of "$REL/current")" = r2 ] && [ "$(link_of "$REL/previous")" = r1 ] || fail "current/previous tras r2"
[ -x "$REL/r1/comandos" ] && [ -d "$REL/r1-flutter/bundle" ] || fail "se borró la release anterior"
[ -f "$P/.local/share/comandos/notifyd/comandos-notifyd-r1" ] || fail "se borró el notifyd anterior"
cmp -s "$A2/comandos" "$BIN/comandos" || fail "comandos no apunta a r2"

# 7. Fallo a media conmutación: los enlaces vuelven a r2 y no quedan temporales.
make_artifacts "$TMP/a3" tres 1
snapshot "$P/.local/bin" > "$TMP/bin-antes"
for n in 1 3 7; do
  expect_fail 1 env COMANDOS_INSTALL_TEST_FAIL_AFTER="$n" bash "$INSTALL" --skip-build --prefix "$P" --artifacts "$TMP/a3" --release-id r3
  grep -q 'Enlaces restaurados' <<<"$OUT" || fail "no avisó de la restauración (n=$n): $OUT"
  [ "$(link_of "$REL/current")" = r2 ] && [ "$(link_of "$REL/previous")" = r1 ] || fail "current/previous no restaurados (n=$n)"
  [ "$(link_of "$P/.local/share/comandos/bin/comandos")" = ../releases/r2/comandos ] || fail "bin/comandos no restaurado (n=$n)"
  [ "$(link_of "$BIN/cc-app")" = "$REL/r2-flutter/bundle/comandos_desktop" ] || fail "cc-app no restaurado (n=$n)"
  ! find "$P" -name '.install-sh-tmp.*' | grep -q . || fail "quedaron temporales (n=$n)"
done
[ -x "$REL/r3/comandos" ] || fail "la release r3 copiada debía conservarse para el reintento"
# Con stderr roto (terminal cerrada, log en disco lleno) la restauración también se completa.
if [ -c /dev/full ]; then
  got=0
  COMANDOS_INSTALL_TEST_FAIL_AFTER=3 bash "$INSTALL" --skip-build --prefix "$P" --artifacts "$TMP/a3" --release-id r3 >/dev/null 2>/dev/full || got=$?
  [ "$got" = 1 ] || fail "stderr roto: código $got"
  [ "$(link_of "$P/.local/share/comandos/bin/comandos")" = ../releases/r2/comandos ] \
    && [ "$(link_of "$BIN/comandos")" = "$REL/r2/comandos" ] && [ "$(link_of "$REL/current")" = r2 ] \
    || fail "con stderr roto la instalación quedó mezclada"
  ! find "$P" -name '.install-sh-tmp.*' | grep -q . || fail "con stderr roto quedaron temporales"
fi
# Con stdout cerrado a media corrida (| head) la instalación termina entera, no a medias.
bash "$INSTALL" --skip-build --prefix "$P" --artifacts "$TMP/a3" --release-id r3 | head -n 1 >/dev/null
[ "$(link_of "$REL/current")" = r3 ] && [ "$(link_of "$BIN/cc-app")" = "$REL/r3-flutter/bundle/comandos_desktop" ] \
  || fail "stdout cerrado dejó la conmutación a medias"
# El reintento reutiliza r3 y no cambia nada más.
run --artifacts "$TMP/a3" --release-id r3 >/dev/null
[ "$(link_of "$REL/current")" = r3 ] && [ "$(link_of "$REL/previous")" = r2 ] || fail "reintento tras fallo"

# 8. `current` roto: se reemplaza y previous no se toca. Restos de una corrida muerta se limpian.
ln -sfn no-existe "$REL/current"
mkdir "$REL/.install-sh-tmp.999.vieja"; ln -s x "$BIN/.install-sh-tmp.999.comandos"
make_artifacts "$TMP/a4" cuatro 0
OUT="$(run --artifacts "$TMP/a4" --release-id r4 2>&1)"
grep -q 'releases/current está roto' <<<"$OUT" || fail "no avisó de current roto: $OUT"
grep -q 'sin bundle web' <<<"$OUT" || fail "no avisó de que falta web/"
[ "$(link_of "$REL/current")" = r4 ] && [ "$(link_of "$REL/previous")" = r2 ] || fail "current roto: previous cambió"
[ ! -e "$REL/r4/web" ] || fail "r4 no debía traer web/"
! find "$P" -name '.install-sh-tmp.*' | grep -q . || fail "no limpió temporales viejos"

# 9. Un archivo real donde va un enlace: se niega antes de cambiar nada.
rm "$BIN/comandos"; echo "no soy un enlace" > "$BIN/comandos"
snapshot "$P" > "$TMP/antes"
expect_fail 1 run --artifacts "$A1" --release-id r5
grep -q 'no es un enlace simbólico' <<<"$OUT" || fail "mensaje de archivo real: $OUT"
snapshot "$P" > "$TMP/despues"
cmp -s "$TMP/antes" "$TMP/despues" || fail "el rechazo por archivo real dejó cambios"
rm "$BIN/comandos"; ln -s "$REL/r4/comandos" "$BIN/comandos"

# 10. Destino sin permiso de escritura y artefactos incompletos: fallan sin cambios.
chmod a-w "$BIN"
expect_fail 1 run --artifacts "$A1" --release-id r5
grep -q 'sin permiso de escritura' <<<"$OUT" || fail "mensaje de permisos: $OUT"
chmod u+w "$BIN"
[ ! -e "$REL/r5" ] || fail "se copió una release aunque el destino no era escribible"
mkdir "$TMP/vacio"
expect_fail 1 run --artifacts "$TMP/vacio" --release-id r5
grep -q 'faltan artefactos' <<<"$OUT" || fail "mensaje de artefactos: $OUT"
make_artifacts "$TMP/a6" seis 1; echo "no soy ELF" > "$TMP/a6/comandos"
expect_fail 1 run --artifacts "$TMP/a6" --release-id r5
[ ! -e "$REL/r5" ] || fail "se instaló un binario que no es ELF"
# bundle/ como enlace: se copia el contenido, no el enlace. Enlaces dentro: se rechazan.
make_artifacts "$TMP/a7real" siete 1
mkdir "$TMP/a7"; cp "$TMP/a7real/comandos" "$TMP/a7real/comandos-notifyd" "$TMP/a7/"
ln -s ../a7real/bundle "$TMP/a7/bundle"; ln -s ../a7real/web "$TMP/a7/web"
run --artifacts "$TMP/a7" --release-id r7 >/dev/null
[ ! -L "$REL/r7-flutter/bundle" ] && [ -x "$REL/r7-flutter/bundle/comandos_desktop" ] || fail "bundle enlazado: no se copió el contenido"
[ ! -L "$REL/r7/web" ] && [ -f "$REL/r7/web/manifest.json" ] || fail "web enlazado: no se copió el contenido"
ln -s /etc/hostname "$TMP/a7real/bundle/data/enlace"
expect_fail 1 run --artifacts "$TMP/a7" --release-id r8
grep -q 'contiene enlaces simbólicos' <<<"$OUT" || fail "no rechazó enlaces dentro del bundle: $OUT"
# --prefix "$HOME" es una instalación real: imprime los pasos de reinicio y no la trata de prueba.
mkdir "$TMP/casa"
OUT="$(HOME="$TMP/casa" bash "$INSTALL" --skip-build --prefix "$TMP/casa" --artifacts "$A1" --release-id h1 2>&1)"
grep -q 'systemctl --user daemon-reload' <<<"$OUT" && ! grep -q 'prefix: pruebas' <<<"$OUT" \
  || fail "--prefix \$HOME debía tratarse como instalación real: $OUT"
grep -q 'enable --now tmux.service cc-dash.service cc-notifyd.service comandos-broker-v2.service' <<<"$OUT" \
  || fail "no imprimió cómo activar las unidades: $OUT"

# 11. Compilación con runner, cargo y flutter de mentira, en una copia del script.
command -v git >/dev/null || { echo "ok (sin git: se omite la prueba de compilación)"; exit 0; }
FR="$TMP/repo falso"; FB="$TMP/fakebin"; P2="$TMP/prefijo2"
mkdir -p "$FR/scripts" "$FR/mobile" "$FR/systemd" "$FR/xtask/src" "$FB" "$TMP/sysroot/lib/rustlib/wasm32-unknown-unknown"
cp "$INSTALL" "$FR/install.sh"
cp "$ROOT"/systemd/{tmux,cc-dash,cc-notifyd,comandos-broker-v2}.service "$FR/systemd/"
printf '[workspace.package]\nrust-version = "1.96"\n' > "$FR/Cargo.toml"
printf 'name: x\nenvironment:\n  sdk: ^3.10.3\n' > "$FR/mobile/pubspec.yaml"
printf 'pub const WASM_BINDGEN_VERSION: &str = "0.2.129";\npub const WASM_OPT_VERSION: &str = "116";\n' > "$FR/xtask/src/web_build.rs"
git -C "$FR" init -q
# Runner de mentira: mismo contrato que scripts/rust-build-cache (exporta CARGO_TARGET_DIR,
# ejecuta el comando, 75 = presupuesto rechazado antes o después).
cat > "$FR/scripts/rust-build-cache" <<'EOF'
#!/usr/bin/env bash
set -eu
here="$(cd "$(dirname "$0")/.." && pwd -P)"
[ "$1" = -- ] || exit 64
shift
[ -z "${STUB_RUNNER_REFUSE:-}" ] || { echo "Build cache admission refused: stub" >&2; exit 75; }
export CARGO_TARGET_DIR="$here/.build/target-integration-acp" STUB_LOG_DIR="$here"
echo "turno" >> "$here/runner.log"
status=0
"$@" || status=$?
[ "$status" -eq 0 ] || exit "$status"
[ -z "${STUB_RUNNER_REFUSE_AFTER:-}" ] || { echo "Build cache admission refused: stub (after)" >&2; exit 75; }
EOF
chmod +x "$FR/scripts/rust-build-cache"
for t in cc c++ make python3 tmux pkg-config clang++ cmake ninja; do
  printf '#!/bin/sh\nexit 0\n' > "$FB/$t"
done
printf '#!/bin/sh\necho "wasm-bindgen 0.2.129"\n' > "$FB/wasm-bindgen"
printf '#!/bin/sh\necho "wasm-opt version 116 (version_116)"\n' > "$FB/wasm-opt"
cat > "$FB/cargo" <<'EOF'
#!/bin/sh
echo "$*" >> "$STUB_LOG_DIR/cargo.log"
[ -z "${STUB_CARGO_FAIL:-}" ] || exit 101
mkdir -p "$CARGO_TARGET_DIR/release" "$CARGO_TARGET_DIR/web"
case "$*" in
  *web-build*) echo '{}' > "$CARGO_TARGET_DIR/web/manifest.json" ;;
  *) for b in comandos comandos-notifyd; do { printf '\177ELF'; echo "$b"; } > "$CARGO_TARGET_DIR/release/$b"; chmod 755 "$CARGO_TARGET_DIR/release/$b"; done ;;
esac
EOF
cat > "$FB/rustc" <<EOF
#!/bin/sh
[ -z "\${STUB_RUSTC_FAIL:-}" ] || exit 1
case "\$*" in *sysroot*) echo "$TMP/sysroot" ;; *) echo "rustc 1.96.0 (stub)" ;; esac
EOF
cat > "$FB/flutter" <<'EOF'
#!/bin/sh
[ "$*" = "build linux --release" ] || exit 9
case "$(uname -m)" in x86_64) a=x64 ;; *) a=arm64 ;; esac
b="build/linux/$a/release/bundle"; mkdir -p "$b/lib" "$b/data"
{ printf '\177ELF'; echo app; } > "$b/comandos_desktop"; chmod 755 "$b/comandos_desktop"; echo so > "$b/lib/libapp.so"
EOF
chmod +x "$FB"/*
build() { PATH="$FB:$PATH" bash "$FR/install.sh" --prefix "$P2" --release-id b1 "$@"; }
no_tmp_left() { ! find "${TMPDIR:-/tmp}" -maxdepth 1 -name '.install-sh-tmp.*' -newer "$FR/install.sh" 2>/dev/null | grep -q .; }

# Sin commits y sin --release-id: lo pide en vez de inventar un nombre.
expect_fail 1 env PATH="$FB:$PATH" bash "$FR/install.sh" --prefix "$P2" --dry-run
grep -q 'Pasa --release-id' <<<"$OUT" || fail "sin commit debía pedir --release-id: $OUT"
# rustup sin toolchain y wasm-bindgen de otra versión: lo dice, no muere en silencio.
expect_fail 1 env STUB_RUSTC_FAIL=1 PATH="$FB:$PATH" bash "$FR/install.sh" --prefix "$P2" --release-id b1 --dry-run
grep -q 'rustc que funcione' <<<"$OUT" || fail "rustc roto: $OUT"
printf '#!/bin/sh\necho "wasm-bindgen 0.2.100"\n' > "$FB/wasm-bindgen"
expect_fail 1 build --dry-run
grep -q 'wasm-bindgen 0.2.129 exacto (hay: wasm-bindgen 0.2.100)' <<<"$OUT" || fail "versión de wasm-bindgen: $OUT"
printf '#!/bin/sh\necho "wasm-bindgen 0.2.129"\n' > "$FB/wasm-bindgen"
# Presupuesto del runner rechazado antes de compilar: código 75 y nada instalado.
expect_fail 75 env STUB_RUNNER_REFUSE=1 PATH="$FB:$PATH" bash "$FR/install.sh" --prefix "$P2" --release-id b1
grep -q 'presupuesto de caché' <<<"$OUT" || fail "mensaje de presupuesto: $OUT"
[ ! -e "$P2/.local/share/comandos/releases/b1" ] && [ ! -e "$P2/.local/bin/comandos" ] || fail "el rechazo del runner dejó una instalación"
# Cargo falla: nada instalado, sin temporales.
expect_fail 1 env STUB_CARGO_FAIL=1 PATH="$FB:$PATH" bash "$FR/install.sh" --prefix "$P2" --release-id b1
[ ! -e "$P2/.local/share/comandos/releases/b1" ] || fail "instaló aunque cargo falló"
no_tmp_left || fail "quedó el directorio temporal de compilación"
# --dry-run no llama al runner ni a flutter.
rm -f "$FR/runner.log" "$FR/cargo.log"
build --dry-run >/dev/null
[ ! -e "$FR/runner.log" ] && [ ! -e "$FR/mobile/build" ] || fail "--dry-run compiló o escribió en el repo"
# Compilación completa: Rust y web en UN solo turno del runner, flutter aparte, e instala.
build >/dev/null
[ "$(wc -l < "$FR/runner.log")" = 1 ] || fail "el runner debía invocarse una sola vez: $(cat "$FR/runner.log")"
grep -qx 'build --release --locked -p comandos-cli -p comandos-notifyd' "$FR/cargo.log" || fail "comando de cargo: $(cat "$FR/cargo.log")"
grep -qx 'run --locked -q -p xtask -- web-build' "$FR/cargo.log" || fail "comando de web-build"
[ "$(link_of "$P2/.local/share/comandos/releases/current")" = b1 ] || fail "la compilación no terminó instalada"
[ -f "$P2/.local/share/comandos/releases/b1/web/manifest.json" ] || fail "la release compilada no trae web/"
[ -x "$P2/.local/bin/cc-app" ] || fail "cc-app tras compilar"
no_tmp_left || fail "quedó el directorio temporal de compilación"
# Rechazo de presupuesto DESPUÉS de compilar: avisa e instala lo ya compilado.
OUT="$(STUB_RUNNER_REFUSE_AFTER=1 PATH="$FB:$PATH" bash "$FR/install.sh" --prefix "$P2" --release-id b3 2>&1)" || fail "rechazo posterior: $OUT"
grep -q 'fuera de presupuesto tras compilar' <<<"$OUT" || fail "no avisó del rechazo posterior: $OUT"
[ "$(link_of "$P2/.local/share/comandos/releases/current")" = b3 ] || fail "rechazo posterior: no instaló"
# Falta flutter (solo se puede afirmar si no hay uno real en /usr/bin o /bin).
if [ ! -x /usr/bin/flutter ] && [ ! -x /bin/flutter ]; then
  rm "$FB/flutter"
  expect_fail 1 env PATH="$FB:/usr/bin:/bin" bash "$FR/install.sh" --prefix "$P2" --release-id b2
  grep -q 'flutter — SDK de Flutter' <<<"$OUT" || fail "no dijo que falta flutter: $OUT"
  [ ! -e "$P2/.local/share/comandos/releases/b2" ] || fail "instaló sin flutter"
fi

echo "ok"
