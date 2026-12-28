# Benchmarks de ComandOS

[English](BENCHMARKS.md) · Descripción del proyecto: [README en español](../README.es.md) · [README](../README.md) · Ver también: [GUARDS.es.md](GUARDS.es.md) / [GUARDS.md](GUARDS.md)

Cada cifra de esta página sale de un archivo de medición o de un documento citado. Aquí no hay estimaciones. Donde un número no existe, la página lo dice.

| | 23-dic-2026 | 24-dic-2026 | 28-dic-2026 |
|---|---|---|---|
| Hora (CST) | 15:01–15:12 | 01:18–01:26 | 16:12–16:15 |
| Release viva | `7b0a7362` | `229ca0da` (el HEAD `82d02ec5` era posterior y no estaba desplegado) | servidor/cli/broker `98d5815c613b`; app escritorio `95566d02` (`v2.4.63 · b2113`) |
| Carga media | 11.97–17.55 (`cargo test` + 7 agentes de solo lectura) | 2.63 / 3.60 / 4.00 (hasta 4.96 durante las ventanas de CPU) | 4.59 / 5.16 / 5.63 |
| Uptime del servidor / de la app | 61 min / 65 min | 9.6 h / 9.7 h | 71 min / 7 min (recién desplegada `95566d02`) |
| tmux | 22 sesiones, 24 panes | 40 sesiones, 42 panes | 61 sesiones, 62 panes |
| CLIs de agentes vivos | 13 | 11 (9 `claude`, 2 `codex`) | 55 CLIs de agentes activos |
| Swap en uso (todo el equipo) | 18,410 de 18,431 MB | 18,405 de 18,431 MB | 13,777 de 18,431 MiB (ComandOS + tmux: 556 kB) |

Máquina: 28 CPU lógicas, 96,216 MiB de RAM (`free -m`), GPU NVIDIA RTX 2000 Ada Laptop (8,188 MiB de VRAM), Linux 6.8.0-149, tmux 3.2a.

## 1. Método y glosario en lenguaje claro

Todas las muestras son de solo lectura: lecturas de `/proc`, `nvidia-smi` y peticiones `GET` a loopback. No se reinició nada para medir.

```sh
P=$(systemctl --user show -p MainPID --value cc-dash.service)   # también: cc-app, cc-notifyd, comandos-broker-v2, comandos-voice-gpu
grep -E '^(VmRSS|VmHWM|VmSwap|Threads):' /proc/$P/status         # memoria en kB, hilos
awk '/^Pss:/{print $2}' /proc/$P/smaps_rollup                     # PSS en kB
ps -o etimes= -p $P                                               # uptime en segundos
awk '{print $14+$15}' /proc/$P/stat; date +%s.%N                  # ticks de CPU; dos lecturas, CLK_TCK=100
nvidia-smi --query-compute-apps=process_name,used_memory --format=csv,noheader
for i in $(seq 15); do curl -s -o /dev/null -w '%{time_total} %{http_code} %{size_download}\n' http://127.0.0.1:4777/state; done
stat -c '%s %n' ~/.local/share/comandos/releases/current/comandos # tamaños; du -sb para el bundle de Flutter
```

Qué significa cada métrica en español sencillo:

