# Referencias de ingeniería y arte previo

[English](REFERENCES.md) · Relacionado: [GUARDS.es.md](GUARDS.es.md) · [BENCHMARKS.es.md](BENCHMARKS.es.md) · [SECURITY.md](../SECURITY.md) · [README](../README.es.md)

Este documento registra las fuentes primarias, artículos de investigación, especificaciones y referencias de programación de sistemas detrás de cada mecanismo principal de ComandOS. En cada enfoque se separa explícitamente **qué proviene de arte previo externo** y **qué es diseño propio de ComandOS**.

Todas las URLs listadas abajo fueron verificadas en vivo el 2026-12-24.

---

## 1. Handoff v2 anclado y determinista (`<= 6,000` bytes, cero LLM)

- **Código:** `crates/comandos-server/src/dash/native/context_guard.rs` · `extract_anchored_digest`, `build_anchored_handoff_v2`, `HANDOFF_MAX_BYTES` (`6000`), `fresh_reopen_command`.
- **Problema:** Las sesiones largas de agentes degradan calidad y disparan costo conforme crece el contexto. Pedirle a la misma sesión saturada que redacte un resumen agrega 15–40 s de espera, arriesga perder rutas de archivo o decisiones exactas y puede fallar si la ventana ya está al límite.
- **Arte previo y fuentes primarias:**
  - Anthropic, *Effective Context Engineering for AI Agents* (2025) — toma de notas estructurada fuera del historial, tratar la ventana de contexto como un presupuesto finito de atención y reiniciar/compactar sesiones largas: <https://www.anthropic.com/research/effective-context-engineering-for-ai-agents>
  - Factory, *Evaluating Context Compression for AI Agents* (2025) — resúmenes anclados con secciones fijas (objetivo, archivos modificados, decisiones, siguientes pasos) para evitar que se pierdan anclas operativas críticas: <https://factory.com/news/evaluating-compression>
- **Qué es propio de ComandOS:**
  - **Extracción determinista en Rust sin LLM:** en lugar de llamar a un modelo para resumir 200k+ tokens en prosa, `extract_anchored_digest` parsea directo el transcript `.jsonl` en disco en milisegundos, extrae objetivo activo, archivos tocados y últimos 8 turnos (recortados a 240 chars c/u), y los combina con `git status` y la cola visible del panel de tmux.
  - **Tope duro de 6 KB y escritura atómica privada:** truncado estricto a `<= 6,000` bytes (`modo 0600`) junto con un `.meta.json` que apunta al transcript previo, para que la sesión nueva arranque limpia en 0k tokens.

---

## 2. Consulta acotada bajo demanda al transcript previo (`query_previous_session`)

- **Código:** `crates/comandos-extensions/src/hub.rs` · `QUERY_HANDOFF_TOOL` (`query_previous_session`, alias heredado `consultar_sesion_anterior`), `query_previous_session`, `HANDOFF_QUERY_MAX_BYTES` (`4800`), `HANDOFF_TRANSCRIPT_TAIL_BYTES` (`8 MiB`).
- **Problema:** Si una sesión nueva lee completo el `.jsonl` de varios megabytes de la sesión anterior para confirmar un solo dato, vuelve a inflarse inmediatamente a 200k+ tokens.
- **Arte previo y fuentes primarias:**
  - Charles Packer, Sarah Wooders, Kevin Lin, Vivian Fang, Shishir G. Patil, Ion Stoica y Joseph E. Gonzalez, *MemGPT: Towards LLMs as Operating Systems* (arXiv:2310.08560, 2023) — gestión virtual de contexto separando la memoria activa en ventana de un almacenamiento externo consultado por herramientas: <https://arxiv.org/abs/2310.08560>
  - Anthropic, *Effective Context Engineering for AI Agents* (2025) — recuperación *just-in-time* en lugar de precargar todo el historial: <https://www.anthropic.com/research/effective-context-engineering-for-ai-agents>
- **Qué es propio de ComandOS:**
  - Lectura acotada a la cola (`8 MiB`), puntuación por palabras clave + recencia sobre JSONL de Claude/Codex/Gemini/Antigravity, inclusión automática de los 2 turnos *inmediatamente posteriores* al mejor resultado (para no devolver datos que luego fueron corregidos), tope estricto de `4,800` bytes y confinamiento por ruta canonizada al `$HOME` contra *path traversal*.

---

## 3. Context Guard por proveedor y aviso de caché fría de 5 minutos en Claude

