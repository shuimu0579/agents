"""Supervise multi-model external CLI fallback chains (ADR 0018).

Runs as an isolated supervisor (`python3 -I`) exec'd by tools/agent-cli.sh when a
route has multiple models. Owns the direct backend process group and an isolated
heartbeat timer so cancellation kills the entire CLI tree without PID reuse and
normal exit closes caller stdout/stderr pipes immediately.
"""
import os
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

DEFAULT_HEARTBEAT_SEC = "30"
TRUSTED_SLEEP_BINS = ("/bin/sleep", "/usr/bin/sleep")
VALID_INTERVAL_RE = re.compile(r"\d+(?:\.\d+)?")


def resolve_sleep_bin():
    """Return a trusted system sleep binary outside PATH, or None."""
    for path in TRUSTED_SLEEP_BINS:
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


def resolve_heartbeat_interval():
    """Return the heartbeat interval in seconds (default 30, bounded test seam)."""
    raw = os.environ.get("FLEET_CLI_HEARTBEAT_SEC", "").strip()
    if not raw or not VALID_INTERVAL_RE.fullmatch(raw):
        return DEFAULT_HEARTBEAT_SEC
    try:
        val = float(raw)
    except ValueError:
        return DEFAULT_HEARTBEAT_SEC
    if val < 0.05 or val > 3600.0:
        return DEFAULT_HEARTBEAT_SEC
    return raw


def exit_status_from_returncode(rc):
    """Translate Popen.returncode to shell exit status."""
    return rc if rc >= 0 else 128 + (-rc)


def drain_pipe(fd):
    """Drain pending wakeup bytes from a non-blocking pipe fd."""
    while True:
        try:
            chunk = os.read(fd, 1024)
            if not chunk:
                break
        except BlockingIOError:
            break
        except OSError:
            break


def _write_stderr(text):
    try:
        sys.stderr.write(text)
        sys.stderr.flush()
    except OSError:
        pass


def _copy_file_to_stdout(path):
    if not path or not os.path.exists(path):
        return
    try:
        with open(path, "rb") as f:
            while True:
                chunk = f.read(65536)
                if not chunk:
                    break
                sys.stdout.buffer.write(chunk)
        sys.stdout.buffer.flush()
    except BrokenPipeError:
        pass
    except OSError:
        pass


def build_backend_cmd(cli, cli_bin, model, settings, prompt):
    """Build pinned argv for a backend attempt without shell indirection."""
    if cli == "agy":
        cmd = [
            cli_bin,
            "--dangerously-skip-permissions",
            "--disable-slash-commands",
            "--model",
            model,
        ]
        if settings:
            cmd.extend(["--settings", settings])
        cmd.append(f"--print={prompt}")
        return cmd
    if cli == "codex":
        return [
            cli_bin,
            "exec",
            "--ignore-user-config",
            "--dangerously-bypass-approvals-and-sandbox",
            "-m",
            model,
            "-c",
            "model_reasoning_effort=xhigh",
            "-",
        ]
    if cli == "grok":
        return [
            cli_bin,
            "--always-approve",
            "--permission-mode",
            "bypassPermissions",
            "--model",
            model,
            "-p",
            prompt,
        ]
    return None


def spawn_timer(sleep_bin, interval_str):
    """Start an isolated timer process with standard streams closed/devnull."""
    if not sleep_bin:
        return None
    try:
        return subprocess.Popen(
            [sleep_bin, interval_str],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            close_fds=True,
            start_new_session=True,
        )
    except OSError:
        return None


def stop_timer(timer):
    """Terminate and reap an active timer process; no-op if already exited."""
    if timer is None or timer.poll() is not None:
        return None
    try:
        timer.terminate()
    except OSError:
        pass
    try:
        timer.wait(timeout=1.0)
    except subprocess.TimeoutExpired:
        try:
            timer.kill()
        except OSError:
            pass
        try:
            timer.wait()
        except OSError:
            pass
    except OSError:
        pass
    return None


def _killpg_safe(pgid, sig):
    try:
        os.killpg(pgid, sig)
        return True
    except (ProcessLookupError, PermissionError, OSError):
        return False