| Término | Qué significa | Por qué importa |
|---|---|---|
| **RSS** (`VmRSS`) | RAM física mapeada por un proceso en este momento, contando completas las bibliotecas compartidas del sistema en cada proceso que las carga. | Sirve para ver el techo de un proceso suelto, pero cuenta doble las bibliotecas compartidas si sumas varios procesos. |
| **PSS** (Proportional Set Size) | RAM privada del proceso más su parte proporcional (`1/N`) de las bibliotecas compartidas. | Es el número honesto para responder «¿cuánta RAM real consume toda la pila?», porque el PSS sí se puede sumar entre procesos. |
| **HWM** (`VmHWM`) | Marca máxima (*High-Water Mark*): pico más alto de RSS desde que arrancó el proceso. | Destapa picos temporales (por ejemplo un import en frío o un JSON grande) que luego bajaron. |
| **Swap** (`VmSwap`) | Páginas de memoria expulsadas de la RAM al disco (swap). | Mucho swap en un proceso activo produce tirones; `0 kB` significa que todo vive en RAM rápida. |
| **VRAM (en reposo)** | Memoria de tarjeta gráfica ocupada cuando no estás dictando ni reproduciendo voz. | Mantiene la GPU libre para modelos locales, render o juegos cuando no usas voz. |
| **CPU % (1 núcleo vs equipo)** | `(ticks_B − ticks_A) / CLK_TCK / segundos`. `100%` = un núcleo lógico lleno; dividir entre 28 da el porcentaje de toda la computadora. | Muestra si el sondeo en segundo plano gasta batería o le roba núcleos a tus agentes. |
| **Latencia p50 / p95** | `p50` (mediana) es lo que tarda una respuesta típica; `p95` es el peor caso de 1 cada 20 peticiones. | `p50` refleja la fluidez diaria; `p95` delata reconstrucciones de caché o bloqueos de SQLite. |

La memoria va en kB de `/proc` (`1 kB = 1,024 bytes`) con los MiB entre paréntesis. Las cifras históricas conservan la unidad de su fuente. Se conservan las tres fechas lado a lado para que la progresión del `23-dic` / `24-dic` (antes de la pasada de rendimiento) al `28-dic` (después) siga siendo auditable.

## 2. Memoria por proceso (Rust + Flutter)

| Proceso | Fecha | Uptime | RSS kB | HWM kB | PSS kB | Swap kB | Hilos |
|---|---|---|---|---|---|---|---|
| Servidor, `comandos dash` (`cc-dash.service`) | 23-dic | 61 min | 686,480 (670 MiB) | 702,032 (686 MiB) | 678,238 (662 MiB) | 0 | 15 |
| | 24-dic | 9.6 h | 683,604 (668 MiB) | 1,105,272 (1,079 MiB) | 679,422 (663 MiB) | 0 | 11 |
| | **28-dic** | **71 min** | **100,584 (98 MiB)** | **105,956 (103 MiB)** | **90,702 (89 MiB)** | **0** | **11** |
| App de escritorio, Flutter (`comandos_desktop`) | 23-dic | 65 min | 267,692 (261 MiB) | 317,916 (310 MiB) | 173,057 (169 MiB) | 0 | 69 |
| | 24-dic | 9.7 h | 271,064 (265 MiB) | 271,064 (265 MiB) | 179,931 (176 MiB) | 0 | 66 |
| | **28-dic** | **7 min** | **284,108 (277 MiB)** | **292,968 (286 MiB)** | **204,300 (200 MiB)** | **0** | **68** |
| `comandos-notifyd` | 23-dic | 61 min | 43,116 (42 MiB) | 43,116 (42 MiB) | 13,523 (13 MiB) | 0 | 7 |
| | 24-dic | 9.6 h | 43,096 (42 MiB) | 43,096 (42 MiB) | 13,365 (13 MiB) | 0 | 7 |
| | **28-dic** | **3.9 días** | **39,568 (39 MiB)** | **42,784 (42 MiB)** | **12,086 (12 MiB)** | **556** | **8** |
| Broker MCP (`comandos-broker-v2`) | 23-dic | 46.2 h | 16,436 (16 MiB) | 21,664 (21 MiB) | 11,871 (12 MiB) | 0 | 1 |
| | 24-dic | 56.5 h | 16,884 (16 MiB) | 21,664 (21 MiB) | 12,324 (12 MiB) | 0 | 1 |
| | **28-dic** | **71 min** | **16,192 (16 MiB)** | **17,464 (17 MiB)** | **7,691 (8 MiB)** | **0** | **1** |
| Pasarela de voz (`comandos-voice-gpu`, en reposo) | **28-dic** | **71 min** | **55,360 (54 MiB)** | **59,240 (58 MiB)** | **51,478 (50 MiB)** | **0** | **30** |
| Servidor tmux (`/usr/bin/tmux`, 61 sesiones el 28-dic) | 23-dic | 12.9 días | 5,144,256 (5,024 MiB) | 5,231,764 (5,109 MiB) | 5,141,306 (5,021 MiB) | 1,885,192 | 1 |
| | 24-dic | 13.4 días | 5,069,980 (4,951 MiB) | 5,231,764 (5,109 MiB) | 5,067,767 (4,949 MiB) | 1,959,936 | 1 |
| | **28-dic** | **72 min** | **21,000 (21 MiB)** | **21,000 (21 MiB)** | **18,846 (18 MiB)** | **0** | **1** |
| **Total pila ComandOS + tmux (28-dic, 61 sesiones)** | **28-dic** | — | **516,812 (505 MiB)** | — | **385,103 (376 MiB)** | **556** | — |

