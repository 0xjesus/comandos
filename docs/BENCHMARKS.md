# ComandOS benchmarks

[Español](BENCHMARKS.es.md) · Project overview: [README](../README.md) · [README en español](../README.es.md) · See also: [GUARDS.md](GUARDS.md) / [GUARDS.es.md](GUARDS.es.md)

Every figure on this page comes from a measurement file or from a cited document. Nothing here is estimated. Where a number does not exist, the page says so.

| | 2026-12-23 | 2026-12-24 |
|---|---|---|
| Time (CST) | 15:01–15:12 | 01:18–01:26 |
| Live release | `7b0a7362` | `229ca0da` (the repo HEAD, `82d02ec5`, is newer and was not deployed) |
| Load average | 11.97–17.55 (a `cargo test` and seven read-only agents were running) | 2.63 / 3.60 / 4.00 (1, 5 and 15 min) at 01:18, when the memory and latency samples began; up to 4.96 during the CPU windows |
| Server uptime / app uptime | 61 min / 65 min | 9.6 h / 9.7 h |
| tmux | 22 sessions, 24 panes | 40 sessions, 42 panes |
| Agent CLIs alive | 13 | 11 (9 `claude`, 2 `codex`) |
| Swap in use | 18,410 of 18,431 MB | 18,405 of 18,431 MB |

Machine: laptop `zion`, 28 logical CPUs, 96,216 MiB of RAM (`free -m`), Linux 6.8.0-149, tmux 3.2a.

## 1. Method

All samples are read-only: `/proc` reads and `GET` requests to loopback. Nothing was restarted for the measurement.

```sh
P=$(systemctl --user show -p MainPID --value cc-dash.service)   # also: comandos-app, cc-notifyd, comandos-broker-v2, cc-proxy
grep -E '^(VmRSS|VmHWM|VmSwap|Threads):' /proc/$P/status         # memory in kB, threads
awk '/^Pss:/{print $2}' /proc/$P/smaps_rollup                     # PSS in kB
ps -o etimes= -p $P                                               # uptime in seconds
awk '{print $14+$15}' /proc/$P/stat; date +%s.%N                  # CPU ticks; run twice, CLK_TCK=100
for i in $(seq 20); do curl -s -o /dev/null -w '%{time_total} %{http_code} %{size_download}\n' http://127.0.0.1:4777/state; done
stat -c '%s %n' ~/.local/share/comandos/releases/current/comandos # sizes; du -sb for the Flutter bundle
```

- The tmux server pid comes from `pgrep -o -x 'tmux: server'`.
- **RSS** (`VmRSS`): physical memory the process has mapped right now, with shared pages counted in full.
- **PSS**: the same, but each shared page is split among the processes that share it, so PSS can be added across processes.
- **HWM** (`VmHWM`): the highest RSS the process has reached since it started.
- CPU is `(ticks_B − ticks_A) / 100 / seconds`, as a percentage of one logical CPU (the machine has 28).
- Latency is sequential `curl` without a token. With n=20, p50 is the 10th sorted sample and p95 the 19th. With n<20 no p95 is given.
- Memory is in kB as `/proc` prints it (1 kB = 1,024 bytes), with MiB rounded to an integer in parentheses. Earlier figures keep the unit their source wrote (MB, MiB or KiB); several sources do not say which one they mean.

Two days are shown because neither is enough alone. On 2026-12-23 the machine was busy and the processes had been up for about 1 h. On 2026-12-24 it was quiet and they had been up for about 9.6 h. The releases also differ by one deploy.

## 2. Memory per process (Rust + Flutter)