- **Código:** `crates/comandos-core/src/harness_contract.rs` · `DEFAULT_WARN_TOKENS` (`220,000`), `DEFAULT_POPUP_TOKENS` (`350,000`); `crates/comandos-server/src/dash/native/context_guard.rs` · `CRITICAL_TOKENS` (`420,000`), `COLD_CACHE_MIN_TOKENS` (`150,000`), `COLD_CACHE_IDLE_SECS` (`300`), `PaneRecord::is_cold_cache`; `hooks/cc-context-guard.sh`.
- **Problema:** Las sesiones extensas sufren a la vez pérdida de precisión y picos de costo —en especial en Claude cuando una pausa expira la caché de prompts y obliga a pagar de nuevo toda la escritura en caché.
- **Arte previo y fuentes primarias:**
  - Kelly Hong, Anton Troynikov y Jeff Huber (Chroma), *Context Rot: How Increasing Input Tokens Impacts LLM Performance* (2025) — evidencia empírica de que la precisión de los LLMs cae conforme crecen los tokens de entrada, incluso en tareas simples: <https://www.trychroma.com/research/context-rot>
  - Nelson F. Liu, Kevin Lin, John Hewitt, Ashwin Paranjape, Michele Bevilacqua, Fabio Petroni y Percy Liang, *Lost in the Middle: How Language Models Use Long Contexts* (TACL Vol. 12, 2024; arXiv:2307.03172) — degradación en U por posición y caída al aumentar la longitud del contexto: <https://arxiv.org/abs/2307.03172>
  - Documentación oficial de Anthropic, *Prompt Caching* — TTL efímero por omisión de 5 minutos (`cache_control: {"type": "ephemeral"}`), sobrecosto de escritura (~1.25×) frente al descuento de lectura (~0.1×) y recálculo tras 5 minutos de inactividad: <https://platform.claude.com/docs/en/build-with-claude/prompt-caching>
- **Qué es propio de ComandOS:**
  - Guardia multinivel estrictamente no bloqueante (`warn` / `danger` / `critical`), umbrales configurables por proveedor en `config/providers.json`, marca pasiva `coldCache` en Claude a partir de `150k` tokens y `300 s` inactivo, y un hook de shell en `< 15 ms` con *debounce* (`hooks/cc-context-guard.sh`) que lee solo los últimos `512 KiB`.

---

## 4. Máquina de estados desligada de 7 fases y persistencia atómica

- **Código:** `crates/comandos-server/src/dash/native/context_guard/handoff_job.rs` · `Phase`, `HandoffJobs`, `run_fresh`; `crates/comandos-server/src/dash/native/context_guard.rs` · `find_active_busy_children`; `crates/comandos-store/src/files.rs` · `write_atomic`.
- **Problema:** Cerrar un agente, limpiar su árbol de procesos, relanzar uno nuevo en tmux y verificar la entrega del handoff dura varios segundos y cruza múltiples puntos de fallo. Hacerlo dentro de una petición HTTP se rompe si el cliente desconecta, choca con cambios de cuenta/modelo o mata compilaciones/`git push` en curso.
- **Arte previo y fuentes primarias:**
  - Hector Garcia-Molina y Kenneth Salem, *Sagas*, Proceedings of ACM SIGMOD 1987, pp. 249–259 (DOI: `10.1145/38713.38742`) — modelar operaciones largas como transiciones observables y durables con estados explícitos de fallo y recuperación.
  - Manual del programador de Linux, `rename(2)` y `fsync(2)` — reemplazo atómico de archivos resistente a caídas mediante temporal exclusivo (`O_CREAT | O_EXCL`, modo `0600`), `fsync` y `rename` atómico: <https://man7.org/linux/man-pages/man2/rename.2.html> · <https://man7.org/linux/man-pages/man2/fsync.2.html>
- **Qué es propio de ComandOS:**
  - Máquina de estados persistida en 7 fases (`preparing → saving → closing → cleaning → starting → sending → done` + `error` tipado con `retry` / `force_close` / `dismiss`), un trabajo por `(sesión, panel)`, exclusión mutua con cambios de cuenta/modelo (`ops/configure.rs`), rechazo `409 busy_children` ante 21 binarios de compilación/media y 14 subcomandos de `git`, y recuperación `server_restarted` al reiniciar el daemon.

---

## 5. Limpieza verificada del árbol de procesos vía `/proc` (`proc_tree`)