Notas:

- **El servidor (`cc-dash`) bajó 7.5× en PSS (`663 MiB → 89 MiB`).** Sacar la inferencia local de voz a la pasarela bajo demanda `comandos-voice-gpu`, sustituir los escaneos completos de avisos por SQL indexado + caché incremental de no leídos, añadir índices de lectura y cursores por offset de bytes para los JSONL de uso, y correr con `GLIBC_TUNABLES=glibc.malloc.mmap_threshold=131072:glibc.malloc.arena_max=2` eliminó el bloque anónimo residente de 561 MB y dejó el pico HWM en `103 MiB`.
- **`tmux: server` bajó de `~6.86 GiB` (PSS + swap) a `18 MiB` de PSS (`0` swap) sosteniendo 61 sesiones / 62 panes.** La inspección en vivo antes del reinicio limpio demostró que de los `4,050 MiB` que retenía `tmux`, solo `96.1 MiB` eran historial (`history_bytes`) y `~3,954 MiB` eran fragmentación acumulada de arenas de `glibc malloc` tras 17 días. Un drop-in en `tmux.service` con `GLIBC_TUNABLES` (limpiado del entorno global vía `set-environment -g -r GLIBC_TUNABLES` para que no se herede a los shells hijos), `history-limit 15000` y el reinicio limpio con `scripts/comandos-clean-restart` lo bajaron a `18.4 MiB` de PSS. Falta repetir la muestra tras 7+ días de uptime para confirmar la curva a largo plazo.
- **La VRAM en reposo de voz GPU es `0 MiB`.** `comandos-voice-gpu` (`scripts/comandos-voice-gpu.py`) corre como pasarela ligera en loopback (`50 MiB` de PSS, `0 MiB` de VRAM). Al llegar una petición `/tts` o `/stt` levanta un worker CUDA gestionado (`127.0.0.1:4783`), atiende la petición (probado en frío: `/tts` `2.98 s`, `/stt` `4.72 s`) y lo apaga tras 15 minutos sin uso (`VOICE_GPU_IDLE_SEC=900`), devolviendo el 100% de la VRAM al sistema.
- **App de escritorio (`cc-app`).** El 28-dic llevaba 7 minutos tras el despliegue (`200 MiB` de PSS, `277 MiB` de RSS) con 61 sesiones listadas y tope LRU de 4 superficies. Conviene repetir la lectura tras 24 horas de uso continuo.

## 3. CPU

Porcentaje de una CPU lógica (la máquina tiene 28 CPU lógicas).

