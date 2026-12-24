# Benchmarks de ComandOS

[English](BENCHMARKS.md) · Descripción del proyecto: [README en español](../README.es.md) · [README](../README.md) · Ver también: [GUARDS.es.md](GUARDS.es.md) / [GUARDS.md](GUARDS.md)

Cada cifra de esta página sale de un archivo de medición o de un documento citado. Aquí no hay estimaciones. Donde un número no existe, la página lo dice.

| | 23-dic-2026 | 24-dic-2026 |
|---|---|---|
| Hora (CST) | 15:01–15:12 | 01:18–01:26 |
| Release viva | `7b0a7362` | `229ca0da` (el HEAD del repo, `82d02ec5`, es posterior y no estaba desplegado) |
| Carga media | 11.97–17.55 (corrían un `cargo test` y siete agentes de solo lectura) | 2.63 / 3.60 / 4.00 (1, 5 y 15 min) a la 01:18, al empezar las muestras de memoria y latencia; hasta 4.96 durante las ventanas de CPU |
| Uptime del servidor / de la app | 61 min / 65 min | 9.6 h / 9.7 h |
| tmux | 22 sesiones, 24 panes | 40 sesiones, 42 panes |
| CLIs de agentes vivos | 13 | 11 (9 `claude`, 2 `codex`) |
| Swap en uso | 18,410 de 18,431 MB | 18,405 de 18,431 MB |

Máquina: laptop `zion`, 28 CPU lógicas, 96,216 MiB de RAM (`free -m`), Linux 6.8.0-149, tmux 3.2a.

## 1. Método

Todas las muestras son de solo lectura: lecturas de `/proc` y peticiones `GET` a loopback. No se reinició nada para medir.

```sh
P=$(systemctl --user show -p MainPID --value cc-dash.service)   # también: comandos-app, cc-notifyd, comandos-broker-v2, cc-proxy
grep -E '^(VmRSS|VmHWM|VmSwap|Threads):' /proc/$P/status         # memoria en kB, hilos
awk '/^Pss:/{print $2}' /proc/$P/smaps_rollup                     # PSS en kB
ps -o etimes= -p $P                                               # uptime en segundos
awk '{print $14+$15}' /proc/$P/stat; date +%s.%N                  # ticks de CPU; dos lecturas, CLK_TCK=100
for i in $(seq 20); do curl -s -o /dev/null -w '%{time_total} %{http_code} %{size_download}\n' http://127.0.0.1:4777/state; done
stat -c '%s %n' ~/.local/share/comandos/releases/current/comandos # tamaños; du -sb para el bundle de Flutter
```

- El pid del servidor tmux sale de `pgrep -o -x 'tmux: server'`.
- **RSS** (`VmRSS`): memoria física que el proceso tiene mapeada en este momento; las páginas compartidas cuentan completas.
- **PSS**: lo mismo, pero cada página compartida se reparte entre los procesos que la comparten, así que el PSS sí se puede sumar entre procesos.
- **HWM** (`VmHWM`): el RSS más alto que ha alcanzado el proceso desde que arrancó.
- La CPU es `(ticks_B − ticks_A) / 100 / segundos`, en porcentaje de una CPU lógica (la máquina tiene 28).
- La latencia es `curl` secuencial sin token. Con n=20, el p50 es la décima muestra ordenada y el p95 la decimonovena. Con n<20 no se da p95.
- La memoria va en kB tal como la imprime `/proc` (1 kB = 1,024 bytes), con los MiB redondeados a entero entre paréntesis. Las cifras anteriores conservan la unidad que escribió su fuente (MB, MiB o KiB); varias fuentes no aclaran a cuál se refieren.

Se muestran dos días porque ninguno basta por sí solo. El 23-dic-2026 la máquina estaba cargada y los procesos llevaban cerca de 1 h arriba. El 24-dic-2026 estaba tranquila y llevaban cerca de 9.6 h. Además, entre las dos releases hay un despliegue de diferencia.

## 2. Memoria por proceso (Rust + Flutter)

