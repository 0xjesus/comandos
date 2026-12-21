#!/usr/bin/env python3
"""Multi-provider token telemetry and harness overhead audit (0 LLM tokens).

Uses Python 3 standard library only. Auto-discovers local agent directories
under $HOME (or --home) with zero hardcoded account or personal paths.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sqlite3
import subprocess
import sys
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1

_SLEEP_CMD_RE = re.compile(r"^\s*sleep\s+\d+(?:\.\d+)?(?:\s*(?:&&|;|\|\||$))", re.IGNORECASE)
_TOML_MCP_SECTION_RE = re.compile(r"^\s*\[mcp_servers\.([^\.\]\s]+)\]\s*$")
_TOML_COMMAND_RE = re.compile(r'^\s*(?:command|args)\s*=\s*(.+)$')


def _now_utc() -> datetime:
    return datetime.now(timezone.utc)


def _format_num(n: float | int) -> str:
    if isinstance(n, float):
        return f"{n:,.1f}"
    return f"{n:,}"


def _format_tokens_short(n: int | float) -> str:
    val = float(n)
    if abs(val) >= 1e9:
        return f"{val / 1e9:.2f}B"
    if abs(val) >= 1e6:
        return f"{val / 1e6:.2f}M"
    if abs(val) >= 1e3:
        return f"{val / 1e3:.1f}k"
    return f"{int(round(val))}"


def _count_skills(skills_dir: Path) -> int:
    if not skills_dir.is_dir():
        return 0
    count = 0
    try:
        for entry in skills_dir.iterdir():
            name = entry.name
            if name.startswith(".") or name.endswith(".lock"):
                continue
            if entry.is_dir() or (entry.is_file() and name.endswith(".md")):
                count += 1
    except OSError:
        return 0
    return count


def _strip_jsonc_comments(text: str) -> str:
    out: list[str] = []
    in_str = False
    escape = False
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str:
            out.append(ch)
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            out.append(ch)
            i += 1
        elif ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
        elif ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            while i + 1 < n and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def _inspect_json_mcp(path: Path, key: str = "mcpServers") -> dict[str, Any]:
    if not path.is_file():
        return {"config_exists": False, "server_count": 0, "uses_hub": False, "direct_servers": 0}
    try:
        raw = path.read_text(encoding="utf-8", errors="ignore")
        if path.suffix == ".jsonc":
            raw = _strip_jsonc_comments(raw)
        data = json.loads(raw)
    except Exception:
        return {"config_exists": True, "server_count": 0, "uses_hub": False, "direct_servers": 0, "parse_error": True}

    servers = data.get(key)
    if not isinstance(servers, dict):
        return {"config_exists": True, "server_count": 0, "uses_hub": False, "direct_servers": 0}

    uses_hub = False
    active_count = 0
    direct_count = 0
    for name, cfg in servers.items():
        if isinstance(cfg, dict) and cfg.get("disabled") is True:
            continue
        if isinstance(cfg, dict) and cfg.get("enabled") is False:
            continue
        active_count += 1
        cfg_text = json.dumps(cfg) if isinstance(cfg, dict) else str(cfg)
        is_hub = (
            name == "comandos"
            or ("cc-extensions" in cfg_text and '"hub"' in cfg_text)
            or ("comandos" in cfg_text and '"hub"' in cfg_text)
        )
        if is_hub:
            uses_hub = True
        else:
            direct_count += 1

    return {
        "config_exists": True,
        "server_count": active_count,
        "uses_hub": uses_hub,
        "direct_servers": direct_count,
    }


def _inspect_toml_mcp(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {"config_exists": False, "server_count": 0, "uses_hub": False, "direct_servers": 0}
    try:
        lines = path.read_text(encoding="utf-8", errors="ignore").splitlines()
    except OSError:
        return {"config_exists": False, "server_count": 0, "uses_hub": False, "direct_servers": 0}

    servers: dict[str, list[str]] = {}
    current: str | None = None
    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        m = _TOML_MCP_SECTION_RE.match(stripped)
        if m:
            current = m.group(1)
            servers.setdefault(current, [])
            continue
        if stripped.startswith("["):
            # Sub-table or unrelated table
            if not stripped.startswith("[mcp_servers."):
                current = None
            continue
        if current is not None and _TOML_COMMAND_RE.match(stripped):
            servers[current].append(stripped)

    uses_hub = False
    direct_count = 0
    for name, body in servers.items():
        joined = " ".join(body)
        is_hub = name == "comandos" or ("cc-extensions" in joined and "hub" in joined)
        if is_hub:
            uses_hub = True
        else:
            direct_count += 1

    return {
        "config_exists": True,
        "server_count": len(servers),
        "uses_hub": uses_hub,
        "direct_servers": direct_count,
    }


def discover_claude_accounts(home: Path) -> list[dict[str, Any]]:
    accounts: list[dict[str, Any]] = []
    main_dir = home / ".claude"
    if (main_dir / "projects").is_dir() or (home / ".claude.json").is_file():
        accounts.append(
            {
                "name": "main",
                "projects_dir": main_dir / "projects",
                "config_path": home / ".claude.json",
                "skills_dir": main_dir / "skills",
            }
        )

    accts_root = home / ".claude-accounts"
    if accts_root.is_dir():
        try:
            entries = sorted(accts_root.iterdir(), key=lambda p: p.name)
        except OSError:
            entries = []
        for entry in entries:
            name = entry.name
            if name.startswith(".") or name.endswith(".lock") or not entry.is_dir():
                continue
            accounts.append(
                {
                    "name": name,
                    "projects_dir": entry / "projects",
                    "config_path": entry / ".claude.json",
                    "skills_dir": entry / "skills",
                }
            )
    return accounts


def _is_subagent_path(path: Path) -> bool:
    return "subagents" in path.parts


def audit_claude(home: Path, days: int, now: datetime | None = None) -> dict[str, Any]:
    now_dt = now or _now_utc()
    cutoff_dt = now_dt - timedelta(days=days)
    cutoff_iso = cutoff_dt.strftime("%Y-%m-%dT%H:%M:%S")
    cutoff_ts = cutoff_dt.timestamp()

    accounts = discover_claude_accounts(home)

    # Deduplicated API calls keyed by message.id -> dict
    calls: dict[str, dict[str, Any]] = {}
    seen_tool_ids: set[str] = set()
    sleep_bash_calls = 0
    take_screenshot_calls = 0
    read_capturas_calls = 0
    turn1_samples: dict[str, list[int]] = defaultdict(list)

    account_mcp: dict[str, dict[str, Any]] = {}
    account_skills: dict[str, int] = {}

    for acct in accounts:
        acct_name = acct["name"]
        account_mcp[acct_name] = _inspect_json_mcp(acct["config_path"], "mcpServers")
        account_skills[acct_name] = _count_skills(acct["skills_dir"])

        proj_dir: Path = acct["projects_dir"]
        if not proj_dir.is_dir():
            continue

        for root, _, filenames in os.walk(proj_dir):
            root_path = Path(root)
            is_subagent = _is_subagent_path(root_path)
            for fn in filenames:
                if not fn.endswith(".jsonl"):
                    continue
                fp = root_path / fn
                try:
                    if fp.stat().st_mtime < cutoff_ts:
                        continue
                except OSError:
                    continue

                first_session_msg: tuple[str, int] | None = None
                try:
                    with fp.open("r", encoding="utf-8", errors="ignore") as fh:
                        for line in fh:
                            if '"usage"' not in line and '"tool_use"' not in line:
                                continue
                            try:
                                rec = json.loads(line)
                            except json.JSONDecodeError:
                                continue
                            if not isinstance(rec, dict):
                                continue

                            ts = rec.get("timestamp")
                            ts_str = ts if isinstance(ts, str) else ""
                            in_window = not ts_str or ts_str >= cutoff_iso

                            msg = rec.get("message")
                            if not isinstance(msg, dict):
                                continue

                            mid = msg.get("id")
                            usage = msg.get("usage")
                            if isinstance(usage, dict):
                                inp = int(usage.get("input_tokens") or 0)
                                cc = int(usage.get("cache_creation_input_tokens") or 0)
                                cr = int(usage.get("cache_read_input_tokens") or 0)
                                out = int(usage.get("output_tokens") or 0)
                                ctx = inp + cc + cr

                                if ctx > 0 and not is_subagent and first_session_msg is None:
                                    first_session_msg = (ts_str, ctx)

                                if in_window and ctx > 0:
                                    call_key = str(mid) if mid else f"{fp}:{ts_str}:{ctx}:{out}"
                                    prev = calls.get(call_key)
                                    model = str(msg.get("model") or "unknown")
                                    if prev is None:
                                        calls[call_key] = {
                                            "ctx": ctx,
                                            "out": out,
                                            "model": model,
                                            "account": acct_name,
                                        }
                                    else:
                                        if ctx > prev["ctx"]:
                                            prev["ctx"] = ctx
                                        if out > prev["out"]:
                                            prev["out"] = out
                                        if prev["model"] == "unknown" and model != "unknown":
                                            prev["model"] = model

                            if not in_window:
                                continue

                            content = msg.get("content")
                            if isinstance(content, list):
                                for blk in content:
                                    if not isinstance(blk, dict) or blk.get("type") != "tool_use":
                                        continue
                                    tid = blk.get("id")
                                    if tid:
                                        tid_s = str(tid)
                                        if tid_s in seen_tool_ids:
                                            continue
                                        seen_tool_ids.add(tid_s)
                                    name = str(blk.get("name") or "")
                                    tool_inp = blk.get("input")
                                    if name == "Bash" and isinstance(tool_inp, dict):
                                        cmd = str(tool_inp.get("command") or "")
                                        if _SLEEP_CMD_RE.match(cmd):
                                            sleep_bash_calls += 1
                                    elif "take_screenshot" in name:
                                        take_screenshot_calls += 1
                                    elif name == "Read" and isinstance(tool_inp, dict):
                                        fpath = str(tool_inp.get("file_path") or "")
                                        if "capturas" in fpath:
                                            read_capturas_calls += 1
                except OSError:
                    continue

                if first_session_msg is not None:
                    first_ts, first_ctx = first_session_msg
                    if not first_ts or first_ts >= cutoff_iso:
                        turn1_samples[acct_name].append(first_ctx)

    unique_calls = len(calls)
    total_ctx = sum(v["ctx"] for v in calls.values())
    total_out = sum(v["out"] for v in calls.values())
    avg_ctx = (total_ctx / unique_calls) if unique_calls else 0.0

    gt_100k = sum(1 for v in calls.values() if v["ctx"] > 100_000)
    gt_150k = sum(1 for v in calls.values() if v["ctx"] > 150_000)
    gt_250k = sum(1 for v in calls.values() if v["ctx"] > 250_000)

    def _pct(part: int, whole: int) -> float:
        return round((100.0 * part / whole), 2) if whole else 0.0

    model_buckets: dict[str, dict[str, int]] = defaultdict(lambda: {"calls": 0, "ctx": 0})
    acct_buckets: dict[str, dict[str, int]] = defaultdict(lambda: {"calls": 0, "ctx": 0, "gt_150k": 0})
    for item in calls.values():
        m = model_buckets[item["model"]]
        m["calls"] += 1
        m["ctx"] += item["ctx"]

        a = acct_buckets[item["account"]]
        a["calls"] += 1
        a["ctx"] += item["ctx"]
        if item["ctx"] > 150_000:
            a["gt_150k"] += 1

    by_model: dict[str, dict[str, Any]] = {}
    for model, stats in sorted(model_buckets.items(), key=lambda kv: kv[1]["calls"], reverse=True):
        c = stats["calls"]
        by_model[model] = {
            "calls": c,
            "pct": _pct(c, unique_calls),
            "total_context_tokens": stats["ctx"],
            "avg_context_tokens": round(stats["ctx"] / c, 1) if c else 0.0,
        }

    turn1_by_account: dict[str, dict[str, Any]] = {}
    all_turn1: list[int] = []
    for acct in accounts:
        name = acct["name"]
        samples = turn1_samples.get(name, [])
        all_turn1.extend(samples)
        turn1_by_account[name] = {
            "sessions": len(samples),
            "avg_tokens": round(sum(samples) / len(samples), 1) if samples else 0.0,
            "min_tokens": min(samples) if samples else 0,
            "max_tokens": max(samples) if samples else 0,
        }

    by_account: dict[str, dict[str, Any]] = {}
    for acct in accounts:
        name = acct["name"]
        st = acct_buckets.get(name, {"calls": 0, "ctx": 0, "gt_150k": 0})
        c = st["calls"]
        by_account[name] = {
            "calls": c,
            "total_context_tokens": st["ctx"],
            "avg_context_tokens": round(st["ctx"] / c, 1) if c else 0.0,
            "pct_gt_150k": _pct(st["gt_150k"], c),
            "turn1_avg_tokens": turn1_by_account[name]["avg_tokens"],
            "turn1_sessions": turn1_by_account[name]["sessions"],
        }

    return {
        "accounts_discovered": [a["name"] for a in accounts],
        "unique_calls": unique_calls,
        "total_context_tokens": total_ctx,
        "total_output_tokens": total_out,
        "avg_context_tokens": round(avg_ctx, 1),
        "calls_gt_100k": gt_100k,
        "calls_gt_150k": gt_150k,
        "calls_gt_250k": gt_250k,
        "pct_gt_100k": _pct(gt_100k, unique_calls),
        "pct_gt_150k": _pct(gt_150k, unique_calls),
        "pct_gt_250k": _pct(gt_250k, unique_calls),
        "turn1_avg_tokens": round(sum(all_turn1) / len(all_turn1), 1) if all_turn1 else 0.0,
        "turn1_sessions": len(all_turn1),
        "turn1_by_account": turn1_by_account,
        "by_model": by_model,
        "by_account": by_account,
        "sleep_bash_calls": sleep_bash_calls,
        "screenshots": {
            "total": take_screenshot_calls + read_capturas_calls,
            "take_screenshot_calls": take_screenshot_calls,
            "read_capturas_calls": read_capturas_calls,
        },
        "mcp_by_account": account_mcp,
        "skills_by_account": account_skills,
    }


def _count_recent_dirs(root: Path, cutoff_ts: float) -> tuple[int, int]:
    if not root.is_dir():
        return 0, 0
    total = 0
    recent = 0
    try:
        for entry in root.iterdir():
            if entry.name.startswith("."):
                continue
            total += 1
            try:
                if entry.stat().st_mtime >= cutoff_ts:
                    recent += 1
            except OSError:
                pass
    except OSError:
        return 0, 0
    return total, recent


def audit_other_clients(home: Path, days: int, now: datetime | None = None) -> dict[str, Any]:
    now_dt = now or _now_utc()
    cutoff_ts = (now_dt - timedelta(days=days)).timestamp()

    # AGY
    agy_brain = home / ".gemini" / "antigravity-cli" / "brain"
    agy_total, agy_recent = _count_recent_dirs(agy_brain, cutoff_ts)
    agy_mcp = _inspect_json_mcp(home / ".gemini" / "config" / "mcp_config.json", "mcpServers")
    agy_skills = _count_skills(home / ".gemini" / "config" / "skills")

    # Codex
    codex_dir = home / ".codex"
    codex_history_recent = 0
    codex_history_path = codex_dir / "history.jsonl"
    if codex_history_path.is_file():
        try:
            with codex_history_path.open("r", encoding="utf-8", errors="ignore") as fh:
                for line in fh:
                    try:
                        rec = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    ts = rec.get("ts")
                    if isinstance(ts, (int, float)) and ts >= cutoff_ts:
                        codex_history_recent += 1
        except OSError:
            pass

    codex_log_rows_recent = 0
    codex_sqlite = codex_dir / "logs_2.sqlite"
    if codex_sqlite.is_file():
        try:
            con = sqlite3.connect(f"file:{codex_sqlite}?mode=ro", uri=True)
            try:
                cur = con.execute("SELECT COUNT(*) FROM logs WHERE ts >= ?", (int(cutoff_ts),))
                row = cur.fetchone()
                if row:
                    codex_log_rows_recent = int(row[0])
            finally:
                con.close()
        except Exception:
            codex_log_rows_recent = -1

    codex_mcp = _inspect_toml_mcp(codex_dir / "config.toml")
    codex_skills = _count_skills(codex_dir / "skills")

    # Grok
    grok_dir = home / ".grok"
    grok_total, grok_recent = _count_recent_dirs(grok_dir / "sessions", cutoff_ts)
    grok_mcp = _inspect_toml_mcp(grok_dir / "config.toml")
    grok_skills = _count_skills(grok_dir / "skills")

    # OpenCode
    opencode_cfg_dir = home / ".config" / "opencode"
    opencode_cfg = opencode_cfg_dir / "opencode.json"
    if not opencode_cfg.is_file():
        opencode_cfg = opencode_cfg_dir / "opencode.jsonc"
    opencode_mcp = _inspect_json_mcp(opencode_cfg, "mcp")
    opencode_skills = _count_skills(opencode_cfg_dir / "skills")
    if opencode_skills == 0:
        opencode_skills = _count_skills(home / ".opencode" / "skills")

    # omp
    omp_agent = home / ".omp" / "agent"
    omp_total, omp_recent = _count_recent_dirs(omp_agent / "sessions", cutoff_ts)
    omp_mcp = _inspect_json_mcp(omp_agent / "mcp.json", "mcpServers")
    omp_skills = _count_skills(omp_agent / "skills")

    # muse
    muse_cfg_dir = home / ".config" / "muse"
    muse_mcp = _inspect_json_mcp(muse_cfg_dir / "settings.json", "mcpServers")
    muse_skills = _count_skills(muse_cfg_dir / "skills")
    if muse_skills == 0:
        muse_skills = _count_skills(home / ".muse" / "skills")

    return {
        "agy": {
            "installed": agy_brain.is_dir() or agy_mcp["config_exists"],
            "sessions_total": agy_total,
            "sessions_in_window": agy_recent,
            "mcp": agy_mcp,
            "skills_count": agy_skills,
        },
        "codex": {
            "installed": codex_dir.is_dir(),
            "history_entries_in_window": codex_history_recent,
            "sqlite_log_rows_in_window": codex_log_rows_recent,
            "mcp": codex_mcp,
            "skills_count": codex_skills,
        },
        "grok": {
            "installed": grok_dir.is_dir(),
            "session_dirs_total": grok_total,
            "session_dirs_in_window": grok_recent,
            "mcp": grok_mcp,
            "skills_count": grok_skills,
        },
        "opencode": {
            "installed": opencode_cfg_dir.is_dir() or (home / ".opencode").is_dir(),
            "mcp": opencode_mcp,
            "skills_count": opencode_skills,
        },
        "omp": {
            "installed": (home / ".omp").is_dir(),
            "session_dirs_total": omp_total,
            "session_dirs_in_window": omp_recent,
            "mcp": omp_mcp,
            "skills_count": omp_skills,
        },
        "muse": {
            "installed": muse_cfg_dir.is_dir() or (home / ".muse").is_dir(),
            "mcp": muse_mcp,
            "skills_count": muse_skills,
        },
    }


def inspect_live_processes(skip: bool = False) -> dict[str, Any]:
    if skip:
        return {
            "cc_extensions_serve_count": 0,
            "cc_extensions_serve_rss_mib": 0.0,
            "cc_extensions_hub_count": 0,
            "cc_extensions_hub_rss_mib": 0.0,
            "skipped": True,
        }

    serve_count = 0
    serve_rss_kib = 0
    hub_count = 0
    hub_rss_kib = 0
    by_server: Counter[str] = Counter()

    try:
        proc = subprocess.run(
            ["ps", "-eo", "pid=,rss=,args="],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        for line in proc.stdout.splitlines():
            parts = line.strip().split(None, 2)
            if len(parts) < 3:
                continue
            _, rss_s, args = parts
            if "cc-extensions" not in args:
                continue
            try:
                rss_kib = int(rss_s)
            except ValueError:
                rss_kib = 0
            tokens = args.split()
            if "serve" in tokens:
                serve_count += 1
                serve_rss_kib += rss_kib
                idx = tokens.index("serve")
                if idx + 1 < len(tokens):
                    by_server[tokens[idx + 1]] += 1
            elif "hub" in tokens:
                hub_count += 1
                hub_rss_kib += rss_kib
    except Exception:
        pass

    return {
        "cc_extensions_serve_count": serve_count,
        "cc_extensions_serve_rss_mib": round(serve_rss_kib / 1024.0, 1),
        "cc_extensions_hub_count": hub_count,
        "cc_extensions_hub_rss_mib": round(hub_rss_kib / 1024.0, 1),
        "top_serve_servers": dict(by_server.most_common(10)),
    }


def run_audit(home: Path, days: int = 14, skip_procs: bool = False, now: datetime | None = None) -> dict[str, Any]:
    now_dt = now or _now_utc()
    claude_res = audit_claude(home=home, days=days, now=now_dt)
    clients_res = audit_other_clients(home=home, days=days, now=now_dt)
    procs_res = inspect_live_processes(skip=skip_procs)

    skills_summary: dict[str, int] = {}
    for acct, cnt in claude_res["skills_by_account"].items():
        skills_summary[f"claude:{acct}"] = cnt
    for client, info in clients_res.items():
        skills_summary[client] = info["skills_count"]

    mcp_summary: dict[str, dict[str, Any]] = {}
    for acct, info in claude_res["mcp_by_account"].items():
        mcp_summary[f"claude:{acct}"] = info
    for client, info in clients_res.items():
        mcp_summary[client] = info["mcp"]

    return {
        "schema_version": SCHEMA_VERSION,
        "generated_at": now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "window_days": days,
        "claude": claude_res,
        "clients": clients_res,
        "skills_summary": skills_summary,
        "mcp_summary": mcp_summary,
        "live_processes": procs_res,
    }


def compute_diff(baseline: dict[str, Any], current: dict[str, Any]) -> list[dict[str, Any]]:
    b_cl = baseline.get("claude", {})
    c_cl = current.get("claude", {})
    b_pr = baseline.get("live_processes", {})
    c_pr = current.get("live_processes", {})

    metrics: list[tuple[str, float, float, str]] = [
        ("Unique API calls", float(b_cl.get("unique_calls", 0)), float(c_cl.get("unique_calls", 0)), "int"),
        ("Total context tokens", float(b_cl.get("total_context_tokens", 0)), float(c_cl.get("total_context_tokens", 0)), "tok"),
        ("Avg context / call", float(b_cl.get("avg_context_tokens", 0)), float(c_cl.get("avg_context_tokens", 0)), "int"),
        ("Turn-1 avg tokens", float(b_cl.get("turn1_avg_tokens", 0)), float(c_cl.get("turn1_avg_tokens", 0)), "int"),
        ("Calls >100k (%)", float(b_cl.get("pct_gt_100k", 0)), float(c_cl.get("pct_gt_100k", 0)), "pct"),
        ("Calls >150k (%)", float(b_cl.get("pct_gt_150k", 0)), float(c_cl.get("pct_gt_150k", 0)), "pct"),
        ("Calls >250k (%)", float(b_cl.get("pct_gt_250k", 0)), float(c_cl.get("pct_gt_250k", 0)), "pct"),
        ("Bash sleep calls", float(b_cl.get("sleep_bash_calls", 0)), float(c_cl.get("sleep_bash_calls", 0)), "int"),
        (
            "Screenshots total",
            float((b_cl.get("screenshots") or {}).get("total", 0)),
            float((c_cl.get("screenshots") or {}).get("total", 0)),
            "int",
        ),
        (
            "cc-extensions serve procs",
            float(b_pr.get("cc_extensions_serve_count", 0)),
            float(c_pr.get("cc_extensions_serve_count", 0)),
            "int",
        ),
        (
            "cc-extensions serve RSS (MiB)",
            float(b_pr.get("cc_extensions_serve_rss_mib", 0)),
            float(c_pr.get("cc_extensions_serve_rss_mib", 0)),
            "float",
        ),
    ]

    rows: list[dict[str, Any]] = []
    for label, before, after, fmt in metrics:
        delta = after - before
        pct_change: float | None = None
        if before != 0:
            pct_change = round((delta / before) * 100.0, 1)
        rows.append(
            {
                "metric": label,
                "before": before,
                "after": after,
                "delta": round(delta, 2),
                "pct_change": pct_change,
                "format": fmt,
            }
        )
    return rows


def _fmt_diff_val(val: float, fmt: str) -> str:
    if fmt == "tok":
        return _format_tokens_short(val)
    if fmt == "pct":
        return f"{val:.1f}%"
    if fmt == "float":
        return f"{val:,.1f}"
    return f"{int(round(val)):,}"


def render_diff_markdown(baseline: dict[str, Any], current: dict[str, Any], rows: list[dict[str, Any]]) -> str:
    lines = [
        f"## Token Audit Diff ({baseline.get('generated_at', 'baseline')} -> {current.get('generated_at', 'current')})",
        "",
        "| Metric | Baseline | Current | Delta | Change |",
        "|---|---:|---:|---:|---:|",
    ]
    for r in rows:
        fmt = r["format"]
        before_s = _fmt_diff_val(r["before"], fmt)
        after_s = _fmt_diff_val(r["after"], fmt)
        sign = "+" if r["delta"] > 0 else ""
        if fmt == "pct":
            delta_s = f"{sign}{r['delta']:.1f} pp"
        elif fmt == "tok":
            delta_s = f"{sign}{_format_tokens_short(r['delta'])}"
        elif fmt == "float":
            delta_s = f"{sign}{r['delta']:,.1f}"
        else:
            delta_s = f"{sign}{int(round(r['delta'])):,}"
        pct_s = "n/a" if r["pct_change"] is None else f"{'+' if r['pct_change'] > 0 else ''}{r['pct_change']:.1f}%"
        lines.append(f"| {r['metric']} | {before_s} | {after_s} | {delta_s} | {pct_s} |")
    return "\n".join(lines) + "\n"


def render_markdown(report: dict[str, Any], baseline: dict[str, Any] | None = None) -> str:
    cl = report["claude"]
    pr = report["live_processes"]
    shots = cl["screenshots"]

    lines = [
        f"# ComandOS Token Audit ({report['window_days']}d)",
        "",
        f"- **Generated at:** {report['generated_at']}",
        f"- **Claude accounts discovered:** {', '.join(cl['accounts_discovered']) or 'none'}",
        "",
        "## Claude Code Telemetry (deduplicated by `message.id`)",
        "",
        "| Metric | Value |",
        "|---|---:|",
        f"| Unique API calls | {_format_num(cl['unique_calls'])} |",
        f"| Total context tokens | {_format_tokens_short(cl['total_context_tokens'])} ({_format_num(cl['total_context_tokens'])}) |",
        f"| Avg context / call | {_format_num(int(round(cl['avg_context_tokens'])))} |",
        f"| Calls >100k | {cl['pct_gt_100k']:.1f}% ({_format_num(cl['calls_gt_100k'])}) |",
        f"| Calls >150k | {cl['pct_gt_150k']:.1f}% ({_format_num(cl['calls_gt_150k'])}) |",
        f"| Calls >250k | {cl['pct_gt_250k']:.1f}% ({_format_num(cl['calls_gt_250k'])}) |",
        f"| Turn-1 avg (all accounts) | {_format_num(int(round(cl['turn1_avg_tokens'])))} ({_format_num(cl['turn1_sessions'])} sessions) |",
        f"| Bash `sleep` calls | {_format_num(cl['sleep_bash_calls'])} |",
        f"| Screenshots (`take_screenshot` + `Read` capturas) | {_format_num(shots['total'])} ({_format_num(shots['take_screenshot_calls'])} + {_format_num(shots['read_capturas_calls'])}) |",
        "",
        "### Turn-1 & Context by Account",
        "",
        "| Account | Calls | Avg ctx | >150k | Turn-1 avg | Turn-1 sessions |",
        "|---|---:|---:|---:|---:|---:|",
    ]
    for acct, info in cl["by_account"].items():
        lines.append(
            f"| `{acct}` | {_format_num(info['calls'])} | {_format_num(int(round(info['avg_context_tokens'])))} "
            f"| {info['pct_gt_150k']:.1f}% | {_format_num(int(round(info['turn1_avg_tokens'])))} | {_format_num(info['turn1_sessions'])} |"
        )

    lines.extend(
        [
            "",
            "### Breakdown by Model",
            "",
            "| Model | Calls | Share | Total ctx | Avg ctx |",
            "|---|---:|---:|---:|---:|",
        ]
    )
    for model, info in list(cl["by_model"].items())[:15]:
        lines.append(
            f"| `{model}` | {_format_num(info['calls'])} | {info['pct']:.1f}% "
            f"| {_format_tokens_short(info['total_context_tokens'])} | {_format_num(int(round(info['avg_context_tokens'])))} |"
        )

    lines.extend(
        [
            "",
            "## Harness Overhead (MCPs, Skills & Live Processes)",
            "",
            f"- **`cc-extensions serve` live:** {_format_num(pr['cc_extensions_serve_count'])} processes / {pr['cc_extensions_serve_rss_mib']:.1f} MiB RSS",
            f"- **`cc-extensions hub` live:** {_format_num(pr['cc_extensions_hub_count'])} processes / {pr['cc_extensions_hub_rss_mib']:.1f} MiB RSS",
            "",
            "| Client | MCP servers | Direct MCPs | Uses hub | Skills |",
            "|---|---:|---:|---|---:|",
        ]
    )
    for client, mcp in report["mcp_summary"].items():
        skills_cnt = report["skills_summary"].get(client, 0)
        lines.append(
            f"| `{client}` | {mcp['server_count']} | {mcp['direct_servers']} "
            f"| {'yes' if mcp['uses_hub'] else 'no'} | {skills_cnt} |"
        )

    if baseline is not None:
        rows = compute_diff(baseline, report)
        lines.append("")
        lines.append(render_diff_markdown(baseline, report, rows).rstrip())

    return "\n".join(lines) + "\n"


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Multi-provider token telemetry and harness audit (0 LLM tokens)."
    )
    parser.add_argument("--days", type=int, default=14, help="Lookback window in days (default: 14).")
    parser.add_argument("--home", type=Path, default=None, help="Override home directory (default: $HOME).")
    parser.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON output.")
    parser.add_argument("--markdown", action="store_true", help="Emit Markdown output (default when --json not set).")
    parser.add_argument("--out", type=Path, default=None, help="Write report output to this file path.")
    parser.add_argument("--diff", type=Path, default=None, help="Compare against a baseline JSON audit file.")
    parser.add_argument("--skip-procs", action="store_true", help="Skip inspecting live cc-extensions processes.")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.days <= 0:
        print("Error: --days must be > 0", file=sys.stderr)
        return 2

    home = (args.home or Path.home()).expanduser()
    report = run_audit(home=home, days=args.days, skip_procs=args.skip_procs)

    baseline: dict[str, Any] | None = None
    if args.diff is not None:
        try:
            baseline = json.loads(args.diff.read_text(encoding="utf-8"))
        except Exception as exc:
            print(f"Error reading baseline {args.diff}: {exc}", file=sys.stderr)
            return 2
        report["diff"] = compute_diff(baseline, report)

    if args.as_json:
        output = json.dumps(report, indent=2, sort_keys=False) + "\n"
    elif args.diff is not None and not args.markdown:
        output = render_diff_markdown(baseline, report, report["diff"])
    else:
        output = render_markdown(report, baseline=baseline)

    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(output, encoding="utf-8")
    else:
        sys.stdout.write(output)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