| Process | Date | Uptime | RSS kB | HWM kB | PSS kB | Threads |
|---|---|---|---|---|---|---|
| Server, `comandos dash` (`cc-dash.service`) | 12-23 | 61 min | 686,480 (670 MiB) | 702,032 (686 MiB) | 678,238 (662 MiB) | 15 |
| | 12-24 | 9.6 h | 683,604 (668 MiB) | 1,105,272 (1,079 MiB) | 679,422 (663 MiB) | 11 |
| Desktop app, Flutter (`comandos_desktop`) | 12-23 | 65 min | 267,692 (261 MiB) | 317,916 (310 MiB) | 173,057 (169 MiB) | 69 |
| | 12-24 | 9.7 h | 271,064 (265 MiB) | 271,064 (265 MiB) | 179,931 (176 MiB) | 66 |
| `comandos-notifyd` | 12-23 | 61 min | 43,116 (42 MiB) | 43,116 (42 MiB) | 13,523 (13 MiB) | 7 |
| | 12-24 | 9.6 h | 43,096 (42 MiB) | 43,096 (42 MiB) | 13,365 (13 MiB) | 7 |
| MCP broker daemon (`comandos-broker-v2`) | 12-23 | 46.2 h | 16,436 (16 MiB) | 21,664 (21 MiB) | 11,871 (12 MiB) | 1 |
| | 12-24 | 56.5 h | 16,884 (16 MiB) | 21,664 (21 MiB) | 12,324 (12 MiB) | 1 |
| tmux server (`/usr/bin/tmux`, not ComandOS code) | 12-23 | 12.9 days | 5,144,256 (5,024 MiB) | 5,231,764 (5,109 MiB) | 5,141,306 (5,021 MiB) | 1 |
| | 12-24 | 13.4 days | 5,069,980 (4,951 MiB) | 5,231,764 (5,109 MiB) | 5,067,767 (4,949 MiB) | 1 |
| `cc-proxy` (`cc-model-proxy`) | 12-23 | 15.3 days | 281,368 (275 MiB) | not sampled | not sampled | not sampled |
| | 12-24 | 15.7 days | 280,832 (274 MiB) | 1,080,584 (1,055 MiB) | 279,716 (273 MiB) | 29 |

Notes:

- **Server.** On 12-24 at 01:18 the largest single anonymous mapping held 561,064 kB (548 MiB); five minutes later it held 559,964 kB, and all unnamed anonymous mappings together held 590,116 kB. On 12-23 the unnamed anonymous mappings held 597,992 kB. See finding 1.
- **Swap.** tmux had 1,885,192 kB swapped out on 12-23 and 1,959,936 kB (1,914 MiB) on 12-24. `cc-proxy` had 865,140 kB swapped out on 12-24. The server, the app and notifyd had 0 kB.
- **App cgroup.** `memory.current` was 345,948,160 bytes on 12-23 and 278,511,616 bytes on 12-24.
- **MCP helper processes** (`comandos ext …` and `comandos-extensions`): 42 processes with 245,952 kB of RSS in total on 12-23; 40 processes with 250,344 kB on 12-24. On 12-23 the broker cgroup held 546,021,376 bytes and 239 tasks; it was not sampled on 12-24.
- The app's HWM belongs to a different process each day (the app was restarted with the deploy), so the two peaks are not a trend.

## 3. CPU

Percentage of one logical CPU.

| Date | Window | Server | App | notifyd | tmux | Note |
|---|---|---|---|---|---|---|
| 12-23 | 10.0 s | 92.5 | 5.9 | 0.0 | 1.7 | Right after 165 `curl` requests from the measurer |
| 12-23 | 11.0 s | 36.4 | 14.7 | 0.0 | 1.2 | Includes 26 requests from the measurer |
| 12-23 | 8.4 s | 7.6 | 8.0 | 0.0 | 1.2 | No measurer requests; load 12–17.5 |
| 12-23 | since start (`ps -o pcpu`) | 15.9 | 3.3 | 0.0 | 11.3 | |
| 12-24 | 6.3 s | 5.2 | 1.3 | 0.0 | 0.8 | No measurer requests; load about 3 |
| 12-24 | 63.9 s | 7.4 | 1.1 | 0.0 | 1.1 | No measurer requests; load 3.4–5.0 |
| 12-24 | 264.7 s | 9.3 | 0.9 | 0.0 | 1.1 | Contains the 63.9 s window; load 2.9–5.0; other agent sessions were working |
| 12-24 | since start (ticks ÷ uptime) | 16.4 | 0.9 | 0.0 | 7.5 | |

None of these is an idle figure: 11 to 13 agent sessions were alive in every window. The first two rows measure the measurer.

## 4. Local HTTP latency

`http://127.0.0.1:4777`, milliseconds.