| Proceso | Fecha | Uptime | RSS kB | HWM kB | PSS kB | Hilos |
|---|---|---|---|---|---|---|
| Servidor, `comandos dash` (`cc-dash.service`) | 23-dic | 61 min | 686,480 (670 MiB) | 702,032 (686 MiB) | 678,238 (662 MiB) | 15 |
| | 24-dic | 9.6 h | 683,604 (668 MiB) | 1,105,272 (1,079 MiB) | 679,422 (663 MiB) | 11 |
| App de escritorio, Flutter (`comandos_desktop`) | 23-dic | 65 min | 267,692 (261 MiB) | 317,916 (310 MiB) | 173,057 (169 MiB) | 69 |
| | 24-dic | 9.7 h | 271,064 (265 MiB) | 271,064 (265 MiB) | 179,931 (176 MiB) | 66 |
| `comandos-notifyd` | 23-dic | 61 min | 43,116 (42 MiB) | 43,116 (42 MiB) | 13,523 (13 MiB) | 7 |
| | 24-dic | 9.6 h | 43,096 (42 MiB) | 43,096 (42 MiB) | 13,365 (13 MiB) | 7 |
| Daemon del broker MCP (`comandos-broker-v2`) | 23-dic | 46.2 h | 16,436 (16 MiB) | 21,664 (21 MiB) | 11,871 (12 MiB) | 1 |
| | 24-dic | 56.5 h | 16,884 (16 MiB) | 21,664 (21 MiB) | 12,324 (12 MiB) | 1 |
| Servidor tmux (`/usr/bin/tmux`, no es código de ComandOS) | 23-dic | 12.9 días | 5,144,256 (5,024 MiB) | 5,231,764 (5,109 MiB) | 5,141,306 (5,021 MiB) | 1 |
| | 24-dic | 13.4 días | 5,069,980 (4,951 MiB) | 5,231,764 (5,109 MiB) | 5,067,767 (4,949 MiB) | 1 |
| `cc-proxy` (`cc-model-proxy`) | 23-dic | 15.3 días | 281,368 (275 MiB) | sin muestra | sin muestra | sin muestra |
| | 24-dic | 15.7 días | 280,832 (274 MiB) | 1,080,584 (1,055 MiB) | 279,716 (273 MiB) | 29 |

Notas:

- **Servidor.** El 24-dic a la 01:18, el mapeo anónimo más grande tenía 561,064 kB (548 MiB); cinco minutos después tenía 559,964 kB, y todos los mapeos anónimos sin nombre sumaban 590,116 kB. El 23-dic los mapeos anónimos sin nombre sumaban 597,992 kB. Ver el hallazgo 1.
- **Swap.** tmux tenía 1,885,192 kB en swap el 23-dic y 1,959,936 kB (1,914 MiB) el 24-dic. `cc-proxy` tenía 865,140 kB en swap el 24-dic. El servidor, la app y notifyd tenían 0 kB.
- **cgroup de la app.** `memory.current` marcaba 345,948,160 bytes el 23-dic y 278,511,616 bytes el 24-dic.
- **Procesos auxiliares de MCP** (`comandos ext …` y `comandos-extensions`): 42 procesos con 245,952 kB de RSS en total el 23-dic; 40 procesos con 250,344 kB el 24-dic. El 23-dic el cgroup del broker tenía 546,021,376 bytes y 239 tareas; el 24-dic no se tomó esa muestra.
- El HWM de la app es de un proceso distinto cada día (la app se reinició con el despliegue), así que los dos picos no forman una tendencia.

## 3. CPU

Porcentaje de una CPU lógica.

