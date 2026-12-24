# docs/ — index · índice

**English.** This is the single index of `docs/`. ComandOS today is a Rust engine
(`comandos dash`), a Flutter app (`mobile/`, Linux desktop and Android), the
`comandos-notifyd` popup daemon, an MCP broker and a tmux server. Most files in this
folder were written while ComandOS was a Python + GTK/WebKit program, or during the
migration to Rust. They are kept as a record and do not describe the current system.
Start with section 1.

**Español.** Este es el índice único de `docs/`. ComandOS hoy es un motor en Rust
(`comandos dash`), una app Flutter (`mobile/`, escritorio Linux y Android), el daemon
de popups `comandos-notifyd`, un broker MCP y un servidor tmux. La mayoría de los
archivos de esta carpeta se escribieron cuando ComandOS era un programa Python +
GTK/WebKit, o durante la migración a Rust. Se conservan como registro y no describen
el sistema actual. Empieza por la sección 1.

## 1. Current · Vigentes

| Document · Documento | English | Español |
|---|---|---|
| [README.md](../README.md) · [README.es.md](../README.es.md) | What ComandOS is and how to install it. | Qué es ComandOS y cómo se instala. |
| [GUARDS.md](GUARDS.md) · [GUARDS.es.md](GUARDS.es.md) | Rules the system enforces on its own: what each one watches, its threshold and where the code lives. | Reglas que el sistema aplica solo: qué vigila cada una, su umbral y dónde está el código. |
| [REFERENCES.md](REFERENCES.md) · [REFERENCES.es.md](REFERENCES.es.md) | Primary sources, papers, specs, and prior art behind each engineering approach, separating external foundations from ComandOS-specific design. | Fuentes primarias, papers, especificaciones y arte previo detrás de cada enfoque de ingeniería, separando bases externas del diseño propio de ComandOS. |
| [BENCHMARKS.md](BENCHMARKS.md) · [BENCHMARKS.es.md](BENCHMARKS.es.md) | Measured figures with date, commit and method, and which old numbers no longer apply. | Cifras medidas con fecha, commit y método, y qué números viejos ya no aplican. |
| [SECURITY.md](../SECURITY.md) | Threat model, defenses and known gaps. English only. | Modelo de amenazas, defensas y huecos conocidos. Solo en inglés. |
| [CLAUDE.md](../CLAUDE.md) | Rules for coding agents: architecture on one screen, tmux, build cache, how to verify. Spanish only. | Reglas para agentes de código: arquitectura en una pantalla, tmux, caché de compilación y cómo verificar. Solo en español. |
| [reparto.md](reparto.md) | User guide to Reparto, the quota view in Analytics. | Guía de uso de Reparto, la vista de cuota en Analytics. |
| [pane-extensions.md](pane-extensions.md) | User guide to the per-pane MCPs · Skills shelf. | Guía de uso del estante MCPs · Skills de cada panel. |
| [mcp-descriptions.md](mcp-descriptions.md) | Where the descriptions in the MCP inventory come from. | De dónde salen las descripciones del inventario MCP. |
| [model-sync.md](model-sync.md) | How the model picker follows the local model catalogs of Codex and Grok. | Cómo el selector de modelos sigue los catálogos locales de Codex y Grok. |
| [mobile/README.md](../mobile/README.md) | Android app: requirements, install and pairing. | App de Android: requisitos, instalación y emparejamiento. |
| [mobile/ARCHITECTURE.md](../mobile/ARCHITECTURE.md) | Structure and rules of the Flutter app. | Estructura y reglas de la app Flutter. |

## 2. Current, with stale parts · Vigentes con partes viejas

The subject is still in use; the detail named in each row is out of date.
El tema sigue en uso; el detalle que nombra cada fila está desactualizado.

| Document · Documento | English | Español |
|---|---|---|
| [acp.md](acp.md) | ACP harness. Names `lib/acp.py` and `bin/cc-acp` as the implementation; `cc-acp` is now an alias of the Rust binary. | Harness ACP. Nombra `lib/acp.py` y `bin/cc-acp` como implementación; `cc-acp` hoy es un alias del binario Rust. |
| [extension-parity.md](extension-parity.md) | MCP servers and skills shared across CLIs. Says to install with `python3.11 scripts/install-extensions.py`, a script deleted on 2026-12-24; `cc-extensions` is now an alias of the Rust binary. | Servidores MCP y skills compartidos entre CLIs. Dice que se instala con `python3.11 scripts/install-extensions.py`, un script borrado el 24-dic-2026; `cc-extensions` hoy es un alias del binario Rust. |
| [remote-terminal-input.md](remote-terminal-input.md) | Terminal device-attribute replies under tmux 3.2a. Written for VTE 0.68 and xterm.js, not for the Flutter terminal. | Respuestas de atributos de dispositivo con tmux 3.2a. Escrito para VTE 0.68 y xterm.js, no para la terminal de Flutter. |
| [tui-command-map.md](tui-command-map.md) | How cards observe each agent's TUI. Points to `lib/tui_state.py` and `bin/cc-dash` (legacy Python). | Cómo las tarjetas observan la TUI de cada agente. Apunta a `lib/tui_state.py` y `bin/cc-dash` (Python heredado). |
| [verification/broker.md](verification/broker.md) | Protocol of the shared MCP broker. Says `broker.sock`; the code uses `broker-v2.sock`. | Protocolo del broker MCP compartido. Dice `broker.sock`; el código usa `broker-v2.sock`. |
| [verification/state-domain-guards.md](verification/state-domain-guards.md) | Durable guard for sealed state domains. Its paths point to a `.worktrees/` directory that no longer exists. | Guardia durable de los dominios de estado sellados. Sus rutas apuntan a un directorio `.worktrees/` que ya no existe. |
| [DESIGN.md](../DESIGN.md) | Themes and visual rules written for the web and GTK interface. Does not mention the Flutter app. | Temas y reglas visuales escritos para la interfaz web y GTK. No menciona la app Flutter. |