| Route | Date | n | HTTP | Bytes | min | p50 | p95 | max |
|---|---|---|---|---|---|---|---|---|
| `/state` | 12-23 | 20 | 200 | 1,042,175 | 1.0 | 2.4 | 43.6 | 191.6 |
| | 12-24 | 20 | 200 | 1,122,438 | 1.2 | 1.3 | 42.9 | 150.1 |
| `/tabs` | 12-23 | 20 | 200 | 1,129 | 3.1 | 5.1 | 6.9 | 7.5 |
| | 12-24 | 20 | 200 | 2,241 | 4.6 | 5.3 | 6.0 | 6.1 |
| `/prefs` | 12-23 | 20 | 200 | 1,728 | 1.0 | 1.4 | 2.8 | 17.0 |
| | 12-24 | 20 | 200 | 1,728 | 0.5 | 0.8 | 1.2 | 1.3 |
| `/accounts` | 12-23 | 20 | 200 | 559 | 14.1 | 18.0 | 25.5 | 29.3 |
| | 12-24 | 20 | 200 | 559 | 13.5 | 15.3 | 19.3 | 21.4 |
| `/usage/state` | 12-23 | 20 | 200 | 261,575 | 168.5 | 175.9 | 318.4 | 1,159.9 |
| | 12-24 | 20 | 200 | 287,859 | 152.8 | 157.5 | 264.2 | 2,420.5 |
| `/notifs/count` | 12-23 | 20 | 200 | 16 | 365.8 | 500.5 | 1,189.0 | 1,329.6 |
| | 12-24 | 20 | 200 | 16 | 330.2 | 349.6 | 475.5 | 987.8 |
| `/notices?limit=20` | 12-23 | 5 | 200 | 7,144 | 330.0 | 345.0 | — | 640.9 |
| | 12-24 | 5 | 200 | 7,144 | 327.5 | 334.5 | — | 417.9 |
| `/api/system-health` | 12-23 | 1 + 5 | 200 | 10,517 | 2.0 | 2.2 | — | 1,483.2 (first request) |
| | 12-24 | 5 | 200 | 10,813 | 1.6 | 1.9 | — | 1,372.4 |
| `/` (web dashboard) | 12-23 | 1 | **503** | 87 | — | 3.0 | — | — |
| | 12-24 | 3 | 200 | 211,204 | 6.0 | 6.2 | — | 8.8 |
| `/web/status` | 12-23 | 20 | **503** | 87 | 0.7 | 1.1 | 1.8 | 1.8 |
| | 12-24 | 3 | 200 | 883 | 2.2 | 2.3 | — | 2.9 |

- `/state` is cached for 1,200 ms (`TTL_MS` in `crates/comandos-server/src/dash/native/states/cache.rs`). Most samples are cache hits; the maximum is the request that rebuilt it. On 12-23 the body held 634 records; the count was not taken on 12-24.
- Measured on 12-23 only (n=5, min / p50 / max): `/work-marks` 17.3 / 19.2 / 21.9; `/workspace` 1.6 / 1.6 / 23.9; `/pomodoro` 1.6 / 1.7 / 19.8; `/active-tab` 5.0 / 15.8 / 25.8.
- `GET /commands/slash` returned 404 on 12-24 because release `229ca0da` predates the commit that adds the route.

## 5. Sizes

| Artifact | 2026-12-23 (`7b0a7362`) | 2026-12-24 (`229ca0da`) | Earlier figure |
|---|---|---|---|
| `comandos` (CLI + server), bytes | 50,390,616 | 50,475,704 | 12,030,744 (2026-10-04); 44,315,576 (2026-10-07) |
| `comandos-notifyd`, bytes | 1,015,136 | 1,015,808 | 949,352 (2026-10-07) |
| Flutter Linux bundle | 51 MB (`du -sh`) | 53,171,894 bytes (`du -sb`; 51 MB in `du -sh`) | none |
| — `lib/libflutter_linux_gtk.so` | 33,866,304 | 33,866,304 | none |
| — `lib/libapp.so` | 12,649,392 | 12,911,536 | none |
| — `lib/libflutter_pty.so`, `lib/librecord_linux_plugin.so` | not listed | 26,976 and 16,688 | none |
| — `data/` | 6.1 MB (`du -sh`) | 6,317,265 bytes (`du -sb`) | none |
| — launcher `comandos_desktop` | 24,888 | 24,888 | none |
| APK universal (`app-release.apk`, built 12-23 01:52) | 93,258,265 | 93,258,265 | none |
| APK arm64-v8a | 73,435,784 | 75,685,277 (rebuilt 12-23 15:52) | none |
| APK armeabi-v7a / x86_64 (built 12-22) | 70,396,062 / 75,169,785 | 70,396,062 / 75,169,785 | none |