| Fecha | Ventana | Servidor | App | notifyd | tmux | Nota |
|---|---|---|---|---|---|---|
| 23-dic | 10.0 s | 92.5 | 5.9 | 0.0 | 1.7 | Justo después de 165 peticiones `curl` de quien medía |
| 23-dic | 11.0 s | 36.4 | 14.7 | 0.0 | 1.2 | Incluye 26 peticiones de quien medía |
| 23-dic | 8.4 s | 7.6 | 8.0 | 0.0 | 1.2 | Sin peticiones de quien medía; carga de 12 a 17.5 |
| 23-dic | desde el arranque (`ps -o pcpu`) | 15.9 | 3.3 | 0.0 | 11.3 | |
| 24-dic | 6.3 s | 5.2 | 1.3 | 0.0 | 0.8 | Sin peticiones de quien medía; carga cercana a 3 |
| 24-dic | 63.9 s | 7.4 | 1.1 | 0.0 | 1.1 | Sin peticiones de quien medía; carga de 3.4 a 5.0 |
| 24-dic | 264.7 s | 9.3 | 0.9 | 0.0 | 1.1 | Contiene la ventana de 63.9 s; carga de 2.9 a 5.0; otras sesiones de agentes estaban trabajando |
| 24-dic | desde el arranque (ticks ÷ uptime) | 16.4 | 0.9 | 0.0 | 7.5 | |

Ninguna de estas cifras es de reposo: en todas las ventanas había de 11 a 13 sesiones de agentes vivas. Las dos primeras filas miden a quien medía.

## 4. Latencia HTTP local

`http://127.0.0.1:4777`, en milisegundos.

| Ruta | Fecha | n | HTTP | Bytes | mín | p50 | p95 | máx |
|---|---|---|---|---|---|---|---|---|
| `/state` | 23-dic | 20 | 200 | 1,042,175 | 1.0 | 2.4 | 43.6 | 191.6 |
| | 24-dic | 20 | 200 | 1,122,438 | 1.2 | 1.3 | 42.9 | 150.1 |
| `/tabs` | 23-dic | 20 | 200 | 1,129 | 3.1 | 5.1 | 6.9 | 7.5 |
| | 24-dic | 20 | 200 | 2,241 | 4.6 | 5.3 | 6.0 | 6.1 |
| `/prefs` | 23-dic | 20 | 200 | 1,728 | 1.0 | 1.4 | 2.8 | 17.0 |
| | 24-dic | 20 | 200 | 1,728 | 0.5 | 0.8 | 1.2 | 1.3 |
| `/accounts` | 23-dic | 20 | 200 | 559 | 14.1 | 18.0 | 25.5 | 29.3 |
| | 24-dic | 20 | 200 | 559 | 13.5 | 15.3 | 19.3 | 21.4 |
| `/usage/state` | 23-dic | 20 | 200 | 261,575 | 168.5 | 175.9 | 318.4 | 1,159.9 |
| | 24-dic | 20 | 200 | 287,859 | 152.8 | 157.5 | 264.2 | 2,420.5 |
| `/notifs/count` | 23-dic | 20 | 200 | 16 | 365.8 | 500.5 | 1,189.0 | 1,329.6 |
| | 24-dic | 20 | 200 | 16 | 330.2 | 349.6 | 475.5 | 987.8 |
| `/notices?limit=20` | 23-dic | 5 | 200 | 7,144 | 330.0 | 345.0 | — | 640.9 |
| | 24-dic | 5 | 200 | 7,144 | 327.5 | 334.5 | — | 417.9 |
| `/api/system-health` | 23-dic | 1 + 5 | 200 | 10,517 | 2.0 | 2.2 | — | 1,483.2 (primera petición) |
| | 24-dic | 5 | 200 | 10,813 | 1.6 | 1.9 | — | 1,372.4 |
| `/` (tablero web) | 23-dic | 1 | **503** | 87 | — | 3.0 | — | — |
| | 24-dic | 3 | 200 | 211,204 | 6.0 | 6.2 | — | 8.8 |
| `/web/status` | 23-dic | 20 | **503** | 87 | 0.7 | 1.1 | 1.8 | 1.8 |
| | 24-dic | 3 | 200 | 883 | 2.2 | 2.3 | — | 2.9 |