| Fecha | Ventana | Servidor | App | notifyd | broker | voice-gpu | tmux | % del equipo (28 CPUs) | Nota |
|---|---|---|---|---|---|---|---|---|---|
| 23-dic | 10.0 s | 92.5 | 5.9 | 0.0 | — | — | 1.7 | 3.58% | Justo después de 165 peticiones `curl` del medidor |
| 23-dic | 8.4 s | 7.6 | 8.0 | 0.0 | — | — | 1.2 | 0.60% | Sin peticiones del medidor; carga 12–17.5 |
| 24-dic | 6.3 s | 5.2 | 1.3 | 0.0 | — | — | 0.8 | 0.26% | Tranquila; carga ~3; 11 CLIs |
| 24-dic | 264.7 s | 9.3 | 0.9 | 0.0 | — | — | 1.1 | 0.40% | Carga 2.9–5.0; 11 CLIs trabajando |
| **28-dic** | **5.0 s** | **6.19** | **4.40** | **0.00** | **0.00** | **0.20** | **3.66** | **0.52%** | **Escritorio activo; 61 sesiones tmux / 55 CLIs; carga 4.59** |

Ninguna cifra es de reposo absoluto: el 28-dic había **55 CLIs de agentes vivos** en 62 panes mientras la ventana de escritorio estaba activa. Al perder foco la ventana, `AppVisibility.focused` espacia los sondeos del cliente `3×` y refresca de inmediato al volver al foco.

## 4. Latencia HTTP local

`http://127.0.0.1:4777`, en milisegundos (28-dic: 15 muestras secuenciales en caliente por ruta).

| Ruta | Fecha | n | HTTP | Bytes | p50 (ms) | p95 (ms) | máx (ms) | Cambio vs 24-dic |
|---|---|---|---|---|---|---|---|---|
| `/state` | 24-dic | 20 | 200 | 1,122,438 | 1.3 | 42.9 | 150.1 | — |
| | **28-dic** | **15** | **200** | **1,236,009** | **0.7** | **2.0** | **2.0** | **1.9× más rápido en p50** |
| `/tabs` | 24-dic | 20 | 200 | 2,241 | 5.3 | 6.0 | 6.1 | — |
| | **28-dic** | **15** | **200** | **4,574** | **5.8** | **11.4** | **11.4** | similar (61 vs 40 sesiones) |
| `/prefs` | 24-dic | 20 | 200 | 1,728 | 0.8 | 1.2 | 1.3 | — |
| | **28-dic** | **15** | **200** | **1,730** | **1.1** | **1.2** | **1.2** | igual |
| `/accounts` | 24-dic | 20 | 200 | 559 | 15.3 | 19.3 | 21.4 | — |
| | **28-dic** | **15** | **200** | **719** | **17.0** | **22.4** | **22.4** | igual |
| `/usage/state` | 24-dic | 20 | 200 | 287,859 | 157.5 | 264.2 | 2,420.5 | — |
| | **28-dic** | **15** | **200** | **473,024** | **30.9** | **767.0** | **767.0** | **5.1× más rápido en p50** |
| `/notifs/count` | 24-dic | 20 | 200 | 16 | 349.6 | 475.5 | 987.8 | — |
| | **28-dic** | **15** | **200** | **16** | **10.2** | **14.7** | **14.7** | **34× más rápido (regresión cerrada)** |
| `/notices?limit=20` | 24-dic | 5 | 200 | 7,144 | 334.5 | — | 417.9 | — |
| | **28-dic** | **15** | **200** | **7,107** | **12.6** | **15.4** | **15.4** | **26× más rápido (regresión cerrada)** |
| `/notices/watch` | **28-dic** | **15** | **200** | **83,950** | **9.5** | **13.0** | **13.0** | bajó de ~650 ms antes del caché |
| `/api/system-health` | 24-dic | 5 | 200 | 10,813 | 1.9 | — | 1,372.4 | — |
| | **28-dic** | **15** | **200** | **32,277** | **3.7** | **4.7** | **4.7** | estable |
| `/app/version` | **28-dic** | **15** | **200** | **247** | **0.6** | **0.9** | **0.9** | nueva (caché 30 s) |
| `/` (tablero web) | 24-dic | 3 | 200 | 211,204 | 6.2 | — | 8.8 | — |
| | **28-dic** | **15** | **200** | **216,306** | **5.8** | **10.1** | **10.1** | igual |
| `/web/status` | 24-dic | 3 | 200 | 883 | 2.3 | — | 2.9 | — |
| | **28-dic** | **15** | **200** | **894** | **1.6** | **1.9** | **1.9** | más rápido |

