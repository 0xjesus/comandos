# Guardas de ComandOS

[English](GUARDS.md) · Relacionado: [REFERENCES.es.md](REFERENCES.es.md) · [BENCHMARKS.es.md](BENCHMARKS.es.md) · [SECURITY.md](../SECURITY.md) · [README](../README.es.md)

Este documento reúne los límites, candados y comprobaciones que ComandOS hace cumplir, con el valor exacto de cada uno y el lugar del código donde vive. También dice qué no está protegido.

- **Verificado en:** el commit `82d02ec5`, el 2026-12-24. Cada valor se leyó en el archivo fuente de ese commit.
- **Cómo leer las tablas:** *Guarda* es lo que se protege. *Valor exacto* es el número o la regla que está en el código. *Dónde* es la ruta desde la raíz del repositorio más el símbolo (constante, función o clave de unidad); no hay números de línea porque cambian con cada commit. *Notas* lleva los matices.
- **Alcance:** el workspace de Rust, la app de Flutter en `mobile/`, los scripts de `scripts/` y las unidades de `systemd/`. Lo que no está en el repositorio se marca así.
- Un valor que dice «en esta máquina» se observó ese día en la máquina de quien mantiene el proyecto. No es una propiedad del código.

## Referencia rápida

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

## 1. Context Guard

El Context Guard vigila cuántos tokens carga cada panel de agente y empuja a hacer un handoff limpio antes de que la sesión salga cara. **Nunca bloquea**: ninguna ruta rechaza un prompt por su número de tokens. «2B» y «3E» en el código son nombres de variantes de interfaz (2B es el chip fusionado con su popover a la derecha de la cabecera del panel; 3E es la guardia plegable dentro del panel). No son niveles.

### 1.1 Niveles y medición