- `/state` tiene caché de 1,200 ms (`TTL_MS` en `crates/comandos-server/src/dash/native/states/cache.rs`). La mayoría de las muestras son respuestas en caché; el máximo es la petición que la reconstruyó. El 23-dic el cuerpo traía 634 registros; el 24-dic no se contaron.
- Medidas solo el 23-dic (n=5, mín / p50 / máx): `/work-marks` 17.3 / 19.2 / 21.9; `/workspace` 1.6 / 1.6 / 23.9; `/pomodoro` 1.6 / 1.7 / 19.8; `/active-tab` 5.0 / 15.8 / 25.8.
- `GET /commands/slash` devolvió 404 el 24-dic porque la release `229ca0da` es anterior al commit que añade esa ruta.

## 5. Tamaños

| Artefacto | 23-dic-2026 (`7b0a7362`) | 24-dic-2026 (`229ca0da`) | Cifra anterior |
|---|---|---|---|
| `comandos` (CLI + servidor), bytes | 50,390,616 | 50,475,704 | 12,030,744 (4-oct-2026); 44,315,576 (7-oct-2026) |
| `comandos-notifyd`, bytes | 1,015,136 | 1,015,808 | 949,352 (7-oct-2026) |
| Bundle de Flutter para Linux | 51 MB (`du -sh`) | 53,171,894 bytes (`du -sb`; 51 MB con `du -sh`) | no existe |
| — `lib/libflutter_linux_gtk.so` | 33,866,304 | 33,866,304 | no existe |
| — `lib/libapp.so` | 12,649,392 | 12,911,536 | no existe |
| — `lib/libflutter_pty.so`, `lib/librecord_linux_plugin.so` | sin listar | 26,976 y 16,688 | no existe |
| — `data/` | 6.1 MB (`du -sh`) | 6,317,265 bytes (`du -sb`) | no existe |
| — lanzador `comandos_desktop` | 24,888 | 24,888 | no existe |
| APK universal (`app-release.apk`, compilado el 23-dic a la 01:52) | 93,258,265 | 93,258,265 | no existe |
| APK arm64-v8a | 73,435,784 | 75,685,277 (recompilado el 23-dic a las 15:52) | no existe |
| APK armeabi-v7a / x86_64 (compilados el 22-dic) | 70,396,062 / 75,169,785 | 70,396,062 / 75,169,785 | no existe |

`ldd` imprime 6 líneas para `comandos`. Los APK están en `mobile/build/app/outputs/flutter-apk/` y son salidas de compilación, no releases instaladas. Cifras anteriores: `docs/verification/cutover-ext.md:23` y `docs/verification/native-functional-close-20261007.json:87,103`.

## 6. Comparación honesta contra el baseline Python + WebKit2/GTK3

«Hoy» es el 24-dic-2026, salvo que se indique otra fecha. La pila Python ya no corre, así que sus cifras no se pueden volver a medir con el método de hoy.