- `/state` usa caché de 1,200 ms (`TTL_MS` en `crates/comandos-server/src/dash/native/states/cache.rs`).
- `/notifs/count`, `/notices` y `/notices/watch` antes escaneaban ~92 MB de JSON de avisos en SQLite en cada llamada (`each_notice`). Cambiar esa ruta a SQL indexado + caché incremental (`NoticeUnreadCache`) eliminó el atasco de 350–650 ms y bajó el hilo `comandos-state` de `42–97%` de CPU a `< 1%`.
- `/usage/state` bajó de `157.5 ms` a `30.9 ms` en p50 gracias a índices aditivos de lectura (`idx_usage_interactions_started`, `idx_usage_interactions_agent_session`) y cursores incrementales por offset de bytes para transcripts JSONL de Claude/Grok más salto por `ImportSeen` en `opencode.db` sin cambios. Una recarga fría de caché todavía dejó una cola de `767.0 ms` (frente a `2,420.5 ms` de máximo el 24-dic).

## 5. Tamaños

| Artefacto | 23-dic-2026 (`7b0a7362`) | 24-dic-2026 (`229ca0da`) | 28-dic-2026 (`95566d02` / `98d5815c613b`) | Cifra anterior |
|---|---|---|---|---|
| `comandos` (CLI + servidor), bytes | 50,390,616 | 50,475,704 | 51,663,032 (49.27 MiB) | 12,030,744 (4-oct-2026); 44,315,576 (7-oct-2026) |
| `comandos-notifyd`, bytes | 1,015,136 | 1,015,808 | 1,088,648 (1.04 MiB) | 949,352 (7-oct-2026) |
| Bundle de Flutter para Linux | 51 MB (`du -sh`) | 53,171,894 bytes | 53,556,918 bytes (51.08 MiB) | no existe |
| APK arm64-v8a (`--split-per-abi`) | 73,435,784 | 75,685,277 | **26,080,602 bytes (24.87 MiB)** | no existe |
| APK universal (`app-release.apk`) | 93,258,265 | 93,258,265 | no recompilado el 28-dic | no existe |

El APK `arm64-v8a` del 28-dic (`24.87 MiB`) se compila con `--split-per-abi` y tiene vistas 100% nativas en Flutter (cero WebViews embebidas en Ajustes, QR Remoto, Servidores o Noticias).

## 6. Comparación honesta contra el baseline Python + WebKit2/GTK3

«Hoy» es el 28-dic-2026 salvo que se indique otra fecha. La pila Python ya no corre, así que sus cifras provienen de mediciones históricas guardadas.