def _child_exited_nowait(pid):
    try:
        res = os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT | os.WNOHANG)
        return res is not None and res.si_pid == pid
    except ChildProcessError:
        return True


def cancel_child_group(child, wake_r, grace_sec=1.0):
    """Send SIGTERM to child's process group, escalate to SIGKILL, and reap child."""
    if child is None or child.returncode is not None:
        return
    pgid = child.pid
    _killpg_safe(pgid, signal.SIGTERM)

    has_waitid = hasattr(os, "waitid") and hasattr(os, "WEXITED") and hasattr(os, "WNOWAIT")
    deadline = time.monotonic() + grace_sec

    if has_waitid:
        exited = False
        while True:
            if _child_exited_nowait(child.pid):
                exited = True
                break
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            try:
                ready, _, _ = select.select([wake_r], [], [], min(remaining, 0.05))
                if ready:
                    drain_pipe(wake_r)
            except InterruptedError:
                pass
        if not exited:
            _killpg_safe(pgid, signal.SIGKILL)
        elif _killpg_safe(pgid, 0):
            # Child is an unreaped zombie so pgid is still pinned; give descendants
            # a brief moment to handle SIGTERM before SIGKILLing any stragglers.
            settle_deadline = time.monotonic() + 0.1
            while time.monotonic() < settle_deadline:
                if sys.platform == "darwin" and not _killpg_safe(pgid, 0):
                    break
                time.sleep(0.01)
            _killpg_safe(pgid, signal.SIGKILL)
        try:
            child.wait()
        except OSError:
            pass
        return

    while True:
        if child.poll() is not None:
            return
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        try:
            ready, _, _ = select.select([wake_r], [], [], min(remaining, 0.05))
            if ready:
                drain_pipe(wake_r)
        except InterruptedError:
            pass
    _killpg_safe(pgid, signal.SIGKILL)
    try:
        child.wait()
    except OSError:
        pass


def supervise_attempt(
    cmd,
    out_path,
    attempt,
    total,
    model,
    stdin_path,
    sleep_bin,
    interval_str,
    wake_r,
    get_cancel_sig,
):
    """Run one backend attempt with stderr heartbeat; return exit status or None if cancelled."""
    if get_cancel_sig() is not None:
        return None
    _write_stderr(f"agent-cli: attempt {attempt}/{total} model={model} started\n")
    if get_cancel_sig() is not None:
        return None

    started = time.monotonic()
    in_f = None
    out_f = None
    try:
        out_f = open(out_path, "wb")
        if stdin_path is not None:
            in_f = open(stdin_path, "rb")
        child = subprocess.Popen(
            cmd,
            stdin=in_f if in_f is not None else subprocess.DEVNULL,
            stdout=out_f,
            stderr=None,
            close_fds=True,
            start_new_session=True,
        )
    except OSError:
        _write_stderr("agent-cli: failed to execute backend\n")
        return 2
    finally:
        if out_f is not None:
            try:
                out_f.close()
            except OSError:
                pass
        if in_f is not None:
            try:
                in_f.close()
            except OSError:
                pass

    if get_cancel_sig() is not None:
        cancel_child_group(child, wake_r)
        return None

    heartbeat_enabled = sleep_bin is not None
    timer = spawn_timer(sleep_bin, interval_str) if heartbeat_enabled else None
    if timer is None:
        heartbeat_enabled = False

    try:
        while True:
            if get_cancel_sig() is not None:
                timer = stop_timer(timer)
                cancel_child_group(child, wake_r)
                return None

            child_rc = child.poll()
            if child_rc is not None:
                timer = stop_timer(timer)
                return exit_status_from_returncode(child_rc)

            if timer is not None:
                timer_rc = timer.poll()
                if timer_rc is not None:
                    timer = None
                    child_rc = child.poll()
                    if child_rc is not None:
                        return exit_status_from_returncode(child_rc)
                    if get_cancel_sig() is not None:
                        cancel_child_group(child, wake_r)
                        return None
                    if timer_rc != 0:
                        heartbeat_enabled = False
                    else:
                        elapsed = int(time.monotonic() - started)
                        _write_stderr(
                            f"agent-cli: still running: attempt {attempt}/{total} "
                            f"model={model} elapsed={elapsed}s\n"
                        )
                        if heartbeat_enabled:
                            timer = spawn_timer(sleep_bin, interval_str)
                            if timer is None:
                                heartbeat_enabled = False
                    continue

            try:
                ready, _, _ = select.select([wake_r], [], [], 1.0)
            except InterruptedError:
                ready = []
            if ready:
                drain_pipe(wake_r)
    finally:
        timer = stop_timer(timer)