## 3. Read by code or tests · Leídos por código o tests

These stay at their current path. Moving or deleting one means changing its reader in the same commit.
Estos se quedan en su ruta actual. Mover o borrar uno exige cambiar a su lector en el mismo commit.

| File · Archivo | Reader · Lector | English | Español |
|---|---|---|---|
| [operator-actions.md](operator-actions.md) | `tests/test_operator_catalog.py` | Catalog of the operator chat. The chat is retired (`GET /operator` answers 410). | Catálogo del chat del operador. El chat está retirado (`GET /operator` responde 410). |
| [mcp-descriptions.md](mcp-descriptions.md) | `lib/mcp_descriptions.py` | Listed in section 1. | Está en la sección 1. |
| [verification/retirement.json](verification/retirement.json) | `crates/comandos-cli/src/install/retirement.rs`, `xtask/src/retire_check.rs` | Retirement ledger of the legacy files: 560 rows, all `pending`. | Registro de retirada de los archivos heredados: 560 filas, todas `pending`. |
| [verification/rss.jsonl](verification/rss.jsonl) | `xtask/src/main.rs` | Memory measurements written by `xtask rss`. | Mediciones de memoria que escribe `xtask rss`. |
| [verification/app-drift-baseline.json](verification/app-drift-baseline.json) | `xtask/src/app_drift.rs` | Baseline for `xtask app-drift`. | Base de `xtask app-drift`. |
| [verification/fase3/web-b5.json](verification/fase3/web-b5.json), [web-ui-sounds.json](verification/fase3/web-ui-sounds.json) | `xtask/src/web_bench.rs` | Default output paths of `xtask web-bench`. | Rutas de salida por defecto de `xtask web-bench`. |
| [verification/serve-parity.md](verification/serve-parity.md) | `crates/comandos-extensions/tests/serve_parity.rs` | Parity of the Rust MCP proxy against the Python one. | Paridad del proxy MCP en Rust frente al de Python. |
| [verification/cutover-notifyd.md](verification/cutover-notifyd.md) | `crates/comandos-notifyd/Cargo.toml`, `src/stack.rs` (comments) | Cutover log of notifyd; explains why it uses gtk3-rs. | Bitácora del cutover de notifyd; explica por qué usa gtk3-rs. |
| [research/2026-10-04-fase-3-web-inventario.md](research/2026-10-04-fase-3-web-inventario.md) | `xtask/src/web_inventory.rs` | Inventory of the dashboard interface. | Inventario de la interfaz del tablero. |
| [verification/mac-app-m4-boundaries.md](verification/mac-app-m4-boundaries.md), [mac-app-method-coverage.json](verification/mac-app-method-coverage.json) | `crates/comandos-app-mac/README.md` | Evidence for the macOS app (not supported, unmaintained). | Evidencia de la app de macOS (sin soporte ni mantenimiento). |
| [releases/v1.5.0.md](releases/v1.5.0.md), [v1.5.0 plan](superpowers/plans/2026-07-13-v1.5.0-smooth-local-first-release.md) | `tests/test_readme_positioning.py` | Release notes and plan of v1.5.0. | Notas y plan de la versión 1.5.0. |

## 4. Historical record · Registro histórico

**English.** Everything below describes the Python + GTK/WebKit system or migration
phases that are closed. Paths, commands, ports and "pending" items in these files
may be wrong today. Read them to learn why something was done, not how it works now.

**Español.** Todo lo que sigue describe el sistema Python + GTK/WebKit o fases de
migración ya cerradas. Las rutas, comandos, puertos y «pendientes» de estos archivos
pueden estar mal hoy. Sirven para saber por qué se hizo algo, no cómo funciona ahora.