| Métrica | Hoy (28-dic-2026, Rust + Flutter) | Cifra anterior (Python + WebKit2/GTK3) | Fuente | ¿Comparable? |
|---|---|---|---|---|
| Memoria de la app de escritorio, RSS | 284,108 kB (277 MiB), 1 proceso (7 min uptime; 265 MiB a las 9.7 h el 24-dic) | 1,161 MB en 3 procesos (Python 130, WebKit web 146, WebKit red 885), 22.5 h | `docs/superpowers/plans/2026-10-04-fase-4-app-gtk.md:176-183` | A medias: uptimes distintos, pero ~4.2× menos RSS |
| Memoria de la app de escritorio, PSS | 204,300 kB (200 MiB) | no existe para Python | — | Sin cifra anterior |
| Hilos de la app de escritorio | 68 | 159 (84 + 63 + 12) | mismo archivo | Sí (~2.3× menos) |
| Memoria del servidor, PSS | **90,702 kB (89 MiB)** a los 71 min (bajó de 663 MiB el 24-dic) | Python: 389 MiB a los 2 min, 688 MiB a las 4 h (4-oct-2026) | `docs/verification/cutover-dash.md:211,427-428` | Sí: **~7.7× más ligero** que Python a 4 h |
| Daemon de avisos, RSS / PSS | 39,568 kB (39 MiB) / 12,086 kB (12 MiB) a 3.9 días | Python: «ronda 41 MB» de RSS | `docs/verification/cutover-notifyd.md:147,292` | RSS igual (libs GTK 3 compartidas); PSS es 12 MiB |
| Latencia de `GET /state` | p50 0.7 ms, p95 2.0 ms (1.24 MB, en vivo, en caché) | Python: p50 171, p95 276, p99 534 ms (pila aislada) | `docs/verification/cutover-dash.md:1171-1173` | No: método distinto |
| Latencia de `GET /notifs/count` | **p50 10.2 ms**, p95 14.7 ms (era 349.6 ms el 24-dic) | 30 ms, en vivo, 4-oct-2026 (cifra única) | `docs/verification/cutover-dash.md:424` | Sí: **~3× más rápido** que el baseline, 34× mejor que el 24-dic |
| Latencia de `GET /notices?limit=20` | **p50 12.6 ms**, p95 15.4 ms (era 334.5 ms el 24-dic) | 33 ms, en vivo, 4-oct-2026 | misma línea | Sí: **~2.6× más rápido** que el baseline |
| Latencia de `GET /usage/state` | p50 30.9 ms, p95 767.0 ms (473 kB, en vivo) | Python 144 / 733 / 805 ms (pila aislada) | `docs/verification/cutover-dash.md:1758-1763` | No: método distinto y DB viva mucho mayor |
| CPU de la app de escritorio | 4.40% activa (61 sesiones); 0.9–1.3% tranquila (24-dic) | 5.2–5.7% (31 identidades de pane, 14-sep-2026) | `docs/audits/2026-09-14-desktop-performance.md:15` | A medias: carga y panes distintos |
| Broker MCP | 1 daemon (`7.5 MiB` de PSS) | 320 proxies Python, 14,117 MiB de PSS (4-oct-2026) | `docs/verification/cutover-ext.md:46` | Solo orden de magnitud |
| Memoria del servidor `tmux` | **18.4 MiB PSS, 0 swap** (61 sesiones, 72 min uptime, `GLIBC_TUNABLES`) | 4,949 MiB PSS + 1,914 MiB swap (40 sesiones, 13.4 días el 24-dic) | Sección 2 arriba | Falta muestra tras 7+ días para validar meseta |
| Latencia de hooks | sin remedir el 28-dic | `Stop`: bash 382.9 ms → Rust 27.3 ms (4-oct-2026); con espejo: 57–93 ms (7-oct-2026) | `docs/verification/hook-claude-parity.md:62-63`; `cutover-estado.md:27,37` | Sin cifra actual |
| Arranque a ventana visible, tecla a pantalla, FPS, batería Android | sin medir | nunca medidos | — | No existe cifra de ningún lado |

## 7. Comparativa en la misma máquina contra apps cotidianas (en vivo, 28-dic-2026)

Para poner los `376 MiB` de PSS en perspectiva humana, el mismo script de solo lectura midió los navegadores abiertos en la misma computadora en el mismo instante (`28-dic-2026 16:12 CST`):

| Aplicación (en vivo en el mismo equipo) | Procesos | RSS | PSS (RAM proporcional real) | VRAM en reposo | Frente a ComandOS + tmux |
|---|---|---|---|---|---|
| **Pila completa ComandOS + `tmux` (61 sesiones, 55 CLIs)** | **6** | **504.7 MiB** | **376.1 MiB** | **0 MiB** | **1.0×** |
| Google Chrome (sesión abierta de usuario) | 32 | 5,331.2 MiB | 2,302.9 MiB | compartida escritorio | **6.1× más pesado** |
| Brave Browser (sesión abierta de usuario) | 25 | 5,007.0 MiB | 2,772.7 MiB | compartida escritorio | **7.4× más pesado** |