- **Código:** `crates/comandos-runtime/src/proc_tree.rs` · `snapshot`, `Class`, `Policy`, `reap`, `reap_after_close`, `redact_cmdline`.
- **Problema:** Al cerrar un agente, sus hijos (hubs MCP, agentes anidados, servidores huérfanos) se reasignan a PID 1 / `systemd --user` y dejan de ser localizables por parentesco. Señalar PIDs guardados sin revalidar su identidad arriesga matar otro proceso si el kernel recicló el PID.
- **Arte previo y fuentes primarias:**
  - Manual de Linux, `proc_pid_stat(5)` — el campo 22 (`starttime`, *clock ticks* desde el arranque) identifica de forma única a una instancia de proceso junto con su PID para evitar carreras por reciclaje de PID: <https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html>
  - Manual de Linux, `pidfd_open(2)` — principio de identidad de procesos sin condición de carrera que motiva la re-verificación de `starttime` antes de cada señal: <https://man7.org/linux/man-pages/man2/pidfd_open.2.html>
  - `systemd.kill(5)` — `KillMode=process` en `systemd/tmux.service` para que las sesiones tmux sobrevivan reinicios del tablero: <https://man7.org/linux/man-pages/man5/systemd.kill.5.html>
- **Qué es propio de ComandOS:**
  - Fotografía previa en `/proc` clasificando descendientes en `Agent`, `Infra` (hubs/servidores MCP) y `Other` (tareas del usuario); `Policy::AgentAndInfra` conserva servidores/builds del usuario durante un handoff mientras `Policy::Everything` limpia todo al cerrar el panel; revalidación de PID exacto + `starttime` antes de `SIGTERM` → 2 s de gracia → `SIGKILL` → 1 s de comprobación; redacción de secretos en etiquetas de sobrevivientes.

---

## 6. Descubrimiento progresivo en el Hub MCP, compactación de esquemas y volcado a disco

- **Código:** `crates/comandos-extensions/src/hub.rs` · `SEARCH` (`search_tools`), `CALL` (`call_tool`), `compact_input_schema`, `spill_large_result`, `SEARCH_TOTAL_BUDGET` (`16 KiB`), `DEFAULT_SPILL_BYTES` (`8 KiB`); `crates/comandos-extensions/src/broker/`.
- **Problema:** Conectar decenas de servidores MCP directo a cada agente inyecta cientos o ~1,100 esquemas JSON al inicio de cada turno (cientos de miles de tokens), y las salidas grandes de herramientas saturan rápido el contexto.
- **Arte previo y fuentes primarias:**
  - Anthropic, *Code Execution with MCP: Building More Efficient Agents* (2025) — descubrimiento progresivo de herramientas MCP bajo demanda y sacar salidas intermedias grandes de la ventana de contexto: <https://www.anthropic.com/research/code-execution-with-mcp>
  - Anthropic, *Introducing Advanced Tool Use on the Claude Developer Platform* (2025) — patrón *Tool Search Tool* para escalar a catálogos grandes sin precargar todos los esquemas JSON: <https://www.anthropic.com/research/advanced-tool-use>
  - Especificación de Model Context Protocol (`2025-06-18`), *Tools* — contrato JSON-RPC `tools/list`, `tools/call` e `inputSchema`: <https://modelcontextprotocol.io/specification/2025-06-18/server/tools>
- **Qué es propio de ComandOS:**
  - Hub stdio de dos herramientas (`search_tools`, `call_tool`, con alias heredados `buscar_herramientas`, `usar_herramienta`) compatible con *cualquier* cliente MCP —incluidos harnesses sin búsqueda diferida nativa—; índice `tools/list` en caché en disco por servidor; compactación acotada de `inputSchema` (`4,096 B` individual / `1,500 B` múltiple / `16 KiB` total); volcado privado (`0700`) a disco para salidas `> 8 KiB` con vista previa de inicio (`2,200` chars) + final (`600` chars) + estructura JSON + ruta; broker Unix compartido (`broker-v2.sock`) que evita duplicar procesos por sesión.

---

## 7. Guardia humano-en-el-bucle para herramientas protegidas

- **Código:** `crates/comandos-extensions/src/hub.rs` · `is_read_only_tool`, `is_protected`, `default_protected_rules`, `approve`, `consume_approval`, `request_interactive_approval` (`INTERACTIVE_APPROVAL_TTL_SECS = 90`).
- **Problema:** Agentes autónomos corriendo sin confirmaciones sobre MCPs de mensajería, correo, finanzas o infraestructura en la nube no deben ejecutar envíos externos ni acciones destructivas sin aprobación humana explícita.
- **Arte previo y fuentes primarias:**
  - Especificación de Model Context Protocol (`2025-06-18`), *Tools — Security Considerations* — confirmación humano-en-el-bucle antes de llamadas sensibles con vista previa clara de parámetros: <https://modelcontextprotocol.io/specification/2025-06-18/server/tools>
- **Qué es propio de ComandOS:**
  - Lista blanca de solo lectura sin fricción (`list_*`, `get_*`, `search_*`, `read_*`, etc.), reglas por patrón glob configurables en `~/.config/comandos/extensions/guard-policy.json`, aprobaciones atómicas con bloqueo de archivo (`O_NOFOLLOW`, `0600`) con TTL y conteo de usos (`120 s`, `1` uso), y aprobación interactiva en 1 clic desde escritorio/popup (`90 s` de vigencia) mostrando destinatario, asunto y cuerpo exactos.