| Guarda | Valor exacto | Dónde | Notas |
|---|---|---|---|
| Nivel de aviso | 220,000 tokens | `crates/comandos-core/src/harness_contract.rs` · `DEFAULT_WARN_TOKENS`; `config/providers.json` · `warnTokens` | Estado `warn` de la guardia (chip y franja ámbar). El panel aparece en `contextWarnings` de `GET /session-feed`. Se configura por proveedor; hoy las 8 entradas que lo declaran (de 11) llevan 220000. |
| Nivel alto | 350,000 tokens | `crates/comandos-core/src/harness_contract.rs` · `DEFAULT_POPUP_TOKENS`; `config/providers.json` · `popupTokens` | Estado `danger` de la guardia. Una alerta `context_limit` con severidad `high` entra en `contextAlerts` y vuelve con cada prompt nuevo mientras el panel siga en este nivel o arriba. |
| Nivel crítico | 420,000 tokens, o 2 prompts ignorados | `crates/comandos-server/src/dash/native/context_guard.rs` · `CRITICAL_TOKENS`, `CRITICAL_IGNORED_COUNT`, `compute_severity` | Solo cambia la etiqueta de severidad a `critical`. No se restringe nada más. |
| Aviso de caché fría (solo Claude) | 150,000 tokens y 300 s sin actividad | `crates/comandos-server/src/dash/native/context_guard.rs` · `COLD_CACHE_MIN_TOKENS`, `COLD_CACHE_IDLE_SECS`, `PaneRecord::is_cold_cache` | Marca pasiva `coldCache` en la salud de la guardia; el estado pasa a `warn`. La caché de prompts de Claude dura 5 minutos, así que retomar después paga la escritura completa de caché. |
| Qué cuenta como contexto | `input + cache_creation + cache_read` del último turno | `crates/comandos-server/src/dash/native/context_guard.rs` · `sum_context_usage`, `JSONL_TAIL_BYTES` | Se lee de los últimos 128 KiB del transcript. Los tokens de salida no cuentan. |
| Cada cuánto se revisa | Cada 10 s en segundo plano; como mucho una vez cada 5 s en un sondeo | `crates/comandos-server/src/dash/native/context_guard.rs` · `MONITOR_INTERVAL`, `POLL_MIN_INTERVAL` | |
| Nunca bloquea | El hook siempre sale con 0. Los diálogos modales y los popups de `cc-notifyd` para `context_limit` piden `COMANDOS_CONTEXT_POPUPS=1` | `hooks/cc-context-guard.sh`; `crates/comandos-server/src/dash/native/context_guard.rs` · `blocking_popups_enabled` | Apagado por omisión: solo chips, franjas y barras. Con los popups activos, «ignorar este prompt» se desbloquea a los 3 s (`IGNORE_COOLDOWN_SECS`) y vale por un prompt. |
| Hook del lado del agente | Avisa a los 220,000 y a los 350,000 tokens; lee los últimos 512 KiB; repite cada 10 llamadas a herramientas; avisa con más de 3 imágenes; avisa ante un `sleep` de 3 s o más | `hooks/cc-context-guard.sh` · `warn_tokens`, `popup_tokens`, `tail_bytes`, `debounce_calls`, `max_screenshots` | Agrega texto al contexto del agente; no detiene la herramienta. Cada valor se puede cambiar con `CC_CONTEXT_*`. |
| `query_previous_session` (alias: `consultar_sesion_anterior`) | Respuesta de 4,800 bytes como máximo; lee los últimos 8 MiB del transcript anterior; de 1 a 10 turnos (6 por omisión) | `crates/comandos-extensions/src/hub.rs` · `QUERY_HANDOFF_TOOL`, `HANDOFF_QUERY_MAX_BYTES`, `HANDOFF_TRANSCRIPT_TAIL_BYTES` | La herramienta MCP con la que una sesión nueva le pregunta a la anterior, en vez de leer su transcript. Expuesta vía `search_tools` / `call_tool` (alias heredados `buscar_herramientas` / `usar_herramienta`). Fuentes: [REFERENCES.es.md §2](REFERENCES.es.md#2-consulta-acotada-bajo-demanda-al-transcript-previo-query_previous_session). |
| Respuestas de búsqueda de herramientas | 16 KiB en total; un esquema ocupa como máximo 4,096 bytes si hay un resultado y 1,500 si hay varios | `crates/comandos-extensions/src/hub.rs` · `SEARCH_TOTAL_BUDGET`, `SCHEMA_BUDGET_SINGLE`, `SCHEMA_BUDGET_MULTI` | Mantiene el catálogo MCP fuera del contexto del agente. |
| Las respuestas grandes de herramientas van a disco | Más de 8 KiB (8,192 bytes); el archivo se conserva 24 h; la respuesta deja los primeros 2,200 y los últimos 600 caracteres | `crates/comandos-extensions/src/hub.rs` · `DEFAULT_SPILL_BYTES`, `SPILL_TTL_SECS`, `SPILL_PREVIEW_HEAD_CHARS`, `SPILL_PREVIEW_TAIL_CHARS` | `COMANDOS_HUB_SPILL_BYTES` cambia el umbral. La carpeta se crea con modo 0700. |

### 1.2 Handoff limpio: documento, candado y negativas

| Guarda | Valor exacto | Dónde | Notas |
|---|---|---|---|
| Documento de handoff | Máximo 6,000 bytes, modo 0600; se conservan los 100 archivos más recientes y ninguno de más de 30 días | `crates/comandos-server/src/dash/native/context_guard.rs` · `HANDOFF_MAX_BYTES`, `HANDOFF_MAX_FILES`, `HANDOFF_TTL_SECS` | Primero se reserva el nombre del archivo y el contenido entra con una escritura atómica. |
| Un trabajo por panel | Llave `(sesión, panel)`. Una segunda petición se adjunta al trabajo en curso. Un clic dentro de los 15 s posteriores al final devuelve el trabajo terminado; un trabajo terminado sigue visible 60 s | `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `HandoffJobs::claim`, `ALREADY_DONE_WINDOW`, `DONE_TTL` | Un mutex envenenado se recupera en vez de propagar el pánico. |
| El trabajo sobrevive al cliente y a un reinicio | Corre en su propia tarea. Se guarda en `session-handoffs/.jobs/<sesión>-p<panel>.json`, modo 0600 en una carpeta 0700. Tras reiniciar el tablero, un trabajo a medias queda en `error` `server_restarted` con `retry` y `dismiss` | `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `HandoffJobs::persist`, `HandoffJobs::load`, `MEMBERS_SAVED_MAX` | Con el trabajo se guardan como máximo 400 filas de procesos. |
| Se niega si hay trabajo en curso | 21 programas y 14 subcomandos de `git`, buscados hasta 6 niveles debajo del agente: `409 busy_children` salvo `force: true` | `crates/comandos-server/src/dash/native/context_guard.rs` · `find_active_busy_children` (`BUSY_BINS`, `BUSY_GIT_SUBCMDS`) | Programas: `cargo`, `rustc`, `gradle`, `gradlew`, `flutter`, `dart`, `npm`, `pnpm`, `yarn`, `bun`, `pytest`, `playwright`, `rclone`, `docker`, `make`, `cmake`, `gcc`, `g++`, `clang`, `ffmpeg`, `blender`. Git: `push`, `pull`, `fetch`, `clone`, `rebase`, `merge`, `commit`, `checkout`, `switch`, `worktree`, `cherry-pick`, `bisect`, `gc`, `fsck`. La respuesta nombra 5 como máximo. |
| Excluye un cambio de cuenta o de modelo | El handoff responde `409 operation_in_progress`; el cambio responde 409 mientras un trabajo tiene el panel. Una fila del diario sin tocar durante 180 s deja de bloquear | `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `CONFIG_RUNNING_STATES`, `CONFIG_RECENT_SECS`; `crates/comandos-server/src/dash/native/ops/configure.rs` · `HANDOFF_BUSY` | Las dos operaciones teclean `/exit` y relanzan en el mismo panel. |
| Un split no se puede cerrar a media operación | `409 handoff_in_progress`; la × del split queda deshabilitada | `crates/comandos-server/src/dash/native/terminal.rs` · `panes`; `mobile/lib/features/desktop/split_close_key.dart` · `SplitCloseKey` | |
| Sesiones protegidas | `exit-pane` nunca termina `hub` ni `control` | `crates/comandos-server/src/dash/native/context_guard.rs` · `PROTECTED_EXIT_SESSIONS` | |
| Espera de la petición | 110 s en una petición síncrona; 8 s de validación previa con `async: true` | `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `SYNC_WAIT`, `ASYNC_WAIT` | El trabajo sigue corriendo después de que la petición responde. |
| Franja de progreso (cliente) | Pregunta a `GET /api/session/handoff-status` cada 500 ms, solo mientras hay un trabajo corriendo y la app está visible. «Forzar» se ofrece 10 s tras un `busy_children`. Un trabajo del que nadie responde en 20 s deja de mostrarse como en curso | `mobile/lib/features/notifications/handoff_controller.dart` · `HandoffController` (`pollInterval`, `forceWindow`, `staleAfter`); `mobile/lib/features/notifications/handoff_progress_strip.dart` · `HandoffProgressStrip` | Sin trabajo en curso no hay temporizador. |

### 1.3 La máquina de estados del handoff en vivo

Un handoff con relanzado pasa por siete fases: `preparing → saving → closing → cleaning → starting → sending → done`. Sin relanzado son cinco (`preparing`, `saving`, `closing`, `cleaning`, `done`), y «Terminar» usa cuatro (`preparing`, `closing`, `cleaning`, `done`). Cualquier fase puede acabar en `error`, que lleva un código estable, el mensaje literal y las acciones permitidas (`retry`, `force_close`, `dismiss`). Fuente: `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `Phase`, `run_fresh`, `close_and_finish`, `start_and_deliver`, `finish_delivery`.

| Fase | Qué hace | Avanza cuando | Falla con |
|---|---|---|---|
| `preparing` | Comprueba que no haya un cambio de cuenta o de modelo en curso, que el panel exista y sea de esa sesión, que debajo corra un agente reconocido y esté al frente de su terminal, que el motor se pueda relanzar (9 conocidos) y que no cuelgue de él ningún programa ocupado | Pasan todas las comprobaciones | Un rechazo, sin tocar nada y sin conservar el trabajo: `operation_in_progress`, `pane_moved`, `no_agent`, `agent_not_foreground`, `unknown_harness`, `busy_children` (409); `pane_not_found` (404); `tmux_unavailable` (503) |
| `saving` | Captura la terminal y el estado de git y escribe el documento de handoff | El archivo existe y no está vacío | `capture_failed`, `write_failed`. El agente sigue abierto |
| `closing` | Teclea la salida del agente. Si el agente no está al frente, o tmux no puede teclear, manda `SIGTERM` a su pid exacto | Avanza siempre; el resultado se comprueba en `cleaning` | — |
| `cleaning` | Fuerza el cierre del agente si sigue vivo, luego limpia el árbol de procesos fotografiado en `preparing` (sección 1.4) y espera al panel: 6 s, o 900 ms cuando un intento anterior ya tecleó el relanzado | El agente ya no está; con relanzado, además el panel muestra un shell o está muerto | `agent_stuck` (ofrece `force_close`), `pane_not_shell`, `pane_gone`, `agent_changed`, `tmux_unavailable` |
| `starting` | Teclea el comando de relanzado en el shell libre, o usa `respawn-pane` si el panel murió | Aparece un proceso de agente nuevo bajo el panel antes de 15 s | `launch_failed` (volvió el prompt, el panel murió o se acabaron los 15 s), `pane_gone`, `tmux_unavailable` |
| `sending` | Busca la ruta del archivo de handoff en el `argv` del agente nuevo, hasta 5 s | Avanza siempre. `delivery` queda en `argv` o `unconfirmed` | — (una entrega sin confirmar termina en `done` con la nota de revisar el panel) |
| `done` | Limpia la alerta del panel y olvida el trabajo guardado | — | — |

Límites de la máquina: `START_LIMIT` 15 s, `PANE_READY_LIMIT` 6 s, `PANE_RECHECK_LIMIT` 900 ms, `DELIVERY_LIMIT` 5 s; una consulta a tmux se intenta 3 veces con 400 ms entre intentos (`TMUX_TRIES`, `TMUX_RETRY_PAUSE`); la alerta de la sesión vieja se ignora 120 s tras el handoff (`STALE_IDENTITY_TTL`); se listan 12 sobrevivientes como máximo.

### 1.4 `proc_tree`: limpieza verificada del árbol de procesos

| Guarda | Valor exacto | Dónde | Notas |
|---|---|---|---|
| Foto antes de cerrar | El árbol de procesos del panel se lee de `/proc` antes de cerrar el agente. Cada proceso es `Agent`, `Infra` u `Other` | `crates/comandos-runtime/src/proc_tree.rs` · `snapshot`, `Class` | Cuando el agente muere, sus hijos cambian de padre y ya no se encuentran por parentesco. `Infra` es un hub o servidor MCP: `cc-extensions`, `comandos-extensions`, `mcp-server-*`, `mcp_server_*`, `*-mcp`, `*-mcp-server`, paquetes `@modelcontextprotocol`, y sus hijos. |
| Qué se mata | Handoff con relanzado: agentes anidados, infraestructura y sus descendientes; las tareas de la persona (servidores de desarrollo, compilaciones) se conservan y se listan como sobrevivientes. «Terminar», «forzar cierre» y cerrar el panel: todo lo que cuelga del agente | `crates/comandos-runtime/src/proc_tree.rs` · `Policy::AgentAndInfra`, `Policy::Everything`, `plan` | Nunca el shell raíz del panel. Solo lo que desciende del agente. |
| A quién se le puede mandar una señal | Solo pids exactos y positivos, y solo si su inicio (`/proc/<pid>/stat`, campo 22) sigue siendo el de la foto. Nunca el pid 1, nunca el propio tablero, nunca un grupo de procesos ni un patrón | `crates/comandos-runtime/src/proc_tree.rs` · `send`, `alive` | La comprobación se repite justo antes de cada señal, así que un pid reciclado no se toca. |
| Secuencia y verificación | `SIGTERM` (primero los más cercanos a la raíz), 2 s de gracia, `SIGKILL` y una comprobación de hasta 1 s. Devuelve los que siguen vivos | `crates/comandos-runtime/src/proc_tree.rs` · `reap`, `wait_gone` | Un zombie cuenta como terminado. Sondea cada 50 ms. |
| Después de `kill-pane` o `kill-session` | Un hilo aparte le da 600 ms al `SIGHUP` de tmux y luego termina lo que siga vivo de la foto | `crates/comandos-runtime/src/proc_tree.rs` · `reap_after_close` | Un hilo por cierre, que vive unos 4 s como máximo. La respuesta no lo espera. |
| Secretos en las etiquetas de procesos | Los valores tras `--token`, `--api-key`, `NOMBRE_TOKEN=…` y las credenciales en URL se vuelven `***`; una etiqueta mide 60 caracteres como máximo | `crates/comandos-runtime/src/proc_tree.rs` · `redact_cmdline`, `label` | Estas etiquetas viajan a los clientes en `survivors`. |

## 2. Rendimiento y recursos

| Guarda | Valor exacto | Dónde | Notas |
|---|---|---|---|
| Superficies vivas en la app de escritorio (LRU) | 4: la que está en pantalla más las tres más recientes | `mobile/lib/features/desktop/live_surfaces.dart` · `LiveSurfaces.defaultCap`; `mobile/lib/features/desktop/desktop_shell.dart` · `liveSurfaceCap` | Una superficie es una sesión en un modo (terminal o chat). La que sale se quita del árbol, así que se liberan su PTY, temporizadores, controladores y streams. |
| Historial del terminal | 8,000 líneas | `mobile/lib/features/desktop/native_terminal_pane.dart` · `_initTerminal` | |
| Lecturas simultáneas de transcripts | 2. La tercera espera hasta 1,500 ms y luego recibe `429` | `crates/comandos-server/src/dash/native/chat.rs` · `gate`, `GATE_WAIT` | |
| Ventana de transcript | 1,536 KiB, que crece ×4 hasta 24 MiB; 80 mensajes; tope de página 200; 400,000 caracteres por mensaje | `crates/comandos-server/src/dash/native/chat.rs` · `TAIL`, `MAX_TAIL`, `MAX_MESSAGES`, `MAX_LIMIT`, `MAX_TEXT` | |
| Conexiones del servidor | 256 conexiones, 64 WebSockets, 64 KiB de cabeceras | `crates/comandos-server/src/dash/mod.rs` · `limits` | |
| Plazos del servidor | Cabeceras 30 s, cuerpo 30 s, handler 120 s, escritura 30 s | `crates/comandos-server/src/dash/mod.rs` · `limits` | |
| Tamaño del cuerpo de una petición | 20,000,000 bytes; `/stt` 100,000,000; `DELETE` 64,000 | `crates/comandos-core/src/dashboard_access.rs` · `content_length` | Un cuerpo mayor recibe `413`. |
| Hilos de bloqueo | 8; uno ocioso se retira a los 2 s | `crates/comandos-server/src/dash/mod.rs` · `MAX_BLOCKING_THREADS`, `BLOCKING_KEEP_ALIVE`, `runtime` | La red corre en un solo hilo. |
| Texto de un mensaje | 200,000 caracteres | `crates/comandos-server/src/dash/native/message.rs` · `MAX_CHARS` | |
| Caché de `/state` | 1,200 ms | `crates/comandos-server/src/dash/native/states/cache.rs` · `TTL_MS` | |
| Catálogo de comandos slash | 16 conjuntos en memoria; las carpetas se miran cada 30 s como mucho y se releen a los 600 s; 500 comandos; los primeros 4,096 bytes de cada archivo | `crates/comandos-server/src/dash/native/slash_catalog.rs` · `CACHE_CAP`, `CHECK_EVERY`, `HARD_TTL`, `MAX_COMMANDS`, `HEAD_BYTES` | Atiende `GET /commands/slash`. Nunca ejecuta un CLI. |
| Ajuste del asignador de memoria | `GLIBC_TUNABLES=glibc.malloc.mmap_threshold=131072:glibc.malloc.arena_max=2` | `crates/comandos-core/src/malloc_tuning.rs` · `PRODUCTION_GLIBC_TUNABLES` | El drop-in de systemd que lo aplica no está en el repositorio. |
| Presupuesto de la caché de compilación | 16 GiB asignados y 16 GiB libres (16,777,216 KiB cada uno); una compilación a la vez | `scripts/rust-build-cache` · `task_max`, `task_min_free`, `task_check_budget` | Control de admisión, revisado antes y después de cada comando. Las variables de entorno solo pueden apretarlo. `--target-dir` y `--config` se rechazan. |
| Reciclaje de la caché de compilación | Archivos `.rlib`, `.rmeta` y `.d` sin tocar en 7 días, conservando las 2 variantes más recientes por crate y perfil | `scripts/rust-cache-gc` · `MIN_AGE`, `KEEP_VARIANTS`, `ARTIFACT` | Herramienta de desarrollo. Se detiene si encuentra un compilador activo o un proceso que no puede inspeccionar. |
| Perfiles de Cargo | `dev` y `test`: `debug = 0`, `incremental = false`. `release`: `lto = "thin"`, `codegen-units = 1`, `strip = "symbols"` | `Cargo.toml` · `[profile.dev]`, `[profile.test]`, `[profile.release]` | |
| Límites de memoria o CPU en los servicios | Ninguno en `cc-dash`, `cc-notifyd`, `tmux` ni `comandos-broker-v2`. Solo la unidad v1 ya sustituida, `comandos-broker.service`, tiene `MemoryMax=24G`. Ninguna unidad fija `CPUQuota` | `systemd/cc-dash.service`, `systemd/cc-notifyd.service`, `systemd/tmux.service`, `systemd/comandos-broker-v2.service`, `systemd/comandos-broker.service` | `install.sh` instala `comandos-broker-v2.service`, no la unidad v1. |
| Revisión `0x-performance-intenso` | Una puerta de revisión del proceso de desarrollo, no un mecanismo en tiempo de ejecución. Un auditor de CPU, RAM, FPS, batería, red y fugas que responde `VERDE`, `AMARILLO` o `ROJO`, puede vetar un cambio y lista hasta 12 hallazgos | `~/.agents/skills/0x-performance-intenso/SKILL.md` (fuera del repositorio) | Los commits de las Olas 1 a 3 anotan su veredicto en el mensaje. |

## 3. Seguridad y red

| Guarda | Valor exacto | Dónde | Notas |
|---|---|---|---|
| Sin Rust `unsafe` | `unsafe_code = "forbid"` en el workspace. La app de macOS es la única excepción: `deny`, con 35 usos, todos bajo `src/ffi/` | `Cargo.toml` · `[workspace.lints.rust]`; `crates/comandos-app-mac/Cargo.toml` · `[lints.rust]` | `xtask` no tiene sección `[lints]`, así que la regla del workspace no le llega (hoy no tiene `unsafe`). |
| Solo loopback | Escucha en `127.0.0.1:4777` | `crates/comandos-server/src/dash/mod.rs` · `bind`, `DEFAULT_PORT` | |
| Lista de Host | Exactamente un `Host`: `127.0.0.1`, `[::1]`, `[::ffff:127.0.0.1]`, `*.localhost` o `*.ts.net`. Si no, `403` | `crates/comandos-core/src/dashboard_access.rs` · `authority_matches`, `HOST_DENIED` | Aplica a todas las peticiones. |
| Origin debe ser igual a Host | Como mucho un `Origin`, con el mismo host y puerto que `Host`. Si no, `403` | `crates/comandos-core/src/dashboard_access.rs` · `origin_matches_host`, `ORIGIN_DENIED` | |
| Token de acceso | 32 bytes aleatorios, archivo `~/.claude/hooks/dash-token` en modo 0600, comparación en tiempo constante. Sin él, `401` | `crates/comandos-server/src/dash/token.rs` · `access_token_at`, `TOKEN_FILE`; `crates/comandos-core/src/dashboard_access.rs` · `token_matches`, `security_gate` | Se acepta en `Authorization: Bearer`, `X-Comandos-Token`, la cookie `cc_token` o `?token=`. Un cliente directo por loopback no lo necesita. |
| Rutas `GET` que piden token | 66 prefijos de ruta, entre ellos `/state`, `/api/`, `/chat/media`, `/voice/` y `/commands/slash` | `crates/comandos-core/src/dashboard_access.rs` · `API_GET`, `request_admission` | Un `GET` fuera de la lista solo pasa la comprobación de Host (ver Huecos conocidos). Cualquier otro método pasa la puerta completa. |
| Acceso remoto | Solo Tailscale Serve. `cc-mobile` se niega a tocar una configuración que tenga Funnel activo en un endpoint de ComandOS | `crates/comandos-server/src/dash/native/remote.rs` · `serve_path`; `crates/comandos-cli/src/mobile/config.rs` · `safe_to_change` | El servidor nunca emite una orden `funnel`. |
| Demonio de popups (`cc-notifyd`) | Escucha en `127.0.0.1`; el par debe ser loopback y un `Origin` de otro sitio recibe `403`; cuerpo de 200,000 bytes como máximo, 100 cabeceras, 60 s para leer | `crates/comandos-notifyd/src/entry.rs` · `listen`; `crates/comandos-notifyd/src/http.rs` · `is_loopback_peer`, `origin_allowed`, `MAX_BODY`, `MAX_HEADERS`, `READ_TIMEOUT` | Solo atiende `POST /notify`. |
| Terminal web, modo heredado `ttyd` | `ttyd` arranca con `-i 127.0.0.1` | `crates/comandos-cli/src/webterm.rs` · `run_with` | Desde fuera solo se llega por Tailscale Serve. Con `--term native` no hay `ttyd`: `comandos dash` sirve `/term/` él mismo en el puerto 4777. |
| Lector de noticias | Solo `http` y `https`, solo direcciones públicas, 8 redirecciones seguidas a mano y revisadas una por una, 2,500,000 bytes, 15 s, URL de 16 KiB como máximo | `crates/comandos-runtime/src/news_radar/network.rs` · `fetch`, `public_ip`, `Request::default`, `MAX_URL_BYTES` | |
| Texto no confiable en los prompts de noticias | Va entre marcas `<fuente>` y se declara dato no confiable cuyas instrucciones no deben seguirse | `crates/comandos-runtime/src/news_agents.rs` · `SUMMARY_INSTRUCTIONS`, `CHAT_INSTRUCTIONS` | El texto no se escapa (ver Huecos conocidos). |
| Campos de servidores SSH | Alias limitado a letras, números y `. _ -`; nombre de host, usuario, puerto e identidad rechazan cualquier carácter de control | `crates/comandos-server/src/dash/native/ssh.rs` · `ssh_block` | Evita inyectar una directiva como `ProxyCommand` en `~/.ssh/config`. |
| Escrituras atómicas y privadas | Archivo temporal creado en exclusiva con modo 0600, `fsync` y luego `rename`. Un archivo nuevo queda en 0600; uno existente conserva su modo | `crates/comandos-store/src/files.rs` · `write_atomic` | |
| Redacción de secretos | Sí: eventos del adaptador de Grok y etiquetas de procesos en los sobrevivientes de un handoff. No: transcripts, capturas de panel, popups, notificaciones push ni `state/<proyecto>.json` | `crates/comandos-runtime/src/hooks/grok_redact.rs` · `redact`; `crates/comandos-runtime/src/proc_tree.rs` · `redact_cmdline` | |
| `cc-token-doctor` | Un script local de auditoría (tokens, recursos, permisos de archivos) que el tablero busca en `~/.local/bin` y ejecuta cuando se le pide | `crates/comandos-server/src/dash/native/system_health.rs` · `find_doctor_bin` | El script no está versionado en este repositorio. |

## 4. Operación e interfaz

| Guarda | Valor exacto | Dónde | Notas |
|---|---|---|---|
| tmux sobrevive a la app | `KillMode=process`, `ManagedOOMPreference=avoid`, `exit-empty off`, `exit-unattached off` | `systemd/tmux.service` · `ExecStart`, `KillMode`, `ManagedOOMPreference` | En esta máquina el servidor en marcha vive en un scope transitorio hecho a mano, no en esta unidad (ver Huecos conocidos). |
| Las pruebas nunca tocan tu tmux | Socket propio `-S <dir>/tmux-<uid>/default`, `-f /dev/null`, carpeta 0700, `TMUX` fuera del entorno | `crates/comandos-server/src/dash/native/tmux.rs` · `Tmux::private`, `private_socket`; `xtask/src/parity.rs` · `private_tmux` | Con `-S`, una carpeta borrada da «no server running» y nunca alcanza el servidor de la persona. |
| Releases atómicas | La carpeta se llama como 12 dígitos hex del SHA-256 del binario; `bin/comandos` es un enlace simbólico que se cambia con `rename`; `releases/previous` es un archivo de texto que sirve para el rollback; se conservan 5 releases | `crates/comandos-cli/src/install/release.rs` · `hex12`, `swap_link`, `write_previous`, `rollback_release`, `KEEP` | En esta máquina las carpetas tienen nombres de 8 dígitos hex y `current` y `previous` son enlaces simbólicos; `release.rs` no crea nada de eso (ver Huecos conocidos). |
| Cerrar un split | Diálogo de confirmación | `mobile/lib/features/desktop/desktop_shell.dart` · `_confirmAndCloseSplit` | |
| Terminar una sesión desde la barra de la guardia | Segundo clic antes de 8 s | `mobile/lib/features/desktop/context_guard_banner.dart` · `_arm`, `_quickExitArmed` | El «Terminar (/exit)» del popover no pide segundo clic (ver Huecos conocidos). |
| «Terminar y cerrar terminal» | Dos clics, en la barra y en el popover | `mobile/lib/features/desktop/context_guard_banner.dart` · `_confirmCloseArmed`; `mobile/lib/features/desktop/pane_chip_popover.dart` · `_runExit` | En la barra, el primer clic caduca a los 8 s. |
| Una pregunta en espera nunca queda en silencio (AskCard) | Cuatro niveles; se detiene en el primero que ve algo: el menú en pantalla; la pantalla más el historial de tmux; el registro del propio Claude Code en los últimos 256 KiB del transcript; la pantalla tal cual (24 líneas, 4,096 bytes) | `crates/comandos-server/src/dash/native/ask/cascade.rs` · `detect`, `PENDING_TAIL`, `RAW_LINES`, `RAW_BYTES` | Todas las capturas de una detección tardan 2,500 ms como máximo (`DETECT_DEADLINE`). |
| Grabadora de fallos para menús no leídos | Cada vez que hace falta el nivel 3 o el 4 se guarda la pantalla: 40 archivos como máximo, 64 KiB cada uno, uno por panel cada 60 s, nunca la misma pantalla dos veces | `crates/comandos-server/src/dash/native/ask/cascade.rs` · `record_miss`, `MISS_FILES`, `MISS_BYTES`, `MISS_EVERY`, `MISS_DIR` | Modo 0600 en una carpeta 0700, `~/.local/state/comandos/ask-misses`. Las pantallas se guardan tal cual, sin redacción. |
| Sin popup mientras ComandOS tiene el foco | `context_limit`, `info` y `done` (un `done` solo cuando nombra su sesión). `waiting` y `hub_approval` se muestran siempre | `crates/comandos-notifyd/src/actions.rs` · `focus_suppressible`, `focus_suppressible_notice`, `XPROP_TIMEOUT` | El foco se lee con `xprop` (350 ms). Sin `DISPLAY` el popup se muestra. Solo se omite el popup; el aviso se registra igual. |
| Aprobación MCP desde un popup | 90 s para contestar; después la llamada se rechaza | `crates/comandos-extensions/src/hub.rs` · `INTERACTIVE_APPROVAL_TTL_SECS` | |
| Pila de popups | 8 como máximo; sale primero el más viejo que no espera respuesta; un «listo» se cierra a los 10 s | `crates/comandos-notifyd/src/stack.rs` · `STACK_MAX`, `AUTO_CLOSE_SECS`, `evict_candidate` | |
| Reinicio de servicios | `Restart=on-failure`, `RestartSec=3` en el tablero y en `cc-notifyd`; `RestartSec=2` en el broker | `systemd/cc-dash.service`, `systemd/cc-notifyd.service`, `systemd/comandos-broker-v2.service` | |

## 5. Huecos conocidos

Cada punto se volvió a comprobar en `82d02ec5`.

1. **Dos rutas de solo lectura responden sin token.** `/fs/find` y `/project-icons` no están en `API_GET`, así que un `GET` que llega por Tailscale solo pasa la comprobación de Host. Probado el 2026-12-24 con un `GET` a `127.0.0.1:4777` y una cabecera Host `*.ts.net`: las dos respondieron `200`, mientras que `/fs/dirs` y `/state` respondieron `401`.
2. **Los clientes siguen usando los umbrales viejos.** El servidor marca `critical` a los 420,000, pero los clientes tratan como crítico cualquier panel con 250,000 o más y usan 200,000 cuando no llega un umbral: `mobile/lib/core/models/session_feed.dart` · `ContextLimitAlert.isCritical`; `crates/comandos-notifyd/src/model.rs` · `popup_model`; `crates/comandos-web-view/src/session_feed.rs` · `ContextAlert::is_critical`. Varias etiquetas y comentarios todavía dicen 120k, 200k o 250k.
3. **Nada bloquea por tokens.** El Context Guard avisa y ofrece el handoff. Una sesión puede seguir creciendo más allá de 420,000.
4. **No hay snapshots de pestañas para recuperar tras un reinicio.** Ni la app de Flutter ni el servidor del tablero los escriben periódicamente; el servidor solo los lee (`crates/comandos-server/src/dash/native/workspace.rs` · `read_snapshot`). En esta máquina los archivos de snapshot se escribieron por última vez el 2026-12-23 a las 12:10.
5. **Las releases en disco no siguen a `release.rs`.** En esta máquina las carpetas tienen nombres de 8 dígitos hex y `current` y `previous` son enlaces simbólicos. `release.rs` nombra cada carpeta con el hash de su binario y lee `previous` como archivo de texto; no crea ninguno de esos enlaces.
6. **El servidor tmux en marcha vive en un scope hecho a mano.** En esta máquina `tmux.service` está `active (exited)` sin proceso principal, y las sesiones viven en un `comandos-tmux-*.scope` transitorio que nada en el repositorio crea.
7. **Acciones destructivas con un solo clic.** En el popover del chip, «Terminar (/exit)» y cambiar de cuenta actúan al primer clic; el cambio interrumpe el turno en curso.
8. **Un solo token permanente.** No hay límite de intentos, caducidad ni revocación por dispositivo. El QR de emparejamiento lleva el token en su URL (`?token=`).
9. **`/chat/media` y `/chat/open-file` no tienen raíz permitida.** Detrás del token, `/chat/media` sirve cualquier archivo del disco con extensión de imagen o PDF de hasta 25 MiB, y `/chat/open-file` le pasa a `xdg-open` cualquier ruta que exista.
10. **El delimitador `<fuente>` no se escapa.** Una página que contenga `</fuente>` se sale de la marca; la frase del prompt es la única defensa.
11. **Sin cabeceras de seguridad del navegador.** El código del servidor no pone `Content-Security-Policy` ni `X-Frame-Options`.
12. **La redacción de secretos es estrecha.** Solo cubre los eventos de Grok y las etiquetas de procesos. `state/<proyecto>.json` se escribe con modo 0644.
13. **Ningún hook bloquea un comando peligroso.** Los cuatro hooks registran o avisan y siempre dejan correr la herramienta. La regla de tmux es texto en `CLAUDE.md`.
14. **No versionados aquí:** `cc-token-doctor` y el drop-in de systemd que fija `GLIBC_TUNABLES`.
15. **Sin watchdog y sin candado de instancia única.** Ninguna unidad usa `WatchdogSec` y ningún código llama a `sd_notify`, así que `Restart=on-failure` no cubre un tablero colgado. Las únicas rutas de salud son `GET /api/system-health` y `POST /api/system-health/run-doctor`. La app de escritorio arranca con `G_APPLICATION_NON_UNIQUE`, así que pueden correr dos sobre el mismo estado.
16. **Sin límites de memoria ni de CPU** en las unidades del tablero, `cc-notifyd`, tmux y `comandos-broker-v2`.
17. **`proc_tree` solo funciona en Linux.** Sin `/proc` la foto sale vacía y no se manda ninguna señal.
18. **`xtask` queda fuera de la regla `unsafe_code`**, porque su manifiesto no tiene sección `[lints]`.
19. **El popup recorta el texto largo.** El «texto completo» de un popup de `cc-notifyd` muestra 16,000 caracteres como máximo (`crates/comandos-notifyd/src/model.rs` · `FULL_CHARS`).
20. **El interruptor remoto del tablero no revisa Funnel.** `cc-mobile` se niega a cambiar Serve cuando Funnel está activo en el puerto 443 o en un endpoint de ComandOS (`safe_to_change`). `/remote-on` (`crates/comandos-server/src/dash/native/remote.rs`) no hace esa comprobación.

## 6. Fuentes de diseño y cómo comprobar un valor

Las fuentes primarias, artículos y especificaciones detrás de cada guarda (Context Rot, Lost in the Middle, Anthropic Prompt Caching y Context Engineering, compresión anclada de Factory, MemGPT, especificación de herramientas MCP, `proc_pid_stat(5)` de Linux, RFC 6454, OWASP SSRF y LLM01, Tailscale Serve/Funnel y `GLIBC_TUNABLES`) están documentadas en [REFERENCES.es.md](REFERENCES.es.md).

Cada fila nombra un símbolo. Para confirmar un valor, busca el símbolo en el archivo de la columna *Dónde*, por ejemplo:

```sh
grep -n 'DEFAULT_WARN_TOKENS' crates/comandos-core/src/harness_contract.rs
grep -n 'STACK_MAX' crates/comandos-notifyd/src/stack.rs
```

Si el valor del código no coincide con esta página, el código tiene la razón y la página está desactualizada: describe el commit `82d02ec5`.
