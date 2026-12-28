# ComandOS — Centro de comando local-first para agentes de programación con IA

Corre Claude Code, OpenAI Codex CLI, Gemini CLI, OpenCode, Grok Build y otros agentes de programación en paralelo, dentro de terminales tmux persistentes. ComandOS te dice cuál te necesita, te deja contestar desde una app de escritorio en Linux o desde un teléfono Android, administra sesiones SSH directas y vigila el uso de tus planes. Es local-first: un servidor en Rust en `127.0.0.1`, una app en Flutter y un servidor tmux en tu propia computadora, sin backend alojado de ComandOS, sin telemetría y sin proxy SSH.

[![licencia](https://img.shields.io/badge/licencia-MIT-2EE59D?style=flat-square)](./LICENSE)
[![GitHub Sponsors](https://img.shields.io/badge/sponsor-0xAI--Builders-f38ba8.svg?style=flat-square&logo=github-sponsors)](https://github.com/sponsors/0xAI-Builders)
[![Buy Me a Coffee](https://img.shields.io/badge/buy%20me%20a%20coffee-0xjesus-yellow.svg?style=flat-square&logo=buymeacoffee)](https://buymeacoffee.com/0xjesus)

**[Read it in English →](./README.md)**

## Capturas

Todavía no hay capturas de la interfaz actual. La imagen que abría este README mostraba la app GTK anterior, que ya no se ejecuta, así que se quitó de esta página en lugar de presentarla como la app de hoy.

## Por qué

Cuando corres muchos agentes de programación a la vez, el problema no son las terminales. Es **saber cuál te necesita y volver a él sin fricción**. ComandOS convierte Claude Code, Codex CLI, Gemini CLI, OpenCode y las sesiones de shell normales en un flujo por eventos: el sistema te avisa quién está esperando, te muestra la pregunta con sus opciones reales, contestas con una tecla o una línea y sigues.

## Qué incluye

**Sesiones y terminales**

- Una sesión de tmux por proyecto, en pestañas de una sola fila, con splits a la derecha o hacia abajo desde un mismo botón segmentado.
- Una terminal nativa en la app de escritorio (`xterm` de Dart sobre un PTY, 8,000 líneas de historial) con enlaces clicables.
- Cambio rápido de sesión con **Ctrl+K**, asistente de sesión nueva con **Ctrl+T** (agente, cuenta, modelo, carpeta) y snippets reutilizables con **Ctrl+Shift+K**.
- Una barra lateral con vista previa e insignias por sesión, y nueve temas.
- Se mantienen en memoria 4 superficies vivas como máximo; se libera la menos reciente.

**Vista de chat**

- Cada sesión se puede leer como chat en vez de terminal: Markdown renderizado, paginación suave al hacer scroll, reproducción en línea de imágenes, audio y video dentro del chat, rutas y enlaces clicables dentro de backticks, y «Leer» para escuchar una respuesta en voz alta.
- El compositor autocompleta `/` con un catálogo real (`GET /commands/slash`): los comandos del agente más tus propias skills y comandos. Un comando de barra que enviaste aparece como pill en el historial.

**Saber quién te necesita**

- AskCard: una pregunta en espera aparece con sus opciones reales como botones. La detección pasa por cuatro niveles y se detiene en el primero que ve algo; cada fallo de los dos primeros niveles se guarda en disco para poder corregirlo.
- Popups accionables (`comandos-notifyd`): el texto con Markdown renderizado, botones de opción, respuesta en línea y Copiar. Se apilan 8 como máximo.
- Avisos dentro de la app en el escritorio, un sonido y un aviso hablado con una voz local de Piper si `piper` está instalado.
- En Android: avisos en segundo plano, que tú activas, y notificaciones de conversación para Android Auto.

**Context Guard y handoff limpio**

- Una guarda plegable en cada panel avisa en 220,000, 350,000 y 420,000 tokens. Nunca bloquea un prompt.
- El «handoff limpio» escribe un documento corto de handoff, cierra el agente, limpia su árbol de procesos (`proc_tree`) y relanza un agente nuevo en el mismo panel con ese documento. El trabajo tiene 7 fases y sobrevive aunque se cierre el cliente.
- Una franja de progreso muestra la fase en la app de escritorio, en el teléfono y en el tablero web, con acciones de reintentar y forzar cuando una fase falla.

**Cuentas, uso y herramientas**

- Uso del plan por cuenta, y Reparto, una vista de cómo se reparte la cuota entre cuentas ([docs/reparto.md](docs/reparto.md), en español).
- Cambio de cuenta, modelo y esfuerzo por panel. Solo Claude Code permite cambiar la cuenta de una sesión en vivo.
- Un estante MCPs · Skills por panel ([docs/pane-extensions.md](docs/pane-extensions.md), en español) y un solo broker MCP compartido por todas las sesiones, para que las herramientas se busquen bajo demanda en vez de cargar cada catálogo en el contexto de cada agente.
- Un administrador de SSH sobre `~/.ssh/config`, y un lector de noticias de skills y servidores MCP, sin duplicados por URL.

**Voz**

- Dictado transcrito en tu propia computadora con Whisper. En el teléfono, «Enviar» sigue transcribiendo y envía en segundo plano aunque cambies de pestaña o de panel.
- «Leer» lee una respuesta en voz alta en el escritorio, la web y el teléfono.
- «Modo auto» en Android: una llamada manos libres con una sesión orquestadora que pide un «sí» antes de enviar cualquier cosa.

Hoy la interfaz está solo en español.

## Cómo está hecho

ComandOS es un conjunto de procesos locales. La implementación anterior en Python + GTK/WebKit ya no se ejecuta; parte de ella sigue en el repositorio solo como referencia de las pruebas de paridad.

| Proceso | Rol | Código | Escucha en |
|---|---|---|---|
| `comandos dash` (unidad `cc-dash.service`) | Servidor en Rust: lee las sesiones de tus agentes desde tmux y sus transcripts, y sirve la API, el tablero web y la terminal en `/term/` | `crates/comandos-server`, al que se entra por `crates/comandos-cli` | `127.0.0.1:4777` |
| `comandos_desktop` (enlace `cc-app`) | App de escritorio 100% Flutter/GPU para Linux (cero WebView/Electron); terminal nativa `xterm` en Dart e indicador de versión en vivo (`GET /app/version`) | `mobile/` | nada; es un cliente |
| APK de Android | El mismo código Flutter compilado para Android (`--split-per-abi`, `24.9 MiB` arm64); Ajustes, QR Remoto, Servidores y Noticias son 100% Flutter nativo | `mobile/` | nada; llega al servidor por Tailscale Serve |
| `comandos-notifyd` | Daemon en Rust que pinta los popups. Sus ventanas siguen siendo widgets de GTK 3: es la única interfaz que todavía se escribe contra GTK (el runner de Flutter para Linux también enlaza GTK 3) | `crates/comandos-notifyd` | `127.0.0.1:4778` |
| `comandos ext broker` | Broker MCP compartido por todas las sesiones | `crates/comandos-extensions` | socket Unix `broker-v2.sock` |
| `comandos-voice-gpu` | Pasarela local de voz bajo demanda (`50 MiB` PSS, `0 MiB` VRAM en reposo): levanta un worker CUDA Whisper/Kokoro al pedir voz y lo apaga tras 15 min sin uso | `scripts/comandos-voice-gpu.py` | `127.0.0.1:4782` |
| Tablero web y terminal WASM | Se conservan y los sirve el servidor; el APK abre su terminal en `/term/` | `crates/comandos-web*`, `crates/comandos-term-web` | por el puerto 4777 |
| Servidor tmux | Guarda todas las sesiones y sobrevive a todo lo anterior (`GLIBC_TUNABLES` + `history-limit 15000` evitan inflación de arenas de malloc de varios GB) | `systemd/tmux.service`, `config/tmux.conf` | socket Unix |

Los nombres de comando `cc-*` son alias del único binario `comandos`, que se resuelven por `argv[0]`.

## Por qué esta tecnología

Cada pieza se eligió para sostener decenas de agentes de IA en vivo consumiendo una fracción de la RAM de un solo navegador:

| Capa | Tecnología | Por qué se eligió |
|---|---|---|
| **Plano de control y API** | Rust (`tokio`, SQLite, un solo binario) | Memoria baja y predecible (`89 MiB` de PSS), sin pausas de recolector de basura ni intérpretes Python/Node por daemon. Consultas SQLite indexadas, cachés incrementales y cursores por offset de bytes mantienen las rutas calientes en `0.7–12.6 ms` (p50) con más de 60 sesiones. `unsafe` está prohibido en el workspace principal. |
| **UI de escritorio y Android** | Flutter puro / GPU (Dart, cero Electron, cero WebView) | Una sola base de código pinta escritorio Linux (`200 MiB` PSS) y Android (`24.9 MiB` APK arm64) directo en GPU con terminal nativa `xterm` en Dart, tope LRU de 4 superficies y respaldo `3×` de sondeo sin foco — evitando el peso de Chromium/WebKit (`6–7×` más ligero que Chrome o Brave). |
| **Persistencia de sesiones** | `tmux` + `GLIBC_TUNABLES` | Los CLI de agentes viven dentro de `tmux`, así que sobreviven a reinicios, cierres o actualizaciones de la UI. Limitar arenas de `glibc malloc` (sin exportarlo a shells hijos) junto con `scripts/comandos-clean-restart` mantiene 61 sesiones en `18 MiB` de PSS en lugar de gigabytes de fragmentación. |
| **Estado local e historial** | SQLite local + transcripts incrementales | Cero base de datos en la nube y cero latencia externa. Los índices de lectura y cursores por offset evitan releer cientos de megabytes de transcripts JSONL en cada sondeo. |
| **Voz local (STT / TTS)** | Pasarela CUDA bajo demanda (`comandos-voice-gpu`) | Mantiene Whisper y Kokoro/Edge en local sin secuestrar ~3 GiB de VRAM todo el día: el worker CUDA arranca al pedir voz y se descarga tras 15 minutos sin uso (`0 MiB` de VRAM en reposo). |
| **Acceso remoto** | Tailscale Serve (nunca Funnel) | Acceso cifrado punto a punto desde Android dentro de tu propia tailnet, sin abrir puertos públicos ni pasar por un proxy externo. |

## Requisitos

- Linux, x86_64 o aarch64, con servicios de usuario de systemd. La máquina de uso diario es una laptop x86_64 con Ubuntu 22.04 en X11 y tmux 3.2a; no se prueba en nada más.
- Paquetes del sistema (Debian/Ubuntu): `sudo apt install tmux git build-essential pkg-config libgtk-3-dev clang cmake ninja-build python3`. La guía de Flutter para Linux pide además `liblzma-dev` y `libstdc++-12-dev`.
- Rust 1.96 o más nuevo (se instala con rustup), más `rustup target add wasm32-unknown-unknown`, `cargo install --locked wasm-bindgen-cli --version =0.2.129` y `cargo install --locked wasm-opt --version =0.116.1`.
- El SDK de Flutter con Dart 3.10.3 o más nuevo.
- Para el teléfono: Tailscale en la computadora y en el teléfono y, si quieres, `qrencode` para ver el QR de emparejamiento en la terminal.
- Al menos un CLI de agente instalado y con sesión iniciada (consulta Agentes compatibles).

`cmake`, un compilador de C++ y libclang hacen falta porque el servidor compila whisper.cpp para el dictado. Las cabeceras de GTK 3 las piden `comandos-notifyd` y la compilación de Flutter para Linux.

## Instalar

```bash
git clone https://github.com/0xjesus/comandos.git
cd comandos
./install.sh --dry-run   # comprueba prerrequisitos e imprime el plan; no escribe nada
./install.sh
```

`install.sh` es el instalador del sistema Rust + Flutter para Linux.

- **Qué hace.** Comprueba los prerrequisitos y lista exactamente lo que falta. Compila los binarios de Rust y el bundle web en un solo turno de la caché de compilación compartida, y después el bundle de Flutter para Linux. Los copia a una release nueva en `~/.local/share/comandos/releases/<commit>/` y `<commit>-flutter/`, copia las unidades de usuario `tmux`, `cc-dash`, `cc-notifyd` y `comandos-broker-v2` si faltan, y cambia de forma atómica `current`, `previous` y los enlaces `comandos`, `cc-dash`, `comandos-notifyd`, `cc-notifyd` y `cc-app` de `~/.local/bin`. Si el cambio falla a la mitad, restaura los enlaces anteriores.
- **Qué no hace.** No usa sudo ni instala paquetes del sistema. No reinicia servicios ni toca tmux: imprime los comandos `systemctl --user` para que los corras tú. No instala el APK. No registra hooks de agentes, no toca `~/.claude`, no crea el lanzador `.desktop` ni los demás alias `cc-*` (`comandos install --link NOMBRE` crea uno). Se niega a correr en macOS, en Windows y como root.
- **Banderas útiles.** `--dry-run` no escribe nada. `--prefix DIR` instala bajo `DIR` como si fuera `$HOME`, para probar. `--skip-build` instala artefactos que ya existen. `--units` reemplaza las unidades existentes por las del repositorio y guarda una copia `.bak-<fecha>`. `./install.sh --help` lista las demás.
- **Hasta dónde se probó.** Solo en sandbox: con `--dry-run`, y con `--skip-build --artifacts … --prefix …` hacia un directorio temporal, más su propio script de pruebas con herramientas de compilación falsas. Una compilación real desde el script, una instalación en un `$HOME` real, el arranque de los servicios y una instalación en una máquina limpia **no** se han probado.

Dos cosas que una máquina nueva necesita y que el script no deja listas:

- `comandos dash` sirve los archivos del tablero desde `~/.claude/hooks/dash` o desde `COMANDOS_DASH_DIR` (por ejemplo, la carpeta `dash/` de este repositorio). El script no crea ese directorio.
- La unidad `systemd/cc-dash.service` arranca `cc-dash 4777 --no-open`. La máquina del mantenedor agrega `--background front --web-native --term native --webterm-compat 4779,4780` en un drop-in de systemd que no está en este repositorio. Sin `--term native` el servidor no sirve la terminal en `/term/`.

## Primeros pasos

```bash
systemctl --user daemon-reload
systemctl --user enable --now tmux.service cc-dash.service cc-notifyd.service comandos-broker-v2.service
cc-app                           # la app de escritorio
comandos x mi-proyecto           # sesión de tmux para ~/codebase/mi-proyecto
comandos x -a codex mi-proyecto  # lo mismo, con otro agente
comandos agents setup            # conecta los CLI de agentes que tengas instalados
comandos doctor                  # diagnóstico
```

Usa las líneas exactas de `systemctl` que `install.sh` imprime al final. Nunca reinicies `tmux.service` ni el servidor tmux: ahí viven tus sesiones.

En la app, **Ctrl+T** abre una sesión nueva y **Ctrl+K** salta a cualquier sesión. Cuando un agente pregunta algo, la pregunta aparece como AskCard con sus opciones.

## Agentes compatibles

Capacidades tal como las declara `config/providers.json`.

| Agente | Cómo se conecta | Modelos | Esfuerzo | Cuentas | Reanudar |
|---|---|---|---|---|---|
| **Claude Code** | hook `comandos hook claude` | sí | sí | sí, también en una sesión en vivo | sí |
| **Codex CLI** | hooks de ciclo de vida más respaldo `notify` (`comandos agents setup`) | sí | sí | sí | sí |
| **Grok Build** | hooks (`comandos agents setup`) | sí | sí | sí | sí |
| **OpenCode** | plugin (`comandos agents setup`) | sí | no | no | no |
| **Gemini CLI** | hooks (`comandos agents setup`) | no | no | no | no |
| **Antigravity** (`agy`) | hooks (`comandos agents setup`) | sí | sí | no | sí |
| **Oh My Pi** (`omp`), **Muse Code** (`muse`) | se lanzan y se observan desde tmux; sin adaptador de hooks | sí | sí | no | sí |
| **ComandOS ACP** (`comandos acp`) | ComandOS como cliente ACP ([docs/acp.md](docs/acp.md), con partes desactualizadas) | sí | sí | no | sí |
| **Shell** | terminal normal | no | no | no | no |

`comandos agents` muestra qué está conectado y `comandos agents setup` conecta lo que está instalado. El hook de Claude Code es el alias `cc-notify.sh` del binario `comandos`; `install.sh` no lo crea ni lo registra en `~/.claude/settings.json`. El endpoint viejo `POST /event` y el chat del operador (`/operator`) están retirados y responden 410.

## Teléfono y tablet

Solo Android. No hay app para iOS.

1. **Compila el APK.** `cd mobile && flutter build apk --release`. El comando exacto de la versión final, con un APK por ABI, está en [mobile/README.md](mobile/README.md) (en español). El APK va firmado con la llave de depuración local y no está en ninguna tienda: cópialo al equipo o usa `adb install -r`.
2. **Enciende el acceso remoto.** Corre `comandos mobile on`, o abre «Remoto» en la app de escritorio. Esto publica el servidor en tu tailnet con Tailscale Serve y muestra un QR con un enlace como `https://<equipo>.<tailnet>.ts.net/?token=<TOKEN>`.
3. **Empareja.** En la app, escanea el QR o pega el enlace. Usa siempre el nombre `…ts.net`, nunca la IP de Tailscale: el servidor la rechaza.
4. `comandos mobile status` muestra el estado y `comandos mobile off` deja de publicarlo.

El teléfono recibe la lista de sesiones, el chat con AskCards, la voz, la franja de handoff y la terminal real, que es la terminal WASM que sirve tu computadora en `/term/`. La terminal recibe el token existente como capacidad de arranque por conexión, y el servidor lo valida antes de abrir tmux. El tablero web también se puede abrir desde un navegador en la misma dirección `…ts.net`.

## Benchmarks

Medido el **28-dic-2026** sobre el sistema en vivo (servidor/cli/broker `98d5815c613b`, app de escritorio `95566d02` · `v2.4.63 · b2113`; 28 CPU lógicas, carga media `4.59`, **61 sesiones tmux / 62 panes / 55 CLIs de agentes activos**). Tablas completas, captura cruda, glosario sencillo y salvedades: [docs/BENCHMARKS.es.md](docs/BENCHMARKS.es.md).

**1. Huella en vivo por proceso (28-dic-2026, 61 sesiones / 55 CLIs activos)**

| Proceso | RSS | PSS (RAM proporcional real) | Swap | VRAM en reposo | CPU (1 núcleo) | % del equipo (28 CPUs) |
|---|---|---|---|---|---|---|
| `comandos dash` (`cc-dash.service`, Rust) | 98 MiB | **89 MiB** | 0 kB | 0 MiB | 6.19% | 0.22% |
| `comandos_desktop` (`cc-app`, Flutter/GPU) | 277 MiB | **200 MiB** | 0 kB | 0 MiB | 4.40% | 0.16% |
| `comandos-notifyd` (Rust + GTK 3) | 39 MiB | **12 MiB** | 556 kB | 0 MiB | 0.00% | 0.00% |
| `comandos-broker-v2` (hub MCP Rust) | 16 MiB | **8 MiB** | 0 kB | 0 MiB | 0.00% | 0.00% |
| `comandos-voice-gpu` (pasarela bajo demanda) | 54 MiB | **50 MiB** | 0 kB | **0 MiB** | 0.20% | 0.01% |
| `tmux: server` (61 sesiones / 62 panes) | 21 MiB | **18 MiB** | 0 kB | 0 MiB | 3.66% | 0.13% |
| **Pila completa ComandOS + tmux** | **505 MiB** | **376 MiB** | **556 kB** | **0 MiB** | **14.45%** | **0.52%** |

**2. Antes → Después de optimizar (24-dic → 28-dic-2026) y frente al baseline Python/WebKit2**

| Métrica | Hoy (28-dic-2026) | Antes de optimizar (24-dic) | Baseline Python + WebKit2 | Mejora |
|---|---|---|---|---|
| Memoria del servidor (PSS) | **89 MiB** | 663 MiB | 688 MiB (4 h) | **7.5× más ligero** vs 24-dic (~7.7× vs Python) |
| App de escritorio (RSS / PSS) | **277 MiB / 200 MiB** (1 proc) | 265 MiB / 176 MiB | 1,161 MB (3 procs) | **~4.2× menos RSS** vs Python/WebKit2 |
| Servidor `tmux` (PSS + swap) | **18 MiB, 0 swap** (61 sesiones) | 4,949 MiB + 1,914 MiB swap | — | **~269× menos RSS/PSS** (fix de arenas malloc) |
| VRAM de voz GPU (en reposo) | **0 MiB** (descarga tras 15 min) | ~3,050 MiB fija | — | **100% de VRAM libre en reposo** |
| `GET /notifs/count` (p50) | **10.2 ms** (p95 14.7 ms) | 349.6 ms (regresión abierta) | 30 ms | **34× más rápido** vs 24-dic (~3× vs Python) |
| `GET /notices?limit=20` (p50) | **12.6 ms** (p95 15.4 ms) | 334.5 ms | 33 ms | **26× más rápido** vs 24-dic |
| `GET /usage/state` (p50) | **30.9 ms** (p95 767.0 ms) | 157.5 ms (máx 2,420.5 ms) | 144 ms (aislada) | **5.1× más rápido en p50** |
| `GET /state` (p50 / p95, 1.24 MB) | **0.7 ms / 2.0 ms** (caché) | 1.3 ms / 42.9 ms | 171 / 276 ms (aislada) | Respuesta en caché bajo el milisegundo |
| APK Android arm64 (`--split-per-abi`) | **24.9 MiB** (0% WebView) | 75.7 MB | no existe | **3× más pequeño** |

**3. Comparativa en la misma máquina contra apps cotidianas (en vivo, 28-dic-2026)**

| Aplicación (medida en vivo en el mismo equipo) | Procesos | RSS | PSS (RAM proporcional real) | Frente a ComandOS + tmux |
|---|---|---|---|---|
| **Pila completa ComandOS + `tmux` (61 sesiones, 55 CLIs)** | **6** | **505 MiB** | **376 MiB** | **1.0×** |
| Google Chrome (sesión abierta de usuario) | 32 | 5,331 MiB | 2,303 MiB | **6.1× más pesado** |
| Brave Browser (sesión abierta de usuario) | 25 | 5,007 MiB | 2,773 MiB | **7.4× más pesado** |

Glosario rápido: **PSS** es la cifra honesta y sumable de RAM (memoria privada + parte justa de bibliotecas compartidas); **RSS** cuenta completas las bibliotecas compartidas en cada proceso; **p50/p95** son la mediana y el percentil 95 de tiempo de respuesta.

Salvedades honestas:

- **`/usage/state` aún tiene una cola fría de `767 ms`** (`p95`) cuando vence el caché y consulta la base SQLite viva de consumos (bajó de `2,420.5 ms` de máximo el 24-dic).
- **Uptimes cortos tras el despliegue del 28-dic:** `cc-app` llevaba 7 min arriba y `tmux` 72 min tras el reinicio limpio; falta repetir la muestra tras 24 h (app) y 7 días (`tmux`) para confirmar estabilidad prolongada. Arranque a ventana visible, latencia de tecla a pantalla, FPS y batería en Android nunca se han medido.

## Guardas

El Context Guard avisa en 220,000, 350,000 y 420,000 tokens con una guardia plegada y no bloqueante en el panel, y ofrece un handoff limpio de 7 fases. No bloquea nunca: una sesión puede seguir creciendo más allá del último nivel.

| Área | Guarda | Valor exacto |
|---|---|---|
| Context Guard | Niveles de aviso, alto y crítico | 220,000 / 350,000 / 420,000 tokens; avisa y nunca bloquea |
| Context Guard | Documento de handoff limpio | Máximo 6,000 bytes, modo 0600; se conservan 100 archivos o 30 días |
| Context Guard | Handoff en vivo | 7 fases, un trabajo por panel, se niega con `409` si corre alguno de 21 programas ocupados |
| Context Guard | Limpieza de procesos (`proc_tree`) | `SIGTERM`, 2 s, `SIGKILL`, comprobación de hasta 1 s; solo pids exactos con el mismo inicio |
| Rendimiento | Superficies vivas en la app de escritorio | 4; se libera la menos reciente |
| Rendimiento | Límites del servidor | 256 conexiones, 64 WebSockets, 8 hilos de bloqueo, 2 lecturas de transcript a la vez |
| Rendimiento | Caché de compilación | 16 GiB asignados, 16 GiB libres, una compilación a la vez |
| Seguridad | Superficie de red | Solo `127.0.0.1:4777`; lista de Host, Origin igual a Host, token de 32 bytes; Tailscale Serve, nunca Funnel |
| Seguridad | Rust `unsafe` | Prohibido en el workspace; una excepción, la app de macOS (35 usos, todos en `ffi/`) |
| Operación | Popups | 8 como máximo; ninguno de `context_limit`, `info` o `done` mientras ComandOS tiene el foco |

Lista completa, con el lugar de cada valor en el código y los huecos conocidos: [docs/GUARDS.es.md](docs/GUARDS.es.md).

## Privacidad y red

ComandOS corre en tu computadora. Su estado vive en sesiones locales de tmux, en archivos JSON y de configuración dentro de `~/.claude/hooks/`, y en bases SQLite locales (`~/.claude/hooks/comandos-usage.sqlite`, `~/.local/share/comandos/comandos.sqlite3` y `~/.local/state/comandos/app-state.sqlite3`). Las releases y el modelo de voz están en `~/.local/share/comandos/`. No existe un backend alojado de ComandOS, una base de datos externa de ComandOS, un servicio de telemetría ni un proxy SSH de ComandOS.

Los hosts SSH se leen de `~/.ssh/config`, y el cliente OpenSSH instalado se conecta directamente desde tu computadora al servidor que elijas. ComandOS no sube tu configuración SSH ni tus llaves privadas a ningún lado. Si pides configurar el acceso sin contraseña, `ssh-copy-id` copia a ese servidor solo la llave pública que elegiste.

Qué sale a la red, y cuándo:

- Los CLI de agentes hablan con sus propios proveedores de IA, bajo los términos de cada uno.
- El monitoreo de uso consulta directamente el endpoint de uso del proveedor cuando existen las credenciales correspondientes.
- El acceso remoto por Tailscale Serve es opcional y se queda dentro de tu tailnet.
- «Leer» usa la voz en línea de Microsoft Edge mediante el comando `edge-tts`: el texto que se lee sale hacia Microsoft. Sin ese comando, el teléfono y el navegador usan su propia voz.
- El dictado corre en local con Whisper, pero su modelo (574,041,195 bytes) se descarga una sola vez de Hugging Face. El teléfono puede usar OpenAI para transcribir o para la voz solo si lo activas y pones tu propia llave.
- El lector de noticias descarga feeds públicos.
- `comandos doctor --fix` puede descargar una voz opcional de Piper cuando le pides reparar la voz.
- ComandOS ya no incluye un bot de Telegram: los avisos no pasan por la API de bots de Telegram. Un `telegram.env` antiguo se queda intacto en disco.

## Seguridad

El servidor controla tmux, edita `~/.ssh/config` y puede escribir en tus agentes, así que trata su token de acceso como una contraseña. Escucha solo en `127.0.0.1`, revisa las cabeceras Host y Origin, y pide a las peticiones remotas un token de 32 bytes que se guarda en `~/.claude/hooks/dash-token`. El acceso remoto es Tailscale Serve dentro de tu tailnet, nunca Funnel.

El modelo de amenazas, las defensas y los **huecos conocidos** están en [SECURITY.md](SECURITY.md) (en inglés). Entre los huecos que lista: dos rutas de solo lectura le contestan sin token a un equipo de la tailnet, hay un solo token permanente sin revocación por dispositivo, y el QR de emparejamiento lo lleva en su URL.

## Plataformas

| Plataforma | Estado |
|---|---|
| **Linux** (Flutter desktop + Rust nativo) | Activa y probada. Uso diario en Ubuntu 22.04 x86_64 con X11. El instalador acepta aarch64, que no se ha probado |
| **Android** (APK Flutter) | Activa y probada. Se compila en local; no está publicada en ninguna tienda |
| **macOS** | Sin soporte. Hay código (`crates/comandos-app-mac`) sin mantenimiento ni pruebas actuales, y su prueba de instalación todavía apunta al `install.sh` anterior. `install.sh` se niega a correr |
| **Windows** | Sin soporte. `install.sh` se niega a correr. Las instrucciones anteriores de WSL2 eran de la versión Python y se quitaron |
| **iOS** | No existe. `mobile/` no tiene destino iOS |

## Estado del proyecto y limitaciones conocidas

ComandOS es la herramienta diaria de una persona, publicada tal como está.

- El instalador solo se ha probado en sandbox (consulta Instalar). Hasta que existió, las releases se desplegaban a mano, y no tiene comando de rollback: conserva el enlace `previous`.
- No hay CI ni releases automatizadas.
- Los snapshots de pestañas para recuperarlas tras un reinicio no los escribe la app actual ni el servidor; el servidor solo lee los viejos.
- El servidor marca el nivel crítico en 420,000 tokens, pero los clientes todavía marcan un panel como crítico desde 250,000 y algunos textos muestran umbrales viejos.
- La interfaz está solo en español, y no hay capturas de la app actual.
- `/usage/state` todavía tiene una cola fría de `767 ms` y faltan mediciones tras varios días para `tmux` con `GLIBC_TUNABLES` y `cc-app` (consulta Benchmarks). El arranque a ventana visible, la latencia de tecla a pantalla, los FPS y el consumo de batería en Android nunca se han medido.
- En el repositorio queda Python heredado como oráculo de las pruebas de paridad, y varias pruebas heredadas todavía describen el instalador anterior.
- [docs/GUARDS.es.md](docs/GUARDS.es.md) lista 20 huecos conocidos y [SECURITY.md](SECURITY.md) lista los de seguridad.

## Documentación

[docs/README.md](docs/README.md) es el índice de `docs/`. La mayoría de los archivos de ahí se escribieron para la versión Python o durante la migración y se conservan como registro; el índice dice cuáles describen el sistema actual. Empieza por [docs/GUARDS.es.md](docs/GUARDS.es.md), [docs/REFERENCES.es.md](docs/REFERENCES.es.md), [docs/BENCHMARKS.es.md](docs/BENCHMARKS.es.md), [SECURITY.md](SECURITY.md) y, para la app Flutter, [mobile/ARCHITECTURE.md](mobile/ARCHITECTURE.md).

## Apoyo

Si te ahorra tiempo, invítame un café: [Buy Me a Coffee](https://buymeacoffee.com/0xjesus) · [GitHub Sponsors](https://github.com/sponsors/0xAI-Builders)

## Créditos de arte

El pixel art de terceros y sus licencias están en [assets/pomodoro/CREDITS.md](assets/pomodoro/CREDITS.md) y [assets/pixel-packs/CREDITS.md](assets/pixel-packs/CREDITS.md). Los logos de los CLI de agentes se acreditan en [assets/brand-logos/CREDITS.md](assets/brand-logos/CREDITS.md); esas marcas pertenecen a sus dueños.

## Licencia

[MIT](./LICENSE)