| Folder · Carpeta | Files · Archivos | English | Español |
|---|---|---|---|
| [audits/](audits/) | 7 | Audits of the Python dashboard and the GTK desktop, September 2026. | Auditorías del tablero Python y del escritorio GTK, septiembre de 2026. |
| [releases/](releases/) | 6 | Release notes v1.5.0 to v1.6.1, July to September 2026. Nothing after that. | Notas de versión de la 1.5.0 a la 1.6.1, julio a septiembre de 2026. No hay posteriores. |
| [research/](research/) | 7 + 6 in · en [extensiones-por-sesion/](research/extensiones-por-sesion/) | Research, route inventories and spikes from September and October 2026. | Investigaciones, inventarios de rutas y spikes de septiembre y octubre de 2026. |
| [superpowers/plans/](superpowers/plans/) | 36 + 7 in · en [2026-09-29-commandos-v1/](superpowers/plans/2026-09-29-commandos-v1/) | Implementation plans, July to October 2026, including every Rust migration phase. 9 are local files that are not in git. | Planes de implementación de julio a octubre de 2026, incluidas todas las fases de la migración a Rust. 9 son archivos locales que no están en git. |
| [superpowers/specs/](superpowers/specs/) | 13 | Design specs for those plans. 3 are local files that are not in git. | Diseños de esos planes. 3 son archivos locales que no están en git. |
| [verification/](verification/) | 46 | Cutover logs, parity reports and JSON evidence from September and October 2026. Two of them are in section 2 and several in section 3. | Bitácoras de cutover, reportes de paridad y evidencia JSON de septiembre y octubre de 2026. Dos están en la sección 2 y varios en la 3. |
| [verification/fase3/](verification/fase3/) | 7 | JSON evidence of web parity from migration phase 3. | Evidencia JSON de paridad web de la fase 3 de la migración. |
| [verification/shots/](verification/shots/) | 7 | Acceptance screenshots of CommandOS v1 phase 2 (30 September 2026). | Capturas de aceptación de CommandOS v1 fase 2 (30 de septiembre de 2026). |
| `docs/` top level · primer nivel | 4 | [browser-config-migration.md](browser-config-migration.md), [browser-skill-routing.md](browser-skill-routing.md), [super-fix-proposal.md](super-fix-proposal.md) and [rust-migration.md](rust-migration.md): one-off notes from September and October 2026. | [browser-config-migration.md](browser-config-migration.md), [browser-skill-routing.md](browser-skill-routing.md), [super-fix-proposal.md](super-fix-proposal.md) y [rust-migration.md](rust-migration.md): notas puntuales de septiembre y octubre de 2026. |

Three of these contradict the current tree and are kept only because
[BENCHMARKS.md](BENCHMARKS.md) cites them as the source of the Python baseline:
[rust-migration.md](rust-migration.md) (says the migration is not complete and has not been cut over),
[the GTK app plan](superpowers/plans/2026-10-04-fase-4-app-gtk.md) and
[the migration spec](superpowers/specs/2026-10-04-comandos-rust-complete-design.md)
(both plan a GTK desktop app; the desktop app is Flutter).

Tres de estos contradicen el árbol actual y se conservan solo porque
[BENCHMARKS.es.md](BENCHMARKS.es.md) los cita como fuente de la línea base de Python:
[rust-migration.md](rust-migration.md) (dice que la migración no está completa ni se ha hecho el corte),
[el plan de la app GTK](superpowers/plans/2026-10-04-fase-4-app-gtk.md) y
[el diseño de la migración](superpowers/specs/2026-10-04-comandos-rust-complete-design.md)
(ambos planean una app de escritorio GTK; la app de escritorio es Flutter).

## 5. Why nothing moved to `docs/archive/` · Por qué nada se movió a `docs/archive/`

**English.** Code, tests and `xtask` read fixed paths under `docs/verification/`,
`docs/research/`, `docs/releases/` and `docs/superpowers/` (section 3). Moving the
historical folders needs those readers changed in the same commit. That is left for
a later round.

**Español.** Código, tests y `xtask` leen rutas fijas dentro de `docs/verification/`,
`docs/research/`, `docs/releases/` y `docs/superpowers/` (sección 3). Mover las
carpetas históricas exige cambiar a esos lectores en el mismo commit. Queda para otra
ronda.

## 6. Removed on 2026-12-24 · Borrados el 24-dic-2026

**English.** Eight obsolete files that no code, test or inventory read were deleted.
They are still in git history. `super-fix-proposal.md` links to the first one; that
link is now broken and was left as is because the file is historical.

**Español.** Se borraron ocho archivos obsoletos que ningún código, test ni inventario
leía. Siguen en el historial de git. `super-fix-proposal.md` enlaza al primero; ese
enlace quedó roto y se dejó así porque el archivo es histórico.

- `docs/remote-session-controls.md`
- `docs/rust-component-inventory.json`
- `docs/rust-component-inventory.md`
- `docs/superpowers/specs/2026-10-06-gtk-shadow-viewer-design.md`
- `docs/validation/gtk-semantic-layout-dump.md`
- `docs/verification/cutover-app.md`
- `docs/verification/cutover-term.md`
- `docs/verification/retiro.md`