Matiz honesto: un navegador renderiza apps web pesadas y motores JS en decenas de pestañas, mientras ComandOS es un plano de control nativo Rust + Flutter sobre sesiones de terminal/agentes. El punto es la escala: controlar 61 sesiones persistentes de tmux y 55 agentes de código vivos cuesta **entre una sexta y una séptima parte de la RAM de un solo navegador**, precisamente porque ComandOS evita Chromium, Electron y WebKit en escritorio y Android.

## 8. Hallazgos (actualizado al 28-dic-2026)

1. **Resuelto — Memoria del servidor Rust (`663 MiB → 89 MiB` de PSS).** La sospecha del 24-dic sobre el modelo Whisper residente se confirmó y se resolvió moviendo la voz local a la pasarela CUDA bajo demanda (`comandos-voice-gpu`, `50 MiB` PSS, `0 MiB` VRAM en reposo). Hoy `cc-dash` pesa **7.7× menos** que el servidor Python a las 4 h (`688 MiB`).
2. **Resuelto — Regresión de `/notifs/count` y `/notices` (`349.6 ms → 10.2 ms` en p50).** Sustituir el escaneo completo de ~92 MB de JSON por SQL indexado + caché incremental de no leídos recortó la latencia **34×** (`/notifs/count`) y **26×** (`/notices?limit=20`), y bajó el hilo `comandos-state` de `42–97%` de CPU a `< 1%`.
3. **Resuelto — Inflación de `tmux` de 5–7 GiB de RAM + swap (`~6.86 GiB → 18.4 MiB` PSS, `0` swap).** Se probó que la causa era fragmentación de arenas de `glibc malloc` tras semanas arriba y no el scrollback; se mitigó con `GLIBC_TUNABLES` en `tmux.service` (limpiado para shells hijos), `history-limit 15000` y `scripts/comandos-clean-restart`. Falta remedir tras 7+ días para comprobar estabilidad a largo plazo.
4. **Resuelto — Binario borrado en el broker MCP.** `comandos-broker-v2` ya corre la release viva (`98d5815c613b`) con `7.5 MiB` de PSS.
5. **Resuelto — APK Android inflado (`75.69 MB → 24.87 MiB`).** Compilar con `--split-per-abi` y reemplazar los paneles WebView restantes (Ajustes, QR Remoto, Servidores, Noticias) por rutas 100% nativas en Flutter redujo el APK arm64 **3×**.
6. **Aún abierto — Cola fría de `/usage/state` (`p95 767.0 ms`).** La mediana bajó 5.1× (`157.5 ms → 30.9 ms`), pero al vencer el caché todavía hay una reconstrucción de ~767 ms sobre la base SQLite viva.
7. **Sin cambios — RSS de `notifyd` (`39 MiB`, PSS `12 MiB`).** Sigue enlazando GTK 3 para los popups flotantes de escritorio, así que las páginas compartidas mantienen el RSS cerca de ~40 MiB aunque su huella proporcional sea solo 12 MiB.

## 9. Nunca medido

- Tiempo desde arranque hasta ventana visible (objetivo ≤ 600 ms en el plan de Fase 4; nunca cronometrado).
- Latencia de tecla a pantalla en la terminal (ni VTE ni Flutter `xterm`).
- Cuadros por segundo (FPS) de la app Flutter en escritorio o Android.
- Consumo de batería en Android.
- Latencia de hooks en la release actual (últimas cifras del 4-oct y 7-oct-2026; no se corrió en vivo porque escribe estado).
- CPU en reposo real sin agentes (en todas las ventanas hubo entre 11 y 55 CLIs vivos).
- Estabilidad tras varios días de `tmux` con `GLIBC_TUNABLES` y de `cc-app` tras 24+ horas continuas.

## 10. Números viejos que siguen en el repo y ya no valen