`ldd` prints 6 lines for `comandos`. The APKs live in `mobile/build/app/outputs/flutter-apk/` and are build outputs, not installed releases. Earlier figures: `docs/verification/cutover-ext.md:23` and `docs/verification/native-functional-close-20261007.json:87,103`.

## 6. Honest comparison against the Python + WebKit2/GTK3 baseline

"Today" is 2026-12-24 unless a date is given. The Python stack no longer runs, so its figures cannot be re-measured with today's method.

| Metric | Today (Rust + Flutter) | Earlier figure | Source | Comparable? |
|---|---|---|---|---|
| Desktop app memory, RSS | 271,064 kB (265 MiB), one process, 9.7 h uptime | 1,161 MB in three processes (Python app 130, WebKit web 146, WebKit network 885), 22.5 h, 2026-10-04 | `docs/superpowers/plans/2026-10-04-fase-4-app-gtk.md:176-183` | Partly. Same metric; 9.7 h against 22.5 h; the baseline does not record its tab count |
| Desktop app memory, PSS | 179,931 kB (176 MiB) | none for Python | — | No earlier figure |
| Desktop app threads | 66 | 159 (84 + 63 + 12) | same file | Yes |
| Server memory, PSS | 679,422 kB (663 MiB) at 9.6 h; 678,238 kB at 61 min on 12-23 | Python: 389 MiB at 2 min, 688 MiB at 4 h (2026-10-04). Rust server before the speech feature: 87,077 KiB (2026-10-08) | `docs/verification/cutover-dash.md:211,427-428`; `docs/verification/2026-10-08-rust-followup.json:154` | Yes. Rust is not lighter today |
| Notification daemon, RSS / PSS | 43,096 kB (42 MiB) / 13,365 kB (13 MiB) | Python: "around 41 MB" RSS. Rust on 2026-10-05: 25 MB at start, 45 MB after a burst of 20 | `docs/verification/cutover-notifyd.md:147,292,297-298` | RSS yes: no gain. The baseline is approximate |
| `GET /state` latency | p50 1.3 ms, p95 42.9 ms, max 150.1 ms; 1,122,438 bytes; live, cached | Python: p50 171, p95 276, p99 534 ms; isolated stack, 2 fake agents, 500 polls | `docs/verification/cutover-dash.md:1171-1173` | No. Different method. Comparable with the live "2 ms" of 2026-10-08 (`docs/verification/2026-10-08-rust-live-regressions.json:11-13`) |
| `GET /notifs/count` latency | p50 349.6 ms (500.5 ms on 12-23) | 30 ms, live, 2026-10-04 (one figure, no n) | `docs/verification/cutover-dash.md:424` | Yes: slower today |
| `GET /notices?limit=20` latency | p50 334.5 ms (345.0 ms on 12-23) | 33 ms, live, 2026-10-04 | same line | Yes: slower today |
| `GET /usage/state` latency | p50 157.5 ms, p95 264.2 ms; 287,859 bytes | Python 144 / 733 / 805 ms; Rust 77 / 414 / 434 ms (isolated stack, 60 polls) | `docs/verification/cutover-dash.md:1758-1763` | No. Different method |
| Desktop app CPU | 1.3 %, 1.1 %, 0.9 % (windows of 6.3, 63.9 and 264.7 s; 42 panes). On 12-23: 5.9, 14.7, 8.0 % | 5.2, 5.3, 5.7 % (three 6 s windows, 31 pane identities, 2026-09-14) | `docs/audits/2026-09-14-desktop-performance.md:15` | Partly. Same counter; different load and pane count |
| MCP helper processes | 40 processes, 250,344 kB RSS in total | 320 Python proxies, 14,117 MiB PSS (2026-10-04) | `docs/verification/cutover-ext.md:46` | Order of magnitude only: different process set and metric |
| `comandos` binary | 50,475,704 bytes | 12,030,744 (2026-10-04); 44,315,576 (2026-10-07) | see section 5 | Yes |
| tmux server, RSS | 5,069,980 kB plus 1,959,936 kB in swap; 42 panes; 13.4 days | 3.72 GB with 16 panes (2026-12-21, method not recorded) | `~/.config/comandos/backlog-mejoras.md:56` (outside the repo) | Partly |
| Hook latency | not re-measured | `Stop`: bash 382.9 ms → Rust 27.3 ms (median, 2026-10-04). With the state mirror: medians of 57–93 ms (2026-10-07) | `docs/verification/hook-claude-parity.md:62-63`; `docs/verification/cutover-estado.md:27,37` | Nothing to compare for the current release |
| Time to first window, key-to-screen latency, frame rate | not measured | never measured | — | No figure exists on either side |

