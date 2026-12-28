# ComandOS benchmarks

[Español](BENCHMARKS.es.md) · Project overview: [README](../README.md) · [README en español](../README.es.md) · See also: [GUARDS.md](GUARDS.md) / [GUARDS.es.md](GUARDS.es.md)

Every figure on this page comes from a measurement file or from a cited document. Nothing here is estimated. Where a number does not exist, the page says so.

| | 2026-12-23 | 2026-12-24 | 2026-12-28 |
|---|---|---|---|
| Time (CST) | 15:01–15:12 | 01:18–01:26 | 16:12–16:15 |
| Live release | `7b0a7362` | `229ca0da` (repo HEAD `82d02ec5` was newer, not deployed) | server/cli/broker `98d5815c613b`; desktop app `95566d02` (`v2.4.63 · b2113`) |
| Load average | 11.97–17.55 (`cargo test` + 7 read-only agents running) | 2.63 / 3.60 / 4.00 (up to 4.96 during CPU windows) | 4.59 / 5.16 / 5.63 |
| Server uptime / app uptime | 61 min / 65 min | 9.6 h / 9.7 h | 71 min / 7 min (freshly deployed `95566d02`) |
| tmux | 22 sessions, 24 panes | 40 sessions, 42 panes | 61 sessions, 62 panes |
| Agent CLIs alive | 13 | 11 (9 `claude`, 2 `codex`) | 55 active agent CLIs |
| Swap in use (whole host) | 18,410 of 18,431 MB | 18,405 of 18,431 MB | 13,777 of 18,431 MiB (ComandOS + tmux: 556 kB) |

Machine: 28 logical CPUs, 96,216 MiB of RAM (`free -m`), NVIDIA RTX 2000 Ada Laptop GPU (8,188 MiB VRAM), Linux 6.8.0-149, tmux 3.2a.

## 1. Method and plain-language glossary

All samples are read-only: `/proc` reads, `nvidia-smi`, and `GET` requests to loopback. Nothing was restarted for the measurement.

```sh
P=$(systemctl --user show -p MainPID --value cc-dash.service)   # also: cc-app, cc-notifyd, comandos-broker-v2, comandos-voice-gpu
grep -E '^(VmRSS|VmHWM|VmSwap|Threads):' /proc/$P/status         # memory in kB, threads
awk '/^Pss:/{print $2}' /proc/$P/smaps_rollup                     # PSS in kB
ps -o etimes= -p $P                                               # uptime in seconds
awk '{print $14+$15}' /proc/$P/stat; date +%s.%N                  # CPU ticks; run twice, CLK_TCK=100
nvidia-smi --query-compute-apps=process_name,used_memory --format=csv,noheader
for i in $(seq 15); do curl -s -o /dev/null -w '%{time_total} %{http_code} %{size_download}\n' http://127.0.0.1:4777/state; done
stat -c '%s %n' ~/.local/share/comandos/releases/current/comandos # sizes; du -sb for the Flutter bundle
```

What each metric means in plain terms:

| Term | Plain-language meaning | Why it matters |
|---|---|---|
| **RSS** (`VmRSS`) | Physical RAM mapped by a process right now, counting shared OS libraries in full for every process that loads them. | Good for checking a single process ceiling, but double-counts shared libraries if you sum processes. |
| **PSS** (Proportional Set Size) | Private RAM of a process plus its fair share (`1/N`) of shared libraries. | The honest number for "how much real RAM does the whole stack take?", because PSS adds cleanly across processes. |
| **HWM** (`VmHWM`) | High-water mark: peak RSS reached since the process started. | Reveals temporary spikes (e.g. a cold import or large JSON parse) that already subsided. |
| **Swap** (`VmSwap`) | Memory pages pushed out of RAM onto disk swap. | High swap on a hot process causes visible stutter; `0 kB` means everything sits in fast RAM. |
| **VRAM (idle)** | GPU memory reserved when no voice request is running. | Keeps the GPU free for local models, games, or rendering when you are not dictating or playing TTS. |
| **CPU % (1 core vs host)** | `(ticks_B − ticks_A) / CLK_TCK / seconds`. `100%` = one full logical core; dividing by 28 gives share of the whole machine. | Tells you whether background polling burns battery or steals cores from your coding agents. |
| **p50 / p95 latency** | `p50` (median) is the typical response time; `p95` is the worst 1-in-20 tail response. | `p50` shows everyday snappy feel; `p95` catches cache rebuilds and SQLite lock stalls. |