| Métrica | Hoy (Rust + Flutter) | Cifra anterior | Fuente | ¿Comparable? |
|---|---|---|---|---|
| Memoria de la app de escritorio, RSS | 271,064 kB (265 MiB), un proceso, 9.7 h de uptime | 1,161 MB en tres procesos (app Python 130, WebKit web 146, WebKit red 885), 22.5 h, 4-oct-2026 | `docs/superpowers/plans/2026-10-04-fase-4-app-gtk.md:176-183` | A medias. Misma métrica; 9.7 h contra 22.5 h; el baseline no registra cuántas pestañas había |
| Memoria de la app de escritorio, PSS | 179,931 kB (176 MiB) | no existe para Python | — | Sin cifra anterior |
| Hilos de la app de escritorio | 66 | 159 (84 + 63 + 12) | mismo archivo | Sí |
| Memoria del servidor, PSS | 679,422 kB (663 MiB) a las 9.6 h; 678,238 kB a los 61 min el 23-dic | Python: 389 MiB a los 2 min, 688 MiB a las 4 h (4-oct-2026). Servidor Rust antes de la función de voz: 87,077 KiB (8-oct-2026) | `docs/verification/cutover-dash.md:211,427-428`; `docs/verification/2026-10-08-rust-followup.json:154` | Sí. Hoy Rust no es más ligero |
| Daemon de avisos, RSS / PSS | 43,096 kB (42 MiB) / 13,365 kB (13 MiB) | Python: «ronda 41 MB» de RSS. Rust el 5-oct-2026: 25 MB al arrancar, 45 MB tras una ráfaga de 20 | `docs/verification/cutover-notifyd.md:147,292,297-298` | En RSS sí: sin mejora. El baseline es aproximado |
| Latencia de `GET /state` | p50 1.3 ms, p95 42.9 ms, máx 150.1 ms; 1,122,438 bytes; en vivo, en caché | Python: p50 171, p95 276, p99 534 ms; pila aislada, 2 agentes falsos, 500 sondeos | `docs/verification/cutover-dash.md:1171-1173` | No. Método distinto. Sí es comparable con los «2 ms» en vivo del 8-oct-2026 (`docs/verification/2026-10-08-rust-live-regressions.json:11-13`) |
| Latencia de `GET /notifs/count` | p50 349.6 ms (500.5 ms el 23-dic) | 30 ms, en vivo, 4-oct-2026 (una sola cifra, sin n) | `docs/verification/cutover-dash.md:424` | Sí: hoy es más lento |
| Latencia de `GET /notices?limit=20` | p50 334.5 ms (345.0 ms el 23-dic) | 33 ms, en vivo, 4-oct-2026 | misma línea | Sí: hoy es más lento |
| Latencia de `GET /usage/state` | p50 157.5 ms, p95 264.2 ms; 287,859 bytes | Python 144 / 733 / 805 ms; Rust 77 / 414 / 434 ms (pila aislada, 60 sondeos) | `docs/verification/cutover-dash.md:1758-1763` | No. Método distinto |
| CPU de la app de escritorio | 1.3 %, 1.1 %, 0.9 % (ventanas de 6.3, 63.9 y 264.7 s; 42 panes). El 23-dic: 5.9, 14.7, 8.0 % | 5.2, 5.3, 5.7 % (tres ventanas de 6 s, 31 identidades de pane, 14-sep-2026) | `docs/audits/2026-09-14-desktop-performance.md:15` | A medias. Mismo contador; carga y número de panes distintos |
| Procesos auxiliares de MCP | 40 procesos, 250,344 kB de RSS en total | 320 proxies Python, 14,117 MiB de PSS (4-oct-2026) | `docs/verification/cutover-ext.md:46` | Solo el orden de magnitud: conjunto de procesos y métrica distintos |
| Binario `comandos` | 50,475,704 bytes | 12,030,744 (4-oct-2026); 44,315,576 (7-oct-2026) | ver la sección 5 | Sí |
| Servidor tmux, RSS | 5,069,980 kB más 1,959,936 kB en swap; 42 panes; 13.4 días | 3.72 GB con 16 panes (21-dic-2026, método sin registrar) | `~/.config/comandos/backlog-mejoras.md:56` (fuera del repo) | A medias |
| Latencia de los hooks | sin volver a medir | `Stop`: bash 382.9 ms → Rust 27.3 ms (mediana, 4-oct-2026). Con el espejo de estado: medianas de 57 a 93 ms (7-oct-2026) | `docs/verification/hook-claude-parity.md:62-63`; `docs/verification/cutover-estado.md:27,37` | No hay con qué comparar la release actual |
| Arranque a ventana visible, latencia de tecla a pantalla, cuadros por segundo | sin medir | nunca medidos | — | No existe cifra de ningún lado |

## 7. Hallazgos