## 7. Findings

1. **The Rust server is not lighter than the Python one today.** Its PSS is 679,422 kB (663 MiB) after 9.6 h, against 688 MiB for Python after 4 h. One anonymous mapping holds 561,064 kB. The Whisper speech model `ggml-large-v3-turbo-q5_0.bin` is 574,041,195 bytes (560,587 kB) according to `MODEL_BYTES` in `crates/comandos-server/src/dash/native/stt.rs`, and the file on disk has that size. The match is the most likely explanation, but it is not proven: no mapping carries the model's name. `stt.rs` was first committed on 2026-12-04; the 87,077 KiB figure of 2026-10-08 predates it. The server's peak (HWM) on 12-24 is 1,105,272 kB (1,079 MiB); what caused the peak was not investigated.
2. **`GET /notifs/count` is an open regression.** It returns 16 bytes and takes p50 349.6 ms on 12-24 (500.5 ms on 12-23). On 2026-10-04 it took 30 ms. `/notices?limit=20` went from 33 ms to 334.5 ms. Machine load does not explain it: `/prefs` answers in 0.8 ms in the same run. The cause was not investigated.
3. **notifyd is not lighter in RSS.** 43,096 kB (42 MiB) against "around 41 MB" for Python. Its PSS is 13,365 kB (13 MiB) because most of the RSS is file-backed pages (`RssFile` 33,544 kB) that it shares with other processes, such as the GTK 3 libraries.
4. **The desktop app is lighter.** 271,064 kB (265 MiB) of RSS in one process against 1,161 MB in three. The uptimes differ (9.7 h against 22.5 h), so repeat the sample after a full day before quoting a ratio.
5. **tmux is the largest consumer.** 5,069,980 kB (4.8 GiB) of RSS plus 1,959,936 kB (1.9 GiB) in swap, with `history-limit 100000` (`config/tmux.conf`). It is not ComandOS code, but the limit is set in this repo.
6. **The MCP broker runs a binary that no longer exists on disk.** `/proc/<pid>/exe` points to `releases/14bb93b59a74/comandos (deleted)`; the process had been up for 56.5 h (2.35 days) on 12-24. It has not picked up any later release.
7. **The web dashboard is back.** `GET /` returned 503 on 12-23 with release `7b0a7362` and returns 200 (211,204 bytes) on 12-24 with `229ca0da`.

## 8. Never measured

- Time from launch to a visible window. The only number is a target of ≤ 600 ms in the Phase 4 plan (`docs/superpowers/plans/2026-10-04-fase-4-app-gtk.md:183`); no generation of the app was ever timed.
- Key-to-screen latency in the terminal, for VTE or for Flutter.
- Frame rate (FPS) of the Flutter app, on desktop or Android.
- Battery use on Android.
- Hook latency on the current release. The last figures are from 2026-10-04 and 2026-10-07 (section 6); the benchmark writes state, so it was not run against the live system.
- CPU with no agent sessions running: every window had 11 or more alive.

## 9. Old numbers still in the repo that no longer hold