def main(argv=None):
    if argv is None:
        argv = sys.argv[1:]

    wake_r, wake_w = os.pipe()
    os.set_blocking(wake_r, False)
    os.set_blocking(wake_w, False)
    signal.set_wakeup_fd(wake_w, warn_on_full_buffer=False)

    cancel_sig = [None]

    def on_cancel(signum, _frame):
        if cancel_sig[0] is None:
            cancel_sig[0] = signum

    signal.signal(signal.SIGINT, on_cancel)
    signal.signal(signal.SIGTERM, on_cancel)
    signal.signal(signal.SIGCHLD, lambda _s, _f: None)

    tmpdir = None
    try:
        # Pop prompt immediately so neither backend children nor timers inherit it.
        prompt = os.environ.pop("FLEET_CLI_PROMPT", None)

        if len(argv) < 4 or (len(argv) - 2) % 2 != 0:
            _write_stderr("agent-cli: invalid supervisor invocation\n")
            return 2

        cli = argv[0]
        cli_bin = argv[1]
        if cli not in ("agy", "codex", "grok"):
            _write_stderr(f"agent-cli: unknown backend {cli}\n")
            return 2

        if prompt is None or not prompt.strip():
            _write_stderr("agent-cli: empty prompt\n")
            return 2

        models = [(argv[i], argv[i + 1]) for i in range(2, len(argv), 2)]
        if not models or any(not m for m, _ in models):
            _write_stderr("agent-cli: role has no external CLI model\n")
            return 2

        if cancel_sig[0] is not None:
            return 128 + cancel_sig[0]

        try:
            tmpdir = tempfile.mkdtemp(prefix="agent-cli.")
        except OSError:
            _write_stderr("agent-cli: cannot create attempt directory\n")
            return 2

        stdin_path = None
        if cli == "codex":
            stdin_path = os.path.join(tmpdir, "prompt.stdin")
            fd = os.open(stdin_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write((prompt + "\n").encode("utf-8"))

        sleep_bin = resolve_sleep_bin()
        interval_str = resolve_heartbeat_interval()
        total = len(models)
        last_out = None
        last_rc = 0

        for attempt, (model, settings) in enumerate(models, start=1):
            if cancel_sig[0] is not None:
                return 128 + cancel_sig[0]

            out_path = os.path.join(tmpdir, f"attempt-{attempt}.out")
            cmd = build_backend_cmd(cli, cli_bin, model, settings, prompt)
            if cmd is None:
                _write_stderr(f"agent-cli: unknown backend {cli}\n")
                return 2

            rc = supervise_attempt(
                cmd,
                out_path,
                attempt,
                total,
                model,
                stdin_path,
                sleep_bin,
                interval_str,
                wake_r,
                lambda: cancel_sig[0],
            )
            if rc is None or cancel_sig[0] is not None:
                sig = cancel_sig[0] if cancel_sig[0] is not None else signal.SIGTERM
                return 128 + sig

            if rc == 0:
                _copy_file_to_stdout(out_path)
                return 0

            if rc >= 128:
                _copy_file_to_stdout(out_path)
                return rc

            if attempt < total:
                try:
                    os.unlink(out_path)
                except OSError:
                    pass
                _write_stderr(
                    f"agent-cli: {model} exited {rc}; trying {models[attempt][0]}\n"
                )

            last_out = out_path
            last_rc = rc

        if cancel_sig[0] is not None:
            return 128 + cancel_sig[0]

        _copy_file_to_stdout(last_out)
        _write_stderr(f"agent-cli: all models failed; last exit {last_rc}\n")
        return last_rc
    finally:
        signal.set_wakeup_fd(-1)
        for fd in (wake_r, wake_w):
            try:
                os.close(fd)
            except OSError:
                pass
        if tmpdir is not None:
            shutil.rmtree(tmpdir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
