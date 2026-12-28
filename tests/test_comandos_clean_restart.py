from __future__ import annotations

import fcntl
import importlib.machinery
import importlib.util
import json
import os
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path
from unittest import mock

import pytest

SCRIPT_PATH = Path(__file__).resolve().parent.parent / "scripts" / "comandos-clean-restart"


def _load_module():
    loader = importlib.machinery.SourceFileLoader("comandos_clean_restart_mod", str(SCRIPT_PATH))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    assert spec is not None
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def _unique_sock(prefix: str) -> str:
    return f"cr-test-{prefix}-{os.getpid()}-{int(time.time() * 1000) % 100000}"


def _cleanup_tmux(sock: str) -> None:
    subprocess.run(["/usr/bin/tmux", "-L", sock, "kill-server"], capture_output=True, text=True, timeout=5)
    sock_path = Path(os.environ.get("TMUX_TMPDIR") or "/tmp") / f"tmux-{os.getuid()}" / sock
    if sock_path.exists():
        try:
            sock_path.unlink()
        except OSError:
            pass


def _run_cli(args: list[str], state_dir: Path, extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env.pop("TMUX", None)
    env["COMANDOS_CLEAN_RESTART_STATE_DIR"] = str(state_dir)
    if extra_env:
        env.update(extra_env)
    return subprocess.run(
        [sys.executable, str(SCRIPT_PATH), *args],
        text=True,
        capture_output=True,
        env=env,
        timeout=30,
    )


def test_slow_exiting_tmux_server_restarts_cleanly_without_race(tmp_path: Path):
    """Exact regression test for the 2026-12-28 14:31 race condition:
    a tmux server with multiple panes trapping HUP/TERM takes time to exit;
    clean restart must wait until old_pid is gone and start a brand-new server."""
    mod = _load_module()
    sock = _unique_sock("race")
    try:
        subprocess.run(
            ["/usr/bin/tmux", "-L", sock, "start-server", ";", "set-option", "-s", "exit-empty", "off"],
            check=True,
            capture_output=True,
        )
        for i in range(12):
            subprocess.run(
                [
                    "/usr/bin/tmux",
                    "-L",
                    sock,
                    "new-session",
                    "-d",
                    "-s",
                    f"slow-{i}",
                    "-c",
                    str(tmp_path),
                    "bash -c \"trap 'sleep 1.5; exit 0' HUP TERM; sleep 30\"",
                ],
                check=True,
                capture_output=True,
            )
        time.sleep(0.25)
        old_pid, _ = mod._query_tmux_server(socket=sock)
        assert old_pid is not None

        res = _run_cli(["--tmux-socket", sock, "--force", "--kill-timeout", "15"], state_dir=tmp_path)
        assert res.returncode == 0, f"stdout={res.stdout}\nstderr={res.stderr}"
        assert "12 sesiones restauradas" in res.stdout

        new_pid, _ = mod._query_tmux_server(socket=sock)
        assert new_pid is not None
        assert new_pid != old_pid
        assert not mod._is_tmux_pid_alive(old_pid)

        ls = subprocess.run(
            ["/usr/bin/tmux", "-L", sock, "list-sessions", "-F", "#{session_name}"],
            text=True,
            capture_output=True,
            check=True,
        )
        names = set(ls.stdout.splitlines())
        assert len(names) == 12
        assert "slow-0" in names and "slow-11" in names
    finally:
        _cleanup_tmux(sock)


def test_frozen_tmux_server_escalates_to_sigkill_and_recovers(tmp_path: Path):
    """If a tmux server is completely wedged (simulated via SIGSTOP),
    _kill_tmux_and_wait must detect it via socket/ss, escalate SIGTERM -> SIGKILL,
    unlink the stale socket, and let _start_tmux_clean boot a fresh server."""
    mod = _load_module()
    sock = _unique_sock("frozen")
    old_pid = None
    try:
        subprocess.run(
            ["/usr/bin/tmux", "-L", sock, "start-server", ";", "set-option", "-s", "exit-empty", "off"],
            check=True,
            capture_output=True,
        )
        old_pid, sock_path = mod._query_tmux_server(socket=sock)
        assert old_pid is not None
        os.kill(old_pid, signal.SIGSTOP)

        # Even with display-message unable to reply, ss fallback finds old_pid and SIGKILL clears it.
        killed_pid = mod._kill_tmux_and_wait(
            socket=sock,
            kill_timeout=0.3,
            term_timeout=0.3,
            kill9_timeout=2.0,
            poll_interval=0.05,
        )
        assert killed_pid == old_pid
        assert not mod._is_tmux_pid_alive(old_pid)
        assert mod._socket_state(sock_path) == "missing"

        new_pid = mod._start_tmux_clean(socket=sock, old_pid=old_pid)
        assert new_pid != old_pid
        assert mod._is_tmux_pid_alive(new_pid)
    finally:
        if old_pid:
            try:
                os.kill(old_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        _cleanup_tmux(sock)


def test_stale_unix_socket_is_cleaned_before_start(tmp_path: Path):
    """A leftover socket file with no listening process (ECONNREFUSED) must be unlinked cleanly."""
    mod = _load_module()
    sock = _unique_sock("stale")
    sock_path = mod._default_socket_path(sock)
    sock_path.parent.mkdir(parents=True, exist_ok=True)
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.bind(str(sock_path))
        s.close()  # Bound but not listening -> ECONNREFUSED ("stale")

        assert mod._socket_state(sock_path) == "stale"
        old_pid = mod._kill_tmux_and_wait(socket=sock, kill_timeout=2.0)
        assert old_pid is None
        assert not sock_path.exists()

        new_pid = mod._start_tmux_clean(socket=sock)
        assert mod._is_tmux_pid_alive(new_pid)
    finally:
        _cleanup_tmux(sock)


def test_empty_tmux_refuses_to_overwrite_latest_snapshot_and_blank_preserves_it(tmp_path: Path):
    """Running without --blank when tmux is dead must abort without clobbering latest.json.
    Running with --blank when tmux is dead must succeed and ALSO preserve existing latest.json."""
    sock = _unique_sock("empty")
    iso_snap_dir = tmp_path / "isolated" / sock / "snapshots"
    iso_snap_dir.mkdir(parents=True, exist_ok=True)
    orig_snap = iso_snap_dir / "clean-restart-orig.json"
    orig_snap.write_text(json.dumps({"captured_at": "2026-12-28T00:00:00Z", "working": [], "sessions": [{"session": "s1"}]}))
    latest = iso_snap_dir / "latest.json"
    latest.symlink_to(orig_snap)

    try:
        res_abort = _run_cli(["--tmux-socket", sock, "--force"], state_dir=tmp_path)
        assert res_abort.returncode == 1
        assert "no hay sesiones tmux activas" in res_abort.stderr
        assert latest.resolve() == orig_snap.resolve()

        res_blank = _run_cli(["--tmux-socket", sock, "--blank", "--force"], state_dir=tmp_path)
        assert res_blank.returncode == 0, f"stderr={res_blank.stderr}"
        assert latest.resolve() == orig_snap.resolve()
    finally:
        _cleanup_tmux(sock)


def test_restore_only_boots_tmux_when_down_and_is_idempotent(tmp_path: Path):
    """--restore-only when tmux is not running must start tmux cleanly, restore sessions,
    and handle a second run idempotently without crashing or duplicating."""
    sock = _unique_sock("restore")
    snap_file = tmp_path / "snap.json"
    snap_data = {
        "captured_at": "2026-12-28T20:31:07Z",
        "working": [],
        "sessions": [
            {
                "session": "local",
                "label": "⌂ local",
                "cwd": str(tmp_path),
                "agent": "agy",
                "account": "main",
                "model": "gemini-4-neon-high",
                "activity": 1798489867,
                "duplicate_cwd_agent": False,
                "resume_cmd": "echo resumed-local",
            },
            {
                "session": "term-r73194",
                "label": "CommandOS",
                "cwd": str(tmp_path),
                "agent": None,
                "account": "main",
                "model": "",
                "activity": 1798489860,
                "duplicate_cwd_agent": False,
                "resume_cmd": None,
            },
        ],
    }
    snap_file.write_text(json.dumps(snap_data), encoding="utf-8")

    try:
        r1 = _run_cli(["--tmux-socket", sock, "--restore-only", str(snap_file)], state_dir=tmp_path)
        assert r1.returncode == 0, f"stderr={r1.stderr}"
        assert "restauradas 2 sesiones" in r1.stdout

        # Idempotent second run: 0 created, 2 already existed
        r2 = _run_cli(["--tmux-socket", sock, "--restore-only", str(snap_file)], state_dir=tmp_path)
        assert r2.returncode == 0, f"stderr={r2.stderr}"
        assert "restauradas 0 sesiones" in r2.stdout
        assert "2 ya existían" in r2.stderr

        # Corrupt / missing snapshot returns clean exit 1
        bad = tmp_path / "bad.json"
        bad.write_text("{broken json", encoding="utf-8")
        r_bad = _run_cli(["--tmux-socket", sock, "--restore-only", str(bad)], state_dir=tmp_path)
        assert r_bad.returncode == 1
        assert "ERROR:" in r_bad.stderr
    finally:
        _cleanup_tmux(sock)


def test_concurrent_lock_prevents_double_restart(tmp_path: Path):
    """If another comandos-clean-restart holds the lock, a second --restore-only run must abort cleanly."""
    sock = _unique_sock("lock")
    lock_path = tmp_path / "isolated" / sock / "clean-restart.lock"
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    snap_file = tmp_path / "snap.json"
    snap_file.write_text(json.dumps({"captured_at": "2026-12-28T00:00:00Z", "working": [], "sessions": []}))

    with lock_path.open("a+") as f:
        fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        res = _run_cli(["--tmux-socket", sock, "--restore-only", str(snap_file)], state_dir=tmp_path)
        assert res.returncode == 1
        assert "ya hay un comandos-clean-restart en progreso" in res.stderr


def test_concurrent_normal_restart_does_not_clobber_latest_snapshot(tmp_path: Path):
    """Exact regression test for lock-before-snapshot ordering:
    if a restart is already running (lock held) while tmux only has 1 partial session,
    a second normal restart must abort BEFORE writing any snapshot or modifying latest.json."""
    sock = _unique_sock("locknorm")
    iso_dir = tmp_path / "isolated" / sock
    iso_snap_dir = iso_dir / "snapshots"
    iso_snap_dir.mkdir(parents=True, exist_ok=True)
    good_snap = iso_snap_dir / "clean-restart-good-62.json"
    good_snap.write_text(
        json.dumps({"captured_at": "2026-12-28T20:31:07Z", "working": [], "sessions": [{"session": f"s{i}"} for i in range(62)]}),
        encoding="utf-8",
    )
    latest = iso_snap_dir / "latest.json"
    latest.symlink_to(good_snap)
    lock_path = iso_dir / "clean-restart.lock"

    try:
        subprocess.run(
            ["/usr/bin/tmux", "-L", sock, "new-session", "-d", "-s", "partial-1", "-c", str(tmp_path), "sleep 30"],
            check=True,
            capture_output=True,
        )
        with lock_path.open("a+") as f:
            fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            res = _run_cli(["--tmux-socket", sock, "--force"], state_dir=tmp_path)
            assert res.returncode == 1
            assert "ya hay un comandos-clean-restart en progreso" in res.stderr
            assert "snapshot guardado" not in res.stdout
            assert latest.resolve() == good_snap.resolve()
            assert sorted(p.name for p in iso_snap_dir.iterdir()) == ["clean-restart-good-62.json", "latest.json"]
    finally:
        _cleanup_tmux(sock)


def test_concurrent_detach_does_not_clobber_latest_or_call_systemd_run(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """Inside tmux, if a restart lock is already held, a second run aborts before snapshot/latest/systemd-run."""
    mod = _load_module()
    monkeypatch.setenv("COMANDOS_CLEAN_RESTART_STATE_DIR", str(tmp_path))
    monkeypatch.setenv("TMUX", "/tmp/tmux-1000/default,123,0")

    snap_dir = tmp_path / "clean-restart-snapshots"
    snap_dir.mkdir(parents=True, exist_ok=True)
    good_snap = snap_dir / "clean-restart-good.json"
    good_snap.write_text(json.dumps({"captured_at": "2026-12-28T00:00:00Z", "working": [], "sessions": [{"session": "s1"}]}))
    latest = snap_dir / "latest.json"
    latest.symlink_to(good_snap)
    lock_path = tmp_path / "clean-restart.lock"

    called_systemd = []
    monkeypatch.setattr(mod.subprocess, "run", lambda *a, **kw: called_systemd.append(a))
    monkeypatch.setattr(sys, "argv", ["comandos-clean-restart", "--force"])

    with lock_path.open("a+") as f:
        fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        rc = mod.main()

    assert rc == 1
    assert called_systemd == []
    assert latest.resolve() == good_snap.resolve()
    assert sorted(p.name for p in snap_dir.iterdir()) == ["clean-restart-good.json", "latest.json"]


def test_detached_lock_handoff_waits_for_parent_release(tmp_path: Path):
    """_acquire_lock with wait_seconds > 0 succeeds when parent releases lock shortly after."""
    import threading

    mod = _load_module()
    lock_path = tmp_path / "handoff.lock"
    holder = mod._acquire_lock(lock_path)
    assert holder is not None

    def release_soon():
        time.sleep(0.2)
        mod._release_lock(holder)

    t = threading.Thread(target=release_soon)
    t.start()
    try:
        acquired = mod._acquire_lock(lock_path, wait_seconds=2.0)
        assert acquired is not None
        mod._release_lock(acquired)
    finally:
        t.join(timeout=2.0)


def test_aux_service_failure_does_not_block_cc_app_and_reports_partial(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """A failure restarting comandos-voice-gpu.service must NOT stop cc-dash, broker-v2,
    or _start_cc_app() from running; script should exit 1 with partial warning."""
    mod = _load_module()
    monkeypatch.setenv("COMANDOS_CLEAN_RESTART_STATE_DIR", str(tmp_path))
    monkeypatch.delenv("TMUX", raising=False)

    snap_file = tmp_path / "snap.json"
    snap_file.write_text(
        json.dumps({"captured_at": "2026-12-28T00:00:00Z", "working": [], "sessions": [{"session": "local", "label": "local", "cwd": str(tmp_path)}]}),
        encoding="utf-8",
    )

    restarted = []
    started_app = []

    def fake_run(cmd, **kwargs):
        if cmd[:3] == ["systemctl", "--user", "restart"]:
            svc = cmd[3]
            restarted.append(svc)
            if svc == "comandos-voice-gpu.service":
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="voice gpu failed")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    monkeypatch.setattr(mod.subprocess, "run", fake_run)
    monkeypatch.setattr(mod, "_stop_cc_app", lambda: None)
    monkeypatch.setattr(mod, "_kill_tmux_and_wait", lambda **kw: 1111)
    monkeypatch.setattr(mod, "_start_tmux_clean", lambda **kw: 2222)
    monkeypatch.setattr(mod, "restore_sessions", lambda *a, **kw: (1, 0, []))
    monkeypatch.setattr(mod, "_start_cc_app", lambda: (started_app.append(True) or True, ""))
    monkeypatch.setattr(mod.time, "sleep", lambda _s: None)
    monkeypatch.setattr(sys, "argv", ["comandos-clean-restart", "--_detached", "--_snapshot", str(snap_file), "--force"])

    rc = mod.main()
    assert rc == 1
    assert restarted == ["cc-dash.service", "comandos-broker-v2.service", "comandos-voice-gpu.service"]
    assert started_app == [True]


def test_start_tmux_clean_resets_failed_and_retries_once(monkeypatch: pytest.MonkeyPatch):
    """Real-mode _start_tmux_clean calls reset-failed before restart and retries transient failure."""
    mod = _load_module()
    calls = []
    restart_attempts = {"n": 0}

    def fake_run(cmd, **kwargs):
        calls.append(cmd)
        if cmd[:3] == ["systemctl", "--user", "restart"]:
            restart_attempts["n"] += 1
            if restart_attempts["n"] == 1:
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="transient failure")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    monkeypatch.setattr(mod.subprocess, "run", fake_run)
    monkeypatch.setattr(mod, "_cleanup_stale_socket", lambda _p: False)
    monkeypatch.setattr(mod, "_query_tmux_server", lambda **kw: (99999, Path("/tmp/tmux-1000/default")))
    monkeypatch.setattr(mod, "_is_tmux_pid_alive", lambda pid: pid == 99999)
    monkeypatch.setattr(mod.time, "sleep", lambda _s: None)

    new_pid = mod._start_tmux_clean(socket=None, old_pid=11111, attempts=2)
    assert new_pid == 99999
    assert restart_attempts["n"] == 2
    assert ["systemctl", "--user", "reset-failed", "tmux.service"] in calls


def test_detach_forwards_display_env_and_pid_unit_name(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """Detaching via systemd-run must forward DISPLAY/XDG_RUNTIME_DIR and include PID in unit name."""
    mod = _load_module()
    monkeypatch.setenv("COMANDOS_CLEAN_RESTART_STATE_DIR", str(tmp_path))
    monkeypatch.setenv("TMUX", "/tmp/tmux-1000/default,123,0")
    monkeypatch.setenv("DISPLAY", ":1")
    monkeypatch.setenv("XDG_RUNTIME_DIR", "/run/user/1000")
    monkeypatch.setenv("XAUTHORITY", "/run/user/1000/gdm/Xauthority")
    monkeypatch.setenv("TMUX_TMPDIR", "/tmp")

    captured_cmd = []

    def fake_run(cmd, **kwargs):
        captured_cmd.append(cmd)
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    monkeypatch.setattr(
        mod,
        "capture_snapshot",
        lambda socket=None: {
            "captured_at": "2026-12-28T00:00:00Z",
            "working": [],
            "sessions": [{"session": "local", "label": "local", "cwd": str(tmp_path), "agent": None, "account": "main"}],
        },
    )
    monkeypatch.setattr(mod.subprocess, "run", fake_run)
    monkeypatch.setattr(sys, "argv", ["comandos-clean-restart", "--force", "--kill-timeout", "60"])

    rc = mod.main()
    assert rc == 0
    assert len(captured_cmd) == 1
    cmd = captured_cmd[0]
    assert cmd[:2] == ["systemd-run", "--user"]
    assert any(a.startswith("--unit=comandos-clean-restart-") and a.endswith(f"-{os.getpid()}") for a in cmd)
    assert "--setenv=DISPLAY=:1" in cmd
    assert "--setenv=XDG_RUNTIME_DIR=/run/user/1000" in cmd
    assert "--setenv=XAUTHORITY=/run/user/1000/gdm/Xauthority" in cmd
    assert "--setenv=TMUX_TMPDIR=/tmp" in cmd
    assert "--kill-timeout" in cmd and "60.0" in cmd


def test_dash_down_fails_closed_without_force_and_preserves_latest_with_force(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
):
    """P0 SRE fix: when cc-dash (/session-feed) is down, normal mode without --force
    must fail closed (exit 2) without touching tmux or latest.json; with --force it warns
    and preserves an existing richer latest.json."""
    mod = _load_module()
    monkeypatch.setenv("COMANDOS_CLEAN_RESTART_STATE_DIR", str(tmp_path))
    monkeypatch.delenv("TMUX", raising=False)

    snap_dir = tmp_path / "clean-restart-snapshots"
    snap_dir.mkdir(parents=True, exist_ok=True)
    rich_snap = snap_dir / "clean-restart-rich.json"
    rich_snap.write_text(json.dumps({"captured_at": "2026-12-28T00:00:00Z", "working": [], "sessions": [{"session": "s1", "agent": "claude"}]}))
    latest = snap_dir / "latest.json"
    latest.symlink_to(rich_snap)

    monkeypatch.setattr(
        mod,
        "_tmux",
        lambda args, **kw: subprocess.CompletedProcess(["tmux"], 0, stdout=f"s1\t%1\t{tmp_path}\t100\tbash\n", stderr=""),
    )
    monkeypatch.setattr(mod, "_http_json", lambda path, timeout=5.0: (_ for _ in ()).throw(OSError("connection refused")))
    kill_called = []
    monkeypatch.setattr(mod, "_kill_tmux_and_wait", lambda **kw: kill_called.append(True))
    monkeypatch.setattr(mod, "_stop_cc_app", lambda: None)
    monkeypatch.setattr(mod, "_start_tmux_clean", lambda **kw: 2222)
    monkeypatch.setattr(mod, "restore_sessions", lambda *a, **kw: (1, 0, []))
    monkeypatch.setattr(mod, "_restart_aux_services", lambda: [])
    monkeypatch.setattr(mod, "_start_cc_app", lambda: (True, ""))
    monkeypatch.setattr(mod.time, "sleep", lambda _s: None)

    # Without --force: fail closed (exit 2), do NOT kill tmux, do NOT overwrite latest.json
    monkeypatch.setattr(sys, "argv", ["comandos-clean-restart"])
    assert mod.main() == 2
    assert kill_called == []
    assert latest.resolve() == rich_snap.resolve()
    assert "/session-feed" in capsys.readouterr().err

    # With --force: proceeds, saves degraded timestamped snapshot, but preserves richer latest.json
    monkeypatch.setattr(sys, "argv", ["comandos-clean-restart", "--force"])
    assert mod.main() == 0
    assert kill_called == [True]
    assert latest.resolve() == rich_snap.resolve()
    assert "cc-dash falló" in capsys.readouterr().err


def test_start_tmux_clean_handles_timeout_expired_and_retries(monkeypatch: pytest.MonkeyPatch):
    """P1 SRE fix: TimeoutExpired in systemctl restart attempt 1 must NOT abort the retry loop."""
    mod = _load_module()
    attempts = {"n": 0}

    def fake_run(cmd, **kwargs):
        if cmd[:3] == ["systemctl", "--user", "restart"]:
            attempts["n"] += 1
            if attempts["n"] == 1:
                raise subprocess.TimeoutExpired(cmd, 30.0)
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    query_calls = {"n": 0}

    def fake_query(**kw):
        query_calls["n"] += 1
        # During attempt 1 timeout check, server isn't up yet; on attempt 2 it is up.
        if attempts["n"] < 2:
            return None, Path("/tmp/tmux-1000/default")
        return 88888, Path("/tmp/tmux-1000/default")

    monkeypatch.setattr(mod.subprocess, "run", fake_run)
    monkeypatch.setattr(mod, "_cleanup_stale_socket", lambda _p: False)
    monkeypatch.setattr(mod, "_query_tmux_server", fake_query)
    monkeypatch.setattr(mod, "_is_tmux_pid_alive", lambda pid: pid == 88888)
    monkeypatch.setattr(mod.time, "sleep", lambda _s: None)

    new_pid = mod._start_tmux_clean(socket=None, old_pid=11111, attempts=2)
    assert new_pid == 88888
    assert attempts["n"] == 2


def test_restore_sessions_isolates_failures_and_returns_nonzero(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """P1 SRE fix: a malformed entry or single tmux new-session failure must not stop
    remaining sessions from restoring, and --restore-only must return exit 1."""
    mod = _load_module()
    monkeypatch.setenv("COMANDOS_CLEAN_RESTART_STATE_DIR", str(tmp_path))

    snap_file = tmp_path / "partial-snap.json"
    snap_file.write_text(
        json.dumps(
            {
                "captured_at": "2026-12-28T00:00:00Z",
                "working": [],
                "sessions": [
                    {"session": "ok-1", "label": "ok-1", "cwd": str(tmp_path)},
                    {"label": "missing-session-key"},
                    {"session": "fail-2", "label": "fail-2"},
                    {"session": "ok-3"},
                ],
            }
        ),
        encoding="utf-8",
    )

    created_names = []

    def fake_tmux(args, **kw):
        if args[:1] == ["list-sessions"]:
            return subprocess.CompletedProcess(["tmux"], 1, stdout="", stderr="no sessions")
        if args[:1] == ["new-session"]:
            sess = args[args.index("-s") + 1]
            if sess == "fail-2":
                return subprocess.CompletedProcess(["tmux"], 1, stdout="", stderr="simulated failure")
            created_names.append(sess)
            return subprocess.CompletedProcess(["tmux"], 0, stdout="", stderr="")
        return subprocess.CompletedProcess(["tmux"], 0, stdout="", stderr="")

    monkeypatch.setattr(mod, "_ensure_tmux_running", lambda socket=None: 12345)
    monkeypatch.setattr(mod, "_tmux", fake_tmux)
    monkeypatch.setattr(sys, "argv", ["comandos-clean-restart", "--tmux-socket", "mock-s", "--restore-only", str(snap_file)])

    rc = mod.main()
    assert rc == 1
    assert created_names == ["ok-1", "ok-3"]


def test_start_cc_app_failure_returns_nonzero_and_warns(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
):
    """P1 SRE fix: if _start_cc_app() fails (systemd-run rc=1), main() must report partial and return 1."""
    mod = _load_module()
    monkeypatch.setenv("COMANDOS_CLEAN_RESTART_STATE_DIR", str(tmp_path))
    monkeypatch.delenv("TMUX", raising=False)
    fake_bin = tmp_path / ".local/bin/cc-app"
    fake_bin.parent.mkdir(parents=True, exist_ok=True)
    fake_bin.write_text("#!/bin/sh\n", encoding="utf-8")
    monkeypatch.setattr(mod, "HOME", tmp_path)

    snap_file = tmp_path / "snap.json"
    snap_file.write_text(json.dumps({"captured_at": "2026-12-28T00:00:00Z", "working": [], "sessions": [{"session": "local"}]}))

    def fake_run(cmd, **kw):
        if cmd[:2] == ["systemd-run", "--user"]:
            return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="dbus unavailable")
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    monkeypatch.setattr(mod.subprocess, "run", fake_run)
    monkeypatch.setattr(mod, "_stop_cc_app", lambda: None)
    monkeypatch.setattr(mod, "_kill_tmux_and_wait", lambda **kw: 1111)
    monkeypatch.setattr(mod, "_start_tmux_clean", lambda **kw: 2222)
    monkeypatch.setattr(mod, "restore_sessions", lambda *a, **kw: (1, 0, []))
    monkeypatch.setattr(mod.time, "sleep", lambda _s: None)
    monkeypatch.setattr(sys, "argv", ["comandos-clean-restart", "--_detached", "--_snapshot", str(snap_file), "--force"])

    rc = mod.main()
    assert rc == 1
    err = capsys.readouterr().err
    assert "dbus unavailable" in err
    assert "cc-app" in err


def test_detached_failure_prints_actionable_recovery_command(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
):
    """P1 SRE fix: if detached restart fails mid-way, print clear recovery command with snapshot path."""
    mod = _load_module()
    monkeypatch.setenv("COMANDOS_CLEAN_RESTART_STATE_DIR", str(tmp_path))
    snap_file = tmp_path / "snap-rec.json"
    snap_file.write_text(json.dumps({"captured_at": "2026-12-28T00:00:00Z", "working": [], "sessions": [{"session": "local"}]}))

    monkeypatch.setattr(mod, "_stop_cc_app", lambda: None)
    monkeypatch.setattr(mod, "_kill_tmux_and_wait", lambda **kw: 1111)
    monkeypatch.setattr(mod, "_start_tmux_clean", lambda **kw: (_ for _ in ()).throw(RuntimeError("tmux boom")))
    monkeypatch.setattr(mod.time, "sleep", lambda _s: None)
    monkeypatch.setattr(sys, "argv", ["comandos-clean-restart", "--_detached", "--_snapshot", str(snap_file), "--force"])

    rc = mod.main()
    assert rc == 1
    err = capsys.readouterr().err
    assert "tmux boom" in err
    assert f"--restore-only {snap_file}" in err


def test_tmux_timeout_in_capture_fails_explicitly_instead_of_empty(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
):
    """P2 SRE fix: tmux list-panes timeout (rc=124) must fail explicitly in --dry-run and normal mode."""
    mod = _load_module()
    monkeypatch.setenv("COMANDOS_CLEAN_RESTART_STATE_DIR", str(tmp_path))
    monkeypatch.setattr(
        mod,
        "_tmux",
        lambda args, **kw: subprocess.CompletedProcess(["tmux"], 124, stdout="", stderr="tmux command timed out after 15.0s"),
    )

    monkeypatch.setattr(sys, "argv", ["comandos-clean-restart", "--tmux-socket", "wedged", "--dry-run"])
    assert mod.main() == 1
    assert "timed out" in capsys.readouterr().err

    monkeypatch.setattr(sys, "argv", ["comandos-clean-restart", "--tmux-socket", "wedged", "--force"])
    assert mod.main() == 1
    assert "timed out" in capsys.readouterr().err


def test_regular_file_at_socket_path_fails_fast_and_ss_iterates_all_pids(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    """P2 SRE fix: a regular file at socket path must fail immediately (<1s) without waiting 45s,
    and _find_socket_listener_pid must check every pid= entry on an ss line."""
    mod = _load_module()
    fake_sock = tmp_path / "not-a-socket"
    fake_sock.write_text("oops", encoding="utf-8")

    monkeypatch.setattr(mod, "_query_tmux_server", lambda **kw: (None, fake_sock))
    t0 = time.monotonic()
    with pytest.raises(RuntimeError, match="not_socket"):
        mod._kill_tmux_and_wait(socket="bad", kill_timeout=45.0)
    assert (time.monotonic() - t0) < 1.0

    ss_line = f'u_str LISTEN 0 128 {fake_sock} 123 * 0 users:(("other",pid=111,fd=3),("tmux: server",pid=222,fd=6))\n'
    monkeypatch.setattr(mod.subprocess, "run", lambda *a, **kw: subprocess.CompletedProcess(["ss"], 0, stdout=ss_line, stderr=""))
    monkeypatch.setattr(mod, "_is_tmux_pid_alive", lambda pid: pid == 222)
    assert mod._find_socket_listener_pid(fake_sock) == 222