---

## 8. Fronteras de seguridad: red, SSRF e inyección de prompts

- **Código:** `crates/comandos-core/src/dashboard_access.rs` · `authority_matches`, `origin_matches_host`, `token_matches`; `crates/comandos-cli/src/mobile/config.rs` · `safe_to_change`; `crates/comandos-runtime/src/news_radar/network.rs` · `fetch`, `public_ip`; `crates/comandos-runtime/src/news_agents.rs` · `SUMMARY_INSTRUCTIONS`, `CHAT_INSTRUCTIONS`.
- **Arte previo y fuentes primarias:**
  - IETF RFC 6454, *The Web Origin Concept* — validación exacta de `Origin` contra `Host` para mitigar CSRF y *DNS rebinding* sobre servidores locales: <https://datatracker.ietf.org/doc/html/rfc6454>
  - OWASP Cheat Sheet Series, *Server-Side Request Forgery (SSRF) Prevention* — lista blanca de esquemas (`http`/`https`), verificación de IP pública y seguimiento manual de redirecciones salto por salto: <https://cheatsheetseries.owasp.org/cheatsheets/Server_Side_Request_Forgery_Prevention_Cheat_Sheet.html>
  - OWASP Top 10 for LLM Applications, *LLM01: Prompt Injection* — separación y delimitación estructural de datos externos no confiables frente a instrucciones del sistema (nota: `docs/GUARDS.es.md` documenta transparentemente el hueco actual de escape del delimitador): <https://genai.owasp.org/llmrisk/llm01-prompt-injection/>
  - Documentación de Tailscale, *Tailscale Serve* y *Tailscale Funnel* — mantener el acceso remoto estrictamente privado dentro de la tailnet (Serve) y rechazar exposición pública a internet (Funnel): <https://tailscale.com/docs/features/tailscale-serve> · <https://tailscale.com/docs/features/tailscale-funnel>
- **Qué es propio de ComandOS:**
  - Enlace estricto a `127.0.0.1:4777`, token de 32 bytes comparado en tiempo constante (`0600`), `unsafe_code = "forbid"` en todo el workspace Rust (una sola excepción documentada de FFI en `comandos-app-mac`), y negativa explícita a modificar cualquier configuración de Tailscale que tenga Funnel activo en un endpoint de ComandOS.

---

## 9. Cascada de 4 niveles de AskCard y captura de corpus de fallos

- **Código:** `crates/comandos-server/src/dash/native/ask/cascade.rs` · `detect`, `record_miss`, `DETECT_DEADLINE` (`2,500 ms`).
- **Fundamento de diseño:** Las interfaces TUI de cada agente cambian de formato con frecuencia; un único parser frágil deja preguntas en espera sin avisar. ComandOS usa una **cascada de degradación progresiva** (pantalla visible → pantalla + historial tmux → registro estructurado del transcript → pantalla cruda dentro de un plazo total de `2,500 ms`) combinada con registro automático deduplicado de fallos (`~/.local/state/comandos/ask-misses`, `0600`, máx. 40 archivos) para convertir fallos reales en pruebas de regresión. Este patrón es propio de ComandOS.

---

## 10. Guardas de memoria en ejecución y caché de compilación

- **Código:** `mobile/lib/features/desktop/live_surfaces.dart` · `LiveSurfaces` (tope LRU de `4`); `crates/comandos-core/src/malloc_tuning.rs` · `PRODUCTION_GLIBC_TUNABLES`; `scripts/rust-build-cache` y `scripts/rust-cache-gc`.
- **Arte previo y fuentes primarias:**
  - Manual de la biblioteca GNU C, *Memory Allocation Tunables* (`GLIBC_TUNABLES`, `glibc.malloc.mmap_threshold=131072`, `glibc.malloc.arena_max=2`) — reducción de fragmentación RSS y proliferación de arenas en servicios Linux multihilo de larga vida.
  - Evicción clásica LRU (*Least Recently Used*) aplicada a los árboles de widgets PTY/chat en escritorio para liberar descriptores PTY, scrollback, temporizadores y streams de pestañas inactivas.
- **Qué es propio de ComandOS:**
  - Tope LRU de 4 superficies vivas en escritorio, cotas de concurrencia en servidor (`256` conexiones, `64` WebSockets, `8` hilos de bloqueo, `2` lecturas simultáneas de transcript) y control de admisión de `16 GiB` en la caché de compilación de Cargo con reciclaje automático a 7 días.