1. **Hoy el servidor Rust no es más ligero que el Python.** Su PSS es de 679,422 kB (663 MiB) tras 9.6 h, contra 688 MiB del Python tras 4 h. Un solo mapeo anónimo tiene 561,064 kB. El modelo de voz Whisper `ggml-large-v3-turbo-q5_0.bin` mide 574,041,195 bytes (560,587 kB) según `MODEL_BYTES` en `crates/comandos-server/src/dash/native/stt.rs`, y el archivo en disco tiene ese tamaño. La coincidencia es la explicación más probable, pero no está demostrada: ningún mapeo lleva el nombre del modelo. `stt.rs` entró al repo el 4-dic-2026; la cifra de 87,077 KiB del 8-oct-2026 es anterior. El pico (HWM) del servidor el 24-dic es de 1,105,272 kB (1,079 MiB); no se investigó qué lo causó.
2. **`GET /notifs/count` es una regresión abierta.** Devuelve 16 bytes y tarda p50 349.6 ms el 24-dic (500.5 ms el 23-dic). El 4-oct-2026 tardaba 30 ms. `/notices?limit=20` pasó de 33 ms a 334.5 ms. La carga de la máquina no lo explica: `/prefs` contesta en 0.8 ms en la misma corrida. No se investigó la causa.
3. **notifyd no es más ligero en RSS.** 43,096 kB (42 MiB) contra los «ronda 41 MB» del Python. Su PSS es de 13,365 kB (13 MiB) porque la mayor parte del RSS son páginas respaldadas por archivo (`RssFile` 33,544 kB) que comparte con otros procesos, como las bibliotecas de GTK 3.
4. **La app de escritorio sí es más ligera.** 271,064 kB (265 MiB) de RSS en un proceso contra 1,161 MB en tres. Los uptimes difieren (9.7 h contra 22.5 h), así que conviene repetir la muestra tras un día completo antes de citar una proporción.
5. **tmux es el mayor consumidor.** 5,069,980 kB (4.8 GiB) de RSS más 1,959,936 kB (1.9 GiB) en swap, con `history-limit 100000` (`config/tmux.conf`). No es código de ComandOS, pero el límite se fija en este repo.
6. **El broker MCP corre un binario que ya no existe en disco.** `/proc/<pid>/exe` apunta a `releases/14bb93b59a74/comandos (deleted)`; el 24-dic el proceso llevaba 56.5 h (2.35 días) arriba. No ha tomado ninguna release posterior.
7. **El tablero web volvió.** `GET /` devolvía 503 el 23-dic con la release `7b0a7362` y devuelve 200 (211,204 bytes) el 24-dic con `229ca0da`.

## 8. Nunca medido

- Tiempo de arranque hasta la ventana visible. El único número es un objetivo de ≤ 600 ms en el plan de la Fase 4 (`docs/superpowers/plans/2026-10-04-fase-4-app-gtk.md:183`); ninguna generación de la app se cronometró.
- Latencia de tecla a pantalla en la terminal, ni con VTE ni con Flutter.
- Cuadros por segundo (FPS) de la app Flutter, en escritorio o en Android.
- Consumo de batería en Android.
- Latencia de los hooks en la release actual. Las últimas cifras son del 4-oct-2026 y del 7-oct-2026 (sección 6); el banco de pruebas escribe estado, así que no se corrió contra el sistema vivo.
- CPU sin sesiones de agentes corriendo: en todas las ventanas había 11 o más vivas.

## 9. Números viejos que siguen en el repo y ya no valen