| Número | Dónde vive | Por qué ya no vale |
|---|---|---|
| Frente Rust «4.8 MiB» contra Python «389 MiB» | `docs/verification/cutover-dash.md:211` | Era un proxy inverso que reenviaba todo a Python |
| Servidor Rust «40–42 MiB y 4–5 hilos» | `docs/verification/cutover-dash.md:1337` | Medido el 5-oct-2026 cuando Python seguía corriendo detrás. Hoy: 89 MiB de PSS, 11 hilos |
| Hooks a «4 ms por llamada» | `docs/verification/cutover-hooks.md:58` | Con el espejo de estado la mediana fue de 57–93 ms el 7-oct-2026 (`docs/verification/cutover-estado.md:27,37`) |
| «La misma cantidad en Rust ocupará ≈ 1,850 MiB» | `docs/verification/cutover-ext.md:47` | Proyección (320 × el PSS de un fixture), no medición |
| App 163.721 MB / WebKit 355.946 MB / Network 55.284 MB | `docs/verification/cutover-estado.md:88-92` | App Rust GTK ya borrada, en VM con render por software |
| `baseline_cpu_percent`: app 100.6, servidor 124.0 | `docs/verification/2026-10-08-rust-live-regressions.json:117-119` | Era la app Rust con un bug, no el baseline Python; marcado como aproximado |
| `cc-dash` Python «1.47 GB» / «1.59 GB (pico 1.99 GB)» | `docs/superpowers/specs/2026-10-04-comandos-rust-complete-design.md:110,277` | Sin método; no dice si es RSS o PSS |
| Proxy Python «72 MB × 232», ahorro «≈ 28 GB», binario «~10 MB» | mismo archivo, líneas 177, 182 y 81 | Estimaciones/objetivos; el binario real `comandos` mide 49.27 MiB |
| «hoy ≈ 20 GB de MCP» | `docs/verification/fase-0-1-pendientes.md:80` | Sin método; la instantánea medida ese día fue 14,117 MiB de PSS |
| Micro-benchmark del núcleo: 0.15 s → 0.07 s CPU, 9,632 → 1,792 KiB | `docs/rust-migration.md:85-95` | Solo un adaptador JSONL; no mide servidor ni app |
| `rss.jsonl` como «línea base del sistema» | `docs/verification/rss.jsonl` | Dos filas, ambas de un proxy sobre un upstream falso |

## 11. Datos crudos y fuentes históricas

- **Captura en vivo del 28-dic-2026:** [verification/2026-12-28-benchmarks-raw.txt](verification/2026-12-28-benchmarks-raw.txt)
- **Captura en vivo del 24-dic-2026 (baseline previo a optimizaciones):** [verification/2026-12-24-benchmarks-raw.txt](verification/2026-12-24-benchmarks-raw.txt)

Fuentes históricas citadas arriba:

- [verification/cutover-dash.md](verification/cutover-dash.md), [verification/cutover-notifyd.md](verification/cutover-notifyd.md), [verification/cutover-ext.md](verification/cutover-ext.md), [verification/cutover-hooks.md](verification/cutover-hooks.md), [verification/cutover-estado.md](verification/cutover-estado.md)
- [verification/hook-claude-parity.md](verification/hook-claude-parity.md), [verification/fase-0-1-pendientes.md](verification/fase-0-1-pendientes.md), [verification/rss.jsonl](verification/rss.jsonl)
- [verification/2026-10-08-rust-followup.json](verification/2026-10-08-rust-followup.json), [verification/2026-10-08-rust-live-regressions.json](verification/2026-10-08-rust-live-regressions.json), [verification/native-functional-close-20261007.json](verification/native-functional-close-20261007.json)
- [audits/2026-09-14-desktop-performance.md](audits/2026-09-14-desktop-performance.md), [rust-migration.md](rust-migration.md)
- [superpowers/plans/2026-10-04-fase-4-app-gtk.md](superpowers/plans/2026-10-04-fase-4-app-gtk.md), [superpowers/specs/2026-10-04-comandos-rust-complete-design.md](superpowers/specs/2026-10-04-comandos-rust-complete-design.md)