| Number | Where it lives | Why it no longer holds |
|---|---|---|
| Rust front "4.8 MiB" against Python "389 MiB" | `docs/verification/cutover-dash.md:211` | That front was a reverse proxy that forwarded everything to Python |
| Rust server "40–42 MiB and 4–5 threads" | `docs/verification/cutover-dash.md:1337` | Measured on 2026-10-05, when the Python server still ran behind it. Today: 663 MiB PSS, 11 threads |
| Hooks at "4 ms per call" | `docs/verification/cutover-hooks.md:58` | With the state mirror the median was 57–93 ms on 2026-10-07 (`docs/verification/cutover-estado.md:27,37`) |
| "The same amount in Rust will take ≈ 1,850 MiB" | `docs/verification/cutover-ext.md:47` | A projection (320 × a fixture's PSS), not a measurement |
| App 163.721 MB / WebKit 355.946 MB / Network 55.284 MB | `docs/verification/cutover-estado.md:88-92` | The Rust GTK app, since deleted, in a VM with software rendering. The source writes them with a decimal comma |
| `baseline_cpu_percent`: app 100.6, server 124.0 | `docs/verification/2026-10-08-rust-live-regressions.json:117-119` | It is the Rust app with a bug, not the Python baseline; marked approximate, no method |
| `cc-dash` Python "1.47 GB" after 29 h and "1.59 GB after 40 h (peak 1.99 GB)" | `docs/superpowers/specs/2026-10-04-comandos-rust-complete-design.md:110,277` | No method; RSS or PSS not stated |
| Python proxy "72 MB per process, 232 processes", savings "≈ 28 GB", headless binary "~10 MB" | same file, lines 177, 182 and 81 | No method; the last two are an estimate and a target. The binary is 50,475,704 bytes |
| "≈ 20 GB of MCP today" | `docs/verification/fase-0-1-pendientes.md:80` | No method; the measured snapshot of that day is 14,117 MiB PSS |
| Core micro-benchmark: 0.15 s → 0.07 s CPU, 9,632 → 1,792 KiB | `docs/rust-migration.md:85-95` | A JSONL adapter only; the document itself says it does not show server or app performance |
| `rss.jsonl` as the "system baseline" | `docs/verification/rss.jsonl` | Two rows, both for a proxy over a fake upstream |

Outside the repo, `~/.config/comandos/guia-todo-lo-implementado.md:39` says `cc-dash` went from 56 % to 19.7 % CPU and from 107 MB to 75 MB of RAM. No window, metric or session count is recorded, and the memory figure does not match what `/proc` shows today.

## 10. Raw data and historical sources

The raw samples of 2026-12-24, with the read-only script that took them (`medir.sh`), are in [verification/2026-12-24-benchmarks-raw.txt](verification/2026-12-24-benchmarks-raw.txt). The raw tick samples of the 63.9 s and 264.7 s CPU windows were not retained; only their results are. The 2026-12-23 samples and the full table of historical figures are in the repository audit of that day (`~/.config/comandos/auditoria-repo-main.md`, outside the repo).

Historical sources cited above, all present in the repo at `82d02ec5`:

- [verification/cutover-dash.md](verification/cutover-dash.md), [verification/cutover-notifyd.md](verification/cutover-notifyd.md), [verification/cutover-ext.md](verification/cutover-ext.md), [verification/cutover-hooks.md](verification/cutover-hooks.md), [verification/cutover-estado.md](verification/cutover-estado.md)
- [verification/hook-claude-parity.md](verification/hook-claude-parity.md), [verification/fase-0-1-pendientes.md](verification/fase-0-1-pendientes.md), [verification/rss.jsonl](verification/rss.jsonl)
- [verification/2026-10-08-rust-followup.json](verification/2026-10-08-rust-followup.json), [verification/2026-10-08-rust-live-regressions.json](verification/2026-10-08-rust-live-regressions.json), [verification/native-functional-close-20261007.json](verification/native-functional-close-20261007.json)
- [audits/2026-09-14-desktop-performance.md](audits/2026-09-14-desktop-performance.md), [rust-migration.md](rust-migration.md)
- [superpowers/plans/2026-10-04-fase-4-app-gtk.md](superpowers/plans/2026-10-04-fase-4-app-gtk.md), [superpowers/specs/2026-10-04-comandos-rust-complete-design.md](superpowers/specs/2026-10-04-comandos-rust-complete-design.md)