Memory is reported in `/proc` kB (`1 kB = 1,024 bytes`) with MiB in parentheses. Earlier historical figures keep the unit written by their source. Three dates are kept side by side so the progression from `12-23` / `12-24` (before the performance pass) to `12-28` (after) stays auditable.

## 2. Memory per process (Rust + Flutter)

| Process | Date | Uptime | RSS kB | HWM kB | PSS kB | Swap kB | Threads |
|---|---|---|---|---|---|---|---|
| Server, `comandos dash` (`cc-dash.service`) | 12-23 | 61 min | 686,480 (670 MiB) | 702,032 (686 MiB) | 678,238 (662 MiB) | 0 | 15 |
| | 12-24 | 9.6 h | 683,604 (668 MiB) | 1,105,272 (1,079 MiB) | 679,422 (663 MiB) | 0 | 11 |
| | **12-28** | **71 min** | **100,584 (98 MiB)** | **105,956 (103 MiB)** | **90,702 (89 MiB)** | **0** | **11** |
| Desktop app, Flutter (`comandos_desktop`) | 12-23 | 65 min | 267,692 (261 MiB) | 317,916 (310 MiB) | 173,057 (169 MiB) | 0 | 69 |
| | 12-24 | 9.7 h | 271,064 (265 MiB) | 271,064 (265 MiB) | 179,931 (176 MiB) | 0 | 66 |
| | **12-28** | **7 min** | **284,108 (277 MiB)** | **292,968 (286 MiB)** | **204,300 (200 MiB)** | **0** | **68** |
| `comandos-notifyd` | 12-23 | 61 min | 43,116 (42 MiB) | 43,116 (42 MiB) | 13,523 (13 MiB) | 0 | 7 |
| | 12-24 | 9.6 h | 43,096 (42 MiB) | 43,096 (42 MiB) | 13,365 (13 MiB) | 0 | 7 |
| | **12-28** | **3.9 days** | **39,568 (39 MiB)** | **42,784 (42 MiB)** | **12,086 (12 MiB)** | **556** | **8** |
| MCP broker (`comandos-broker-v2`) | 12-23 | 46.2 h | 16,436 (16 MiB) | 21,664 (21 MiB) | 11,871 (12 MiB) | 0 | 1 |
| | 12-24 | 56.5 h | 16,884 (16 MiB) | 21,664 (21 MiB) | 12,324 (12 MiB) | 0 | 1 |
| | **12-28** | **71 min** | **16,192 (16 MiB)** | **17,464 (17 MiB)** | **7,691 (8 MiB)** | **0** | **1** |
| Voice gateway (`comandos-voice-gpu`, idle) | **12-28** | **71 min** | **55,360 (54 MiB)** | **59,240 (58 MiB)** | **51,478 (50 MiB)** | **0** | **30** |
| tmux server (`/usr/bin/tmux`, 61 sessions on 12-28) | 12-23 | 12.9 days | 5,144,256 (5,024 MiB) | 5,231,764 (5,109 MiB) | 5,141,306 (5,021 MiB) | 1,885,192 | 1 |
| | 12-24 | 13.4 days | 5,069,980 (4,951 MiB) | 5,231,764 (5,109 MiB) | 5,067,767 (4,949 MiB) | 1,959,936 | 1 |
| | **12-28** | **72 min** | **21,000 (21 MiB)** | **21,000 (21 MiB)** | **18,846 (18 MiB)** | **0** | **1** |
| **Total ComandOS + tmux stack (12-28, 61 sessions)** | **12-28** | — | **516,812 (505 MiB)** | — | **385,103 (376 MiB)** | **556** | — |

Notes:

- **Server (`cc-dash`) dropped 7.5× in PSS (`663 MiB → 89 MiB`).** Offloading local speech inference to the on-demand `comandos-voice-gpu` gateway, replacing full-table notification scans with incremental SQL + unread caching, adding read indexes and byte-offset JSONL cursors for usage imports, and running with `GLIBC_TUNABLES=glibc.malloc.mmap_threshold=131072:glibc.malloc.arena_max=2` eliminated the 561 MB resident anonymous block and kept HWM at `103 MiB`.
- **`tmux: server` dropped from `~6.86 GiB` (PSS + swap) to `18 MiB` PSS (`0` swap) while holding 61 sessions / 62 panes.** Live inspection before the clean restart proved that of `4,050 MiB` then held by `tmux`, only `96.1 MiB` was scrollback (`history_bytes`) and `~3,954 MiB` was 17-day `glibc malloc` arena fragmentation. Adding a `tmux.service` drop-in with `GLIBC_TUNABLES` (immediately stripped from tmux's global environment via `set-environment -g -r GLIBC_TUNABLES` so child shells never inherit it), lowering `history-limit` to `15000`, and restarting cleanly via `scripts/comandos-clean-restart` brought `tmux` to `18.4 MiB` PSS. Repeat measurement after 7+ days of uptime is still needed to confirm long-horizon flatness.
- **Voice GPU idle VRAM is `0 MiB`.** `comandos-voice-gpu` (`scripts/comandos-voice-gpu.py`) runs as a lightweight loopback gateway (`50 MiB` PSS, `0 MiB` VRAM). On a `/tts` or `/stt` request it spawns a managed CUDA worker (`127.0.0.1:4783`), serves the request (smoke-tested cold `/tts`: `2.98 s`, cold `/stt`: `4.72 s`), and terminates the worker after 15 minutes of inactivity (`VOICE_GPU_IDLE_SEC=900`), returning 100% of GPU VRAM to the OS.
- **Desktop app (`cc-app`).** On 12-28 `cc-app` was freshly restarted 7 minutes before sampling (`200 MiB` PSS, `277 MiB` RSS) with 61 sessions in the sidebar and 4-surface LRU cap. A 24-hour soak check should be repeated after longer uptime.

## 3. CPU

Percentage of one logical CPU (machine has 28 logical CPUs).

| Date | Window | Server | App | notifyd | broker | voice-gpu | tmux | Whole-host % (28 CPUs) | Note |
|---|---|---|---|---|---|---|---|---|---|
| 12-23 | 10.0 s | 92.5 | 5.9 | 0.0 | — | — | 1.7 | 3.58% | Right after 165 `curl` requests from measurer |
| 12-23 | 8.4 s | 7.6 | 8.0 | 0.0 | — | — | 1.2 | 0.60% | No measurer requests; load 12–17.5 |
| 12-24 | 6.3 s | 5.2 | 1.3 | 0.0 | — | — | 0.8 | 0.26% | Quiet; load ~3; 11 CLIs |
| 12-24 | 264.7 s | 9.3 | 0.9 | 0.0 | — | — | 1.1 | 0.40% | Load 2.9–5.0; 11 CLIs working |
| **12-28** | **5.0 s** | **6.19** | **4.40** | **0.00** | **0.00** | **0.20** | **3.66** | **0.52%** | **Active desktop; 61 tmux sessions / 55 CLIs; load 4.59** |

None of these is an idle figure: on 12-28, **55 agent CLIs** were alive across 62 panes while the desktop window was active. When the desktop window loses focus, `AppVisibility.focused` backs off client polling by `3×` and immediately pokes on focus regain.

## 4. Local HTTP latency

`http://127.0.0.1:4777`, milliseconds (12-28: 15 warm sequential samples per route).

| Route | Date | n | HTTP | Bytes | p50 (ms) | p95 (ms) | max (ms) | Change vs 12-24 |
|---|---|---|---|---|---|---|---|---|
| `/state` | 12-24 | 20 | 200 | 1,122,438 | 1.3 | 42.9 | 150.1 | — |
| | **12-28** | **15** | **200** | **1,236,009** | **0.7** | **2.0** | **2.0** | **1.9× faster p50** |
| `/tabs` | 12-24 | 20 | 200 | 2,241 | 5.3 | 6.0 | 6.1 | — |
| | **12-28** | **15** | **200** | **4,574** | **5.8** | **11.4** | **11.4** | similar (61 vs 40 sessions) |
| `/prefs` | 12-24 | 20 | 200 | 1,728 | 0.8 | 1.2 | 1.3 | — |
| | **12-28** | **15** | **200** | **1,730** | **1.1** | **1.2** | **1.2** | flat |
| `/accounts` | 12-24 | 20 | 200 | 559 | 15.3 | 19.3 | 21.4 | — |
| | **12-28** | **15** | **200** | **719** | **17.0** | **22.4** | **22.4** | flat |
| `/usage/state` | 12-24 | 20 | 200 | 287,859 | 157.5 | 264.2 | 2,420.5 | — |
| | **12-28** | **15** | **200** | **473,024** | **30.9** | **767.0** | **767.0** | **5.1× faster p50** |
| `/notifs/count` | 12-24 | 20 | 200 | 16 | 349.6 | 475.5 | 987.8 | — |
| | **12-28** | **15** | **200** | **16** | **10.2** | **14.7** | **14.7** | **34× faster (regression fixed)** |
| `/notices?limit=20` | 12-24 | 5 | 200 | 7,144 | 334.5 | — | 417.9 | — |
| | **12-28** | **15** | **200** | **7,107** | **12.6** | **15.4** | **15.4** | **26× faster (regression fixed)** |
| `/notices/watch` | **12-28** | **15** | **200** | **83,950** | **9.5** | **13.0** | **13.0** | down from ~650 ms before cache |
| `/api/system-health` | 12-24 | 5 | 200 | 10,813 | 1.9 | — | 1,372.4 | — |
| | **12-28** | **15** | **200** | **32,277** | **3.7** | **4.7** | **4.7** | steady |
| `/app/version` | **12-28** | **15** | **200** | **247** | **0.6** | **0.9** | **0.9** | new (30 s cache) |
| `/` (web dashboard) | 12-24 | 3 | 200 | 211,204 | 6.2 | — | 8.8 | — |
| | **12-28** | **15** | **200** | **216,306** | **5.8** | **10.1** | **10.1** | flat |
| `/web/status` | 12-24 | 3 | 200 | 883 | 2.3 | — | 2.9 | — |
| | **12-28** | **15** | **200** | **894** | **1.6** | **1.9** | **1.9** | faster |

- `/state` uses a 1,200 ms cache (`TTL_MS` in `crates/comandos-server/src/dash/native/states/cache.rs`).
- `/notifs/count`, `/notices`, and `/notices/watch` previously scanned ~92 MB of raw notification JSON in SQLite on every call (`each_notice`). Replacing that path with indexed SQL + an incremental `NoticeUnreadCache` eliminated the 350–650 ms stall and dropped the `comandos-state` worker thread from `42–97%` CPU down to `< 1%`.
- `/usage/state` dropped from `157.5 ms` to `30.9 ms` p50 via additive read indexes (`idx_usage_interactions_started`, `idx_usage_interactions_agent_session`) and incremental byte-offset cursors for append-only Claude/Grok transcripts plus `ImportSeen` skip for unchanged `opencode.db`. A single cold cache refresh still produced a `767.0 ms` tail sample (down from `2,420.5 ms` max on 12-24).

## 5. Sizes

| Artifact | 2026-12-23 (`7b0a7362`) | 2026-12-24 (`229ca0da`) | 2026-12-28 (`95566d02` / `98d5815c613b`) | Earlier figure |
|---|---|---|---|---|
| `comandos` (CLI + server), bytes | 50,390,616 | 50,475,704 | 51,663,032 (49.27 MiB) | 12,030,744 (2026-10-04); 44,315,576 (2026-10-07) |
| `comandos-notifyd`, bytes | 1,015,136 | 1,015,808 | 1,088,648 (1.04 MiB) | 949,352 (2026-10-07) |
| Flutter Linux bundle | 51 MB (`du -sh`) | 53,171,894 bytes | 53,556,918 bytes (51.08 MiB) | none |
| APK arm64-v8a (`--split-per-abi`) | 73,435,784 | 75,685,277 | **26,080,602 bytes (24.87 MiB)** | none |
| APK universal (`app-release.apk`) | 93,258,265 | 93,258,265 | not rebuilt on 12-28 | none |

The 12-28 `arm64-v8a` APK (`24.87 MiB`) is built with `--split-per-abi` and contains 100% native Flutter views (zero WebView panels for Settings, Remote QR, Servers, or News).

## 6. Honest comparison against the Python + WebKit2/GTK3 baseline

"Today" is 2026-12-28 unless another date is noted. The Python stack no longer runs, so its figures come from recorded historical measurements.

| Metric | Today (2026-12-28, Rust + Flutter) | Earlier figure (Python + WebKit2/GTK3) | Source | Comparable? |
|---|---|---|---|---|
| Desktop app memory, RSS | 284,108 kB (277 MiB), 1 process (7 min uptime; 265 MiB at 9.7 h on 12-24) | 1,161 MB in 3 processes (Python 130, WebKit web 146, WebKit net 885), 22.5 h | `docs/superpowers/plans/2026-10-04-fase-4-app-gtk.md:176-183` | Partly: uptimes differ, but ~4.2× lower RSS |
| Desktop app memory, PSS | 204,300 kB (200 MiB) | none for Python | — | No earlier figure |
| Desktop app threads | 68 | 159 (84 + 63 + 12) | same file | Yes (~2.3× fewer) |
| Server memory, PSS | **90,702 kB (89 MiB)** at 71 min (down from 663 MiB on 12-24) | Python: 389 MiB at 2 min, 688 MiB at 4 h (2026-10-04) | `docs/verification/cutover-dash.md:211,427-428` | Yes: **~7.7× lighter** than 4 h Python |
| Notification daemon, RSS / PSS | 39,568 kB (39 MiB) / 12,086 kB (12 MiB) at 3.9 days | Python: "around 41 MB" RSS | `docs/verification/cutover-notifyd.md:147,292` | RSS flat (shared GTK 3 libs); PSS is 12 MiB |
| `GET /state` latency | p50 0.7 ms, p95 2.0 ms (1.24 MB, live, cached) | Python: p50 171, p95 276, p99 534 ms (isolated stack) | `docs/verification/cutover-dash.md:1171-1173` | No: different method |
| `GET /notifs/count` latency | **p50 10.2 ms**, p95 14.7 ms (was 349.6 ms on 12-24) | 30 ms, live, 2026-10-04 (single figure) | `docs/verification/cutover-dash.md:424` | Yes: **~3× faster** than baseline, 34× faster than 12-24 |
| `GET /notices?limit=20` latency | **p50 12.6 ms**, p95 15.4 ms (was 334.5 ms on 12-24) | 33 ms, live, 2026-10-04 | same line | Yes: **~2.6× faster** than baseline |
| `GET /usage/state` latency | p50 30.9 ms, p95 767.0 ms (473 kB, live) | Python 144 / 733 / 805 ms (isolated stack) | `docs/verification/cutover-dash.md:1758-1763` | No: different method and much larger live DB |
| Desktop app CPU | 4.40% active (61 sessions); 0.9–1.3% quiet (12-24) | 5.2–5.7% (31 pane identities, 2026-09-14) | `docs/audits/2026-09-14-desktop-performance.md:15` | Partly: different load and pane count |
| MCP broker daemon | 1 daemon (`7.5 MiB` PSS) | 320 Python proxies, 14,117 MiB PSS (2026-10-04) | `docs/verification/cutover-ext.md:46` | Order of magnitude only |
| `tmux` server memory | **18.4 MiB PSS, 0 swap** (61 sessions, 72 min uptime, `GLIBC_TUNABLES`) | 4,949 MiB PSS + 1,914 MiB swap (40 sessions, 13.4 days on 12-24) | Section 2 above | Needs 7+ day re-check to prove long-term plateau |
| Hook latency | not re-measured on 12-28 | `Stop`: bash 382.9 ms → Rust 27.3 ms (2026-10-04); with mirror: 57–93 ms (2026-10-07) | `docs/verification/hook-claude-parity.md:62-63`; `cutover-estado.md:27,37` | No current figure |
| Time to first window, key-to-screen latency, FPS, Android battery | not measured | never measured | — | No figure exists on either side |

## 7. Same-machine comparison against everyday apps (live, 2026-12-28)

To put `376 MiB` PSS in human terms, the same read-only script sampled the browsers running on the exact same machine at the exact same moment (`2026-12-28 16:12 CST`):

| Application (live on same host) | Processes | RSS | PSS (real proportional RAM) | Idle VRAM | Relative to ComandOS + tmux |
|---|---|---|---|---|---|
| **ComandOS full stack + `tmux` (61 sessions, 55 CLIs)** | **6** | **504.7 MiB** | **376.1 MiB** | **0 MiB** | **1.0×** |
| Google Chrome (open user session) | 32 | 5,331.2 MiB | 2,302.9 MiB | shared desktop | **6.1× heavier** |
| Brave Browser (open user session) | 25 | 5,007.0 MiB | 2,772.7 MiB | shared desktop | **7.4× heavier** |

Caveat: browsers render heavy web applications and JS VMs across dozens of tabs, while ComandOS is a native Rust + Flutter control plane managing terminal/agent sessions. The point of the comparison is scale: managing 61 persistent tmux workspaces and 55 live AI coding agents costs roughly **one-sixth to one-seventh the RAM of a single browser window** — precisely because ComandOS avoids Chromium/Electron/WebKit entirely in its desktop and Android clients.

## 8. Findings (updated 2026-12-28)

1. **Resolved — Rust server memory (`663 MiB → 89 MiB` PSS).** The 12-24 suspicion about the resident Whisper model was confirmed and solved by moving local voice inference to an on-demand CUDA gateway (`comandos-voice-gpu`, `50 MiB` PSS, `0 MiB` idle VRAM). `cc-dash` is now **7.7× lighter** than the 4-hour Python server baseline (`688 MiB`).
2. **Resolved — `/notifs/count` and `/notices` regression (`349.6 ms → 10.2 ms` p50).** Replacing the 92 MB full-table JSON scan with indexed SQL + incremental unread cache cut latency by **34×** (`/notifs/count`) and **26×** (`/notices?limit=20`), and dropped the hot `comandos-state` thread from `42–97%` CPU to `< 1%`.
3. **Resolved — `tmux` 5–7 GiB RAM + swap bloat (`~6.86 GiB → 18.4 MiB` PSS, `0` swap).** Root-caused to multi-week `glibc malloc` arena fragmentation rather than scrollback size; mitigated with `GLIBC_TUNABLES` on `tmux.service` (unexported to child shells), `history-limit 15000`, and `scripts/comandos-clean-restart`. Needs a 7+ day soak sample to verify steady-state growth stays flat.
4. **Resolved — Stale deleted broker binary.** `comandos-broker-v2` now runs the live release binary (`98d5815c613b`) at `7.5 MiB` PSS.
5. **Resolved — Oversized Android APK (`75.69 MB → 24.87 MiB`).** Building with `--split-per-abi` and replacing all remaining in-app WebView panels (Settings, Remote QR, Servers, News) with native Flutter routes shrunk the arm64 APK by **3×**.
6. **Still open — `/usage/state` cold tail (`p95 767.0 ms`).** Median dropped 5.1× (`157.5 ms → 30.9 ms`), but cache expiry still triggers one ~767 ms rebuild across the live usage SQLite database.
7. **Unchanged — `notifyd` RSS (`39 MiB`, PSS `12 MiB`).** Still links GTK 3 for floating desktop popups, so shared file-backed pages keep RSS near ~40 MiB even though private/proportional footprint is only 12 MiB.

## 9. Never measured

- Time from launch to a visible window (target ≤ 600 ms in Phase 4 plan; never timed).
- Key-to-screen latency in the terminal (VTE or Flutter `xterm`).
- Frame rate (FPS) of the Flutter app on desktop or Android.
- Battery drain on Android.
- Hook latency on the current release (last measured 2026-10-04 and 2026-10-07; skipped on live host because the benchmark writes state).
- True zero-agent idle CPU (every run had 11 to 55 live agent CLIs).
- Multi-day soak of `tmux` under `GLIBC_TUNABLES` and `cc-app` after 24+ hours of continuous use.

## 10. Old numbers still in the repo that no longer hold

| Number | Where it lives | Why it no longer holds |
|---|---|---|
| Rust front "4.8 MiB" against Python "389 MiB" | `docs/verification/cutover-dash.md:211` | That front was a reverse proxy that forwarded everything to Python |
| Rust server "40–42 MiB and 4–5 threads" | `docs/verification/cutover-dash.md:1337` | Measured on 2026-10-05 when Python still ran behind it. Today: 89 MiB PSS, 11 threads |
| Hooks at "4 ms per call" | `docs/verification/cutover-hooks.md:58` | With the state mirror the median was 57–93 ms on 2026-10-07 (`docs/verification/cutover-estado.md:27,37`) |
| "The same amount in Rust will take ≈ 1,850 MiB" | `docs/verification/cutover-ext.md:47` | A projection (320 × a fixture's PSS), not a measurement |
| App 163.721 MB / WebKit 355.946 MB / Network 55.284 MB | `docs/verification/cutover-estado.md:88-92` | Deleted Rust GTK app in a VM with software rendering |
| `baseline_cpu_percent`: app 100.6, server 124.0 | `docs/verification/2026-10-08-rust-live-regressions.json:117-119` | Buggy Rust app, not the Python baseline; marked approximate |
| `cc-dash` Python "1.47 GB" / "1.59 GB (peak 1.99 GB)" | `docs/superpowers/specs/2026-10-04-comandos-rust-complete-design.md:110,277` | No method; RSS or PSS not stated |
| Python proxy "72 MB × 232", savings "≈ 28 GB", binary "~10 MB" | same file, lines 177, 182 and 81 | Estimates/targets; real `comandos` binary is 49.27 MiB |
| "≈ 20 GB of MCP today" | `docs/verification/fase-0-1-pendientes.md:80` | No method; measured snapshot was 14,117 MiB PSS |
| Core micro-benchmark: 0.15 s → 0.07 s CPU, 9,632 → 1,792 KiB | `docs/rust-migration.md:85-95` | JSONL adapter only; not server or app performance |
| `rss.jsonl` as the "system baseline" | `docs/verification/rss.jsonl` | Two rows, both for a proxy over a fake upstream |

## 11. Raw data and historical sources

- **2026-12-28 live capture:** [verification/2026-12-28-benchmarks-raw.txt](verification/2026-12-28-benchmarks-raw.txt)
- **2026-12-24 live capture (pre-optimization baseline):** [verification/2026-12-24-benchmarks-raw.txt](verification/2026-12-24-benchmarks-raw.txt)

Historical sources cited above:

- [verification/cutover-dash.md](verification/cutover-dash.md), [verification/cutover-notifyd.md](verification/cutover-notifyd.md), [verification/cutover-ext.md](verification/cutover-ext.md), [verification/cutover-hooks.md](verification/cutover-hooks.md), [verification/cutover-estado.md](verification/cutover-estado.md)
- [verification/hook-claude-parity.md](verification/hook-claude-parity.md), [verification/fase-0-1-pendientes.md](verification/fase-0-1-pendientes.md), [verification/rss.jsonl](verification/rss.jsonl)
- [verification/2026-10-08-rust-followup.json](verification/2026-10-08-rust-followup.json), [verification/2026-10-08-rust-live-regressions.json](verification/2026-10-08-rust-live-regressions.json), [verification/native-functional-close-20261007.json](verification/native-functional-close-20261007.json)
- [audits/2026-09-14-desktop-performance.md](audits/2026-09-14-desktop-performance.md), [rust-migration.md](rust-migration.md)
- [superpowers/plans/2026-10-04-fase-4-app-gtk.md](superpowers/plans/2026-10-04-fase-4-app-gtk.md), [superpowers/specs/2026-10-04-comandos-rust-complete-design.md](superpowers/specs/2026-10-04-comandos-rust-complete-design.md)