| Número | Dónde vive | Por qué ya no vale |
|---|---|---|
| Frente Rust «4.8 MiB» contra Python «389 MiB» | `docs/verification/cutover-dash.md:211` | Ese frente era un proxy inverso que reenviaba todo al Python |
| Servidor Rust «40–42 MiB y 4–5 hilos» | `docs/verification/cutover-dash.md:1337` | Medido el 5-oct-2026, cuando el servidor Python seguía corriendo detrás. Hoy: 663 MiB de PSS, 11 hilos |
| Hooks a «4 ms por llamada» | `docs/verification/cutover-hooks.md:58` | Con el espejo de estado la mediana fue de 57 a 93 ms el 7-oct-2026 (`docs/verification/cutover-estado.md:27,37`) |
| «La misma cantidad en Rust ocupará ≈ 1,850 MiB» | `docs/verification/cutover-ext.md:47` | Es una proyección (320 × el PSS de un fixture), no una medición |
| App 163.721 MB / WebKit 355.946 MB / Network 55.284 MB | `docs/verification/cutover-estado.md:88-92` | Es la app Rust GTK, ya borrada, en una VM con render por software. La fuente los escribe con coma decimal |
| `baseline_cpu_percent`: app 100.6, servidor 124.0 | `docs/verification/2026-10-08-rust-live-regressions.json:117-119` | Es la app Rust con un bug, no el baseline Python; marcado como aproximado, sin método |
| `cc-dash` Python «1.47 GB» tras 29 h y «1.59 GB tras 40 h (pico 1.99 GB)» | `docs/superpowers/specs/2026-10-04-comandos-rust-complete-design.md:110,277` | Sin método; no dice si es RSS o PSS |
| Proxy Python «72 MB por proceso, 232 procesos», ahorro «≈ 28 GB», binario headless «~10 MB» | mismo archivo, líneas 177, 182 y 81 | Sin método; los dos últimos son una estimación y un objetivo. El binario mide 50,475,704 bytes |
| «hoy ≈ 20 GB de MCP» | `docs/verification/fase-0-1-pendientes.md:80` | Sin método; la instantánea medida ese día da 14,117 MiB de PSS |
| Micro-benchmark del núcleo: 0.15 s → 0.07 s de CPU, 9,632 → 1,792 KiB | `docs/rust-migration.md:85-95` | Solo un adaptador JSONL; el propio documento dice que no demuestra el rendimiento del servidor ni de la app |
| `rss.jsonl` como «línea base del sistema» | `docs/verification/rss.jsonl` | Dos filas, las dos de un proxy sobre un upstream falso |

Fuera del repo, `~/.config/comandos/guia-todo-lo-implementado.md:39` dice que `cc-dash` bajó de 56 % a 19.7 % de CPU y de 107 MB a 75 MB de RAM. No registra ventana, métrica ni número de sesiones, y la cifra de memoria no coincide con lo que muestra `/proc` hoy.

## 10. Datos crudos y fuentes históricas

Las muestras crudas del 24-dic-2026, con el script de solo lectura que las tomó (`medir.sh`), están en [verification/2026-12-24-benchmarks-raw.txt](verification/2026-12-24-benchmarks-raw.txt). Las muestras crudas de ticks de las ventanas de CPU de 63.9 s y 264.7 s no se conservaron; solo sus resultados. Las muestras del 23-dic-2026 y la tabla completa de cifras históricas están en la auditoría del repositorio de ese día (`~/.config/comandos/auditoria-repo-main.md`, fuera del repo).

Fuentes históricas citadas arriba, todas presentes en el repo en `82d02ec5`:

- [verification/cutover-dash.md](verification/cutover-dash.md), [verification/cutover-notifyd.md](verification/cutover-notifyd.md), [verification/cutover-ext.md](verification/cutover-ext.md), [verification/cutover-hooks.md](verification/cutover-hooks.md), [verification/cutover-estado.md](verification/cutover-estado.md)
- [verification/hook-claude-parity.md](verification/hook-claude-parity.md), [verification/fase-0-1-pendientes.md](verification/fase-0-1-pendientes.md), [verification/rss.jsonl](verification/rss.jsonl)
- [verification/2026-10-08-rust-followup.json](verification/2026-10-08-rust-followup.json), [verification/2026-10-08-rust-live-regressions.json](verification/2026-10-08-rust-live-regressions.json), [verification/native-functional-close-20261007.json](verification/native-functional-close-20261007.json)
- [audits/2026-09-14-desktop-performance.md](audits/2026-09-14-desktop-performance.md), [rust-migration.md](rust-migration.md)
- [superpowers/plans/2026-10-04-fase-4-app-gtk.md](superpowers/plans/2026-10-04-fase-4-app-gtk.md), [superpowers/specs/2026-10-04-comandos-rust-complete-design.md](superpowers/specs/2026-10-04-comandos-rust-complete-design.md)
