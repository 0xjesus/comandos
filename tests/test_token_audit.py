"""Unit tests for scripts/token-audit.py (0 LLM tokens, stdlib only)."""

from __future__ import annotations

import importlib.util
import io
import json
import os
import re
import sqlite3
import tempfile
import unittest
from contextlib import redirect_stdout
from datetime import datetime, timedelta, timezone
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "token-audit.py"
SERVICE_PATH = REPO_ROOT / "systemd" / "comandos-token-audit.service"
TIMER_PATH = REPO_ROOT / "systemd" / "comandos-token-audit.timer"


def _load_module():
    spec = importlib.util.spec_from_file_location("token_audit", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


token_audit = _load_module()


def _write_jsonl(path: Path, records: list[dict]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as fh:
        for rec in records:
            fh.write(json.dumps(rec) + "\n")


class TestTokenAudit(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.home = Path(self._tmp.name)
        self.now = datetime(2026, 12, 20, 12, 0, 0, tzinfo=timezone.utc)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _iso(self, days_ago: int = 0, minutes_offset: int = 0) -> str:
        dt = self.now - timedelta(days=days_ago) + timedelta(minutes=minutes_offset)
        return dt.strftime("%Y-%m-%dT%H:%M:%SZ")

    def _seed_fake_home(self) -> None:
        # Main Claude account: streaming duplicate message.id, sleep, screenshots, old record
        main_session = self.home / ".claude" / "projects" / "-tmp-proj-a" / "sess-1.jsonl"
        _write_jsonl(
            main_session,
            [
                # Old record (20 days ago -> must be excluded for --days 14)
                {
                    "type": "assistant",
                    "timestamp": self._iso(days_ago=20),
                    "message": {
                        "id": "msg_old",
                        "model": "claude-opus-5-5",
                        "usage": {"input_tokens": 10, "cache_read_input_tokens": 300000, "output_tokens": 50},
                        "content": [{"type": "tool_use", "id": "tu_old", "name": "Bash", "input": {"command": "sleep 9"}}],
                    },
                },
                # First in-window session msg (Turn 1 = 60,000), split across 2 streaming rows with same message.id
                {
                    "type": "assistant",
                    "timestamp": self._iso(days_ago=2, minutes_offset=0),
                    "message": {
                        "id": "msg_001",
                        "model": "claude-opus-5-5",
                        "usage": {"input_tokens": 100, "cache_creation_input_tokens": 59900, "cache_read_input_tokens": 0, "output_tokens": 10},
                        "content": [{"type": "thinking", "thinking": "planning"}],
                    },
                },
                {
                    "type": "assistant",
                    "timestamp": self._iso(days_ago=2, minutes_offset=0),
                    "message": {
                        "id": "msg_001",
                        "model": "claude-opus-5-5",
                        "usage": {"input_tokens": 100, "cache_creation_input_tokens": 59900, "cache_read_input_tokens": 0, "output_tokens": 120},
                        "content": [
                            {"type": "tool_use", "id": "tu_1", "name": "Bash", "input": {"command": "sleep 5"}},
                            {"type": "tool_use", "id": "tu_2", "name": "mcp__chrome-bg__take_screenshot", "input": {}},
                        ],
                    },
                },
                # Duplicate tool_use id must not double-count sleep
                {
                    "type": "assistant",
                    "timestamp": self._iso(days_ago=2, minutes_offset=0),
                    "message": {
                        "id": "msg_001",
                        "model": "claude-opus-5-5",
                        "usage": {"input_tokens": 100, "cache_creation_input_tokens": 59900, "cache_read_input_tokens": 0, "output_tokens": 120},
                        "content": [
                            {"type": "tool_use", "id": "tu_1", "name": "Bash", "input": {"command": "sleep 5"}},
                        ],
                    },
                },
                # Turn 2: >150k and >250k, Read of capturas
                {
                    "type": "assistant",
                    "timestamp": self._iso(days_ago=2, minutes_offset=5),
                    "message": {
                        "id": "msg_002",
                        "model": "claude-opus-5-5",
                        "usage": {"input_tokens": 50, "cache_creation_input_tokens": 1000, "cache_read_input_tokens": 260000, "output_tokens": 400},
                        "content": [
                            {"type": "tool_use", "id": "tu_3", "name": "Read", "input": {"file_path": "/tmp/cache/nav/capturas/shot-1.png"}},
                            {"type": "tool_use", "id": "tu_4", "name": "Bash", "input": {"command": "echo 'sleep 10 is text'"}},
                        ],
                    },
                },
            ],
        )

        # Fresh session in main (started in window) so Turn-1 is measured
        main_session_2 = self.home / ".claude" / "projects" / "-tmp-proj-a" / "sess-2.jsonl"
        _write_jsonl(
            main_session_2,
            [
                {
                    "type": "assistant",
                    "timestamp": self._iso(days_ago=1),
                    "message": {
                        "id": "msg_003",
                        "model": "claude-haiku-5-5",
                        "usage": {"input_tokens": 1000, "cache_creation_input_tokens": 19000, "cache_read_input_tokens": 0, "output_tokens": 80},
                        "content": [{"type": "text", "text": "ok"}],
                    },
                }
            ],
        )

        # Secondary Claude account (generic name) + a *.lock directory that MUST be skipped
        acct_session = self.home / ".claude-accounts" / "work-acct" / "projects" / "-tmp-proj-b" / "sess-3.jsonl"
        _write_jsonl(
            acct_session,
            [
                {
                    "type": "assistant",
                    "timestamp": self._iso(days_ago=1),
                    "message": {
                        "id": "msg_004",
                        "model": "claude-sonnet-5-5",
                        "usage": {"input_tokens": 500, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 170000, "output_tokens": 90},
                        "content": [],
                    },
                }
            ],
        )
        lock_session = self.home / ".claude-accounts" / "work-acct.lock" / "projects" / "-tmp-proj-b" / "sess-lock.jsonl"
        _write_jsonl(
            lock_session,
            [
                {
                    "type": "assistant",
                    "timestamp": self._iso(days_ago=1),
                    "message": {
                        "id": "msg_lock_should_skip",
                        "model": "claude-opus-5-5",
                        "usage": {"input_tokens": 999999, "output_tokens": 1},
                        "content": [],
                    },
                }
            ],
        )

        # Configs & skills across clients
        (self.home / ".claude.json").write_text(
            json.dumps({"mcpServers": {"alpha": {"command": "x"}, "beta": {"command": "y"}}}),
            encoding="utf-8",
        )
        (self.home / ".claude" / "skills" / "skill-a").mkdir(parents=True, exist_ok=True)
        (self.home / ".claude" / "skills" / "skill-b").mkdir(parents=True, exist_ok=True)

        (self.home / ".claude-accounts" / "work-acct" / ".claude.json").write_text(
            json.dumps({"mcpServers": {"comandos": {"command": "cc-extensions", "args": ["hub"]}}}),
            encoding="utf-8",
        )

        # AGY
        (self.home / ".gemini" / "antigravity-cli" / "brain" / "conv-1").mkdir(parents=True, exist_ok=True)
        (self.home / ".gemini" / "config").mkdir(parents=True, exist_ok=True)
        (self.home / ".gemini" / "config" / "mcp_config.json").write_text(
            json.dumps({"mcpServers": {"comandos": {"command": "cc-extensions", "args": ["hub"]}}}),
            encoding="utf-8",
        )
        (self.home / ".gemini" / "config" / "skills" / "sk-1").mkdir(parents=True, exist_ok=True)

        # Codex
        codex_dir = self.home / ".codex"
        codex_dir.mkdir(parents=True, exist_ok=True)
        (codex_dir / "config.toml").write_text(
            "[mcp_servers.alpha]\ncommand = 'cc-extensions'\nargs = ['serve', 'alpha']\n\n"
            "[mcp_servers.alpha.tools.foo]\napproval = 'never'\n\n"
            "[mcp_servers.beta]\ncommand = 'cc-extensions'\nargs = ['serve', 'beta']\n",
            encoding="utf-8",
        )
        _write_jsonl(
            codex_dir / "history.jsonl",
            [{"session_id": "s1", "ts": int((self.now - timedelta(days=1)).timestamp()), "text": "hi"}],
        )
        con = sqlite3.connect(codex_dir / "logs_2.sqlite")
        con.execute("CREATE TABLE logs (id INTEGER PRIMARY KEY, ts INTEGER)")
        con.execute("INSERT INTO logs (ts) VALUES (?)", (int((self.now - timedelta(days=1)).timestamp()),))
        con.commit()
        con.close()

        # Grok
        grok_dir = self.home / ".grok"
        (grok_dir / "sessions" / "proj-1").mkdir(parents=True, exist_ok=True)
        (grok_dir / "config.toml").write_text(
            "[mcp_servers.comandos]\ncommand = 'cc-extensions'\nargs = ['hub']\n",
            encoding="utf-8",
        )

        # OpenCode
        oc_dir = self.home / ".config" / "opencode"
        oc_dir.mkdir(parents=True, exist_ok=True)
        (oc_dir / "opencode.json").write_text(
            json.dumps({"mcp": {"comandos": {"type": "local", "command": ["cc-extensions", "hub"]}}}),
            encoding="utf-8",
        )

        # omp & muse
        (self.home / ".omp" / "agent").mkdir(parents=True, exist_ok=True)
        (self.home / ".omp" / "agent" / "mcp.json").write_text(
            json.dumps({"mcpServers": {"one": {"command": "cc-extensions", "args": ["serve", "one"]}}}),
            encoding="utf-8",
        )
        (self.home / ".config" / "muse").mkdir(parents=True, exist_ok=True)
        (self.home / ".config" / "muse" / "settings.json").write_text(json.dumps({"schema_version": 1}), encoding="utf-8")

    def test_deduplication_window_and_metrics(self) -> None:
        self._seed_fake_home()
        report = token_audit.run_audit(home=self.home, days=14, skip_procs=True, now=self.now)
        cl = report["claude"]

        # Accounts: main + work-acct only (work-acct.lock skipped)
        self.assertEqual(cl["accounts_discovered"], ["main", "work-acct"])

        # Unique calls: msg_001 (60k), msg_002 (261,050), msg_003 (20k), msg_004 (170,500) -> 4
        # msg_old excluded by window; msg_lock_should_skip excluded by *.lock skip
        self.assertEqual(cl["unique_calls"], 4)
        self.assertEqual(cl["total_context_tokens"], 60_000 + 261_050 + 20_000 + 170_500)
        self.assertEqual(cl["calls_gt_100k"], 2)
        self.assertEqual(cl["calls_gt_150k"], 2)
        self.assertEqual(cl["calls_gt_250k"], 1)
        self.assertEqual(cl["pct_gt_150k"], 50.0)

        # Turn-1: sess-1 started 20d ago (outside window), sess-2 = 20k (main), sess-3 = 170.5k (work-acct)
        self.assertEqual(cl["turn1_by_account"]["main"]["sessions"], 1)
        self.assertEqual(cl["turn1_by_account"]["main"]["avg_tokens"], 20_000.0)
        self.assertEqual(cl["turn1_by_account"]["work-acct"]["avg_tokens"], 170_500.0)

        # Sleep & screenshots deduplicated
        self.assertEqual(cl["sleep_bash_calls"], 1)
        self.assertEqual(cl["screenshots"]["take_screenshot_calls"], 1)
        self.assertEqual(cl["screenshots"]["read_capturas_calls"], 1)
        self.assertEqual(cl["screenshots"]["total"], 2)

        # MCP & skills checks across clients
        self.assertEqual(report["mcp_summary"]["claude:main"]["direct_servers"], 2)
        self.assertTrue(report["mcp_summary"]["claude:work-acct"]["uses_hub"])
        self.assertTrue(report["mcp_summary"]["agy"]["uses_hub"])
        self.assertEqual(report["mcp_summary"]["codex"]["server_count"], 2)
        self.assertEqual(report["mcp_summary"]["codex"]["direct_servers"], 2)
        self.assertTrue(report["mcp_summary"]["grok"]["uses_hub"])
        self.assertTrue(report["mcp_summary"]["opencode"]["uses_hub"])
        self.assertEqual(report["mcp_summary"]["omp"]["direct_servers"], 1)
        self.assertEqual(report["mcp_summary"]["muse"]["server_count"], 0)
        self.assertEqual(report["clients"]["codex"]["history_entries_in_window"], 1)
        self.assertEqual(report["clients"]["codex"]["sqlite_log_rows_in_window"], 1)

    def test_cli_json_out_and_diff(self) -> None:
        self._seed_fake_home()
        baseline_path = self.home / "baseline.json"
        rc = token_audit.main(
            ["--home", str(self.home), "--days", "14", "--skip-procs", "--json", "--out", str(baseline_path)]
        )
        self.assertEqual(rc, 0)
        self.assertTrue(baseline_path.is_file())

        baseline_data = json.loads(baseline_path.read_text(encoding="utf-8"))
        self.assertEqual(baseline_data["claude"]["unique_calls"], 4)

        # Modify baseline to simulate before/after improvement and verify --diff table
        baseline_data["claude"]["avg_context_tokens"] = 250000.0
        baseline_data["claude"]["sleep_bash_calls"] = 100
        baseline_path.write_text(json.dumps(baseline_data), encoding="utf-8")

        buf = io.StringIO()
        with redirect_stdout(buf):
            rc2 = token_audit.main(
                ["--home", str(self.home), "--days", "14", "--skip-procs", "--diff", str(baseline_path)]
            )
        self.assertEqual(rc2, 0)
        diff_out = buf.getvalue()
        self.assertIn("## Token Audit Diff", diff_out)
        self.assertIn("Avg context / call", diff_out)
        self.assertIn("Bash sleep calls", diff_out)
        self.assertIn("-99", diff_out)

    def test_zero_hardcoded_personal_paths_or_names(self) -> None:
        # Public-safety check: none of the Ola 0 files may embed personal home paths
        home_user = Path.home().name
        forbidden_patterns = [
            re.compile(r"/home/[a-zA-Z0-9._-]+/"),
            re.compile(r"/Users/[a-zA-Z0-9._-]+/"),
        ]
        if home_user and len(home_user) >= 4:
            forbidden_patterns.append(re.compile(rf"\b{re.escape(home_user)}\b", re.IGNORECASE))

        for path in [SCRIPT_PATH, SERVICE_PATH, TIMER_PATH, Path(__file__)]:
            text = path.read_text(encoding="utf-8")
            for pat in forbidden_patterns:
                self.assertIsNone(
                    pat.search(text),
                    msg=f"Forbidden personal path/name pattern {pat.pattern!r} found in {path.name}",
                )


if __name__ == "__main__":
    unittest.main()
