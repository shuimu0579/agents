"""Unit tests for hooks/lib/py/cli_dispatch.py and policy.py (F21).

Run with:
  python3 -I -B tests/cli_dispatch_test.py
"""
import hashlib
import io
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

TESTS_DIR = os.path.dirname(os.path.realpath(__file__))
REPO_ROOT = os.path.dirname(TESTS_DIR)
PY_DIR = os.path.join(REPO_ROOT, "hooks", "lib", "py")
if PY_DIR not in sys.path:
    sys.path.insert(0, PY_DIR)

import cli_dispatch as cd  # noqa: E402
import policy  # noqa: E402


def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _clean_git_env(home, tmpdir):
    return {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": home,
        "TMPDIR": tmpdir,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_TERMINAL_PROMPT": "0",
    }


def _git(cwd, home, tmpdir, *args):
    return subprocess.run(
        ["git", "-c", "core.hooksPath=/dev/null", *args],
        cwd=cwd,
        env=_clean_git_env(home, tmpdir),
        capture_output=True,
        text=True,
        check=True,
    )


def _init_git_repo(path, home, tmpdir, commit=True):
    os.makedirs(path, exist_ok=True)
    _git(path, home, tmpdir, "init", "-q")
    _git(path, home, tmpdir, "config", "user.email", "test@example.com")
    _git(path, home, tmpdir, "config", "user.name", "Test")
    if commit:
        with open(os.path.join(path, "app.txt"), "w", encoding="utf-8") as fh:
            fh.write("base\n")
        _git(path, home, tmpdir, "add", "app.txt")
        _git(path, home, tmpdir, "commit", "-qm", "init")


class CliDispatchUnitTests(unittest.TestCase):
    def setUp(self):
        self.tmpd = tempfile.mkdtemp(prefix="cli-dispatch-ut.")
        self.home = os.path.realpath(os.path.join(self.tmpd, "home"))
        os.makedirs(os.path.join(self.home, ".cache"), mode=0o700, exist_ok=True)
        # Positive shims must live outside /tmp and fleet root; use real $HOME/.cache.
        real_cache = os.path.join(os.path.expanduser("~"), ".cache")
        os.makedirs(real_cache, mode=0o700, exist_ok=True)
        self.shim_root = tempfile.mkdtemp(prefix="fleet-ut-shims.", dir=real_cache)
        os.chmod(self.shim_root, 0o700)
        self.fleet = os.path.join(self.tmpd, "fleet")
        os.makedirs(os.path.join(self.fleet, "tools"), exist_ok=True)
        os.makedirs(os.path.join(self.fleet, "config"), exist_ok=True)

    def tearDown(self):
        for root in (self.shim_root, self.tmpd):
            for dirpath, dirnames, filenames in os.walk(root):
                for name in dirnames:
                    p = os.path.join(dirpath, name)
                    if not os.path.islink(p):
                        try:
                            os.chmod(p, 0o755)
                        except OSError:
                            pass
                for name in filenames:
                    p = os.path.join(dirpath, name)
                    if not os.path.islink(p):
                        try:
                            os.chmod(p, 0o644)
                        except OSError:
                            pass
            shutil.rmtree(root, ignore_errors=True)

    def _make_shim(self, name, body):
        path = os.path.join(self.shim_root, name)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(body)
        os.chmod(path, 0o755)
        # Pre-warm newly created executable to avoid macOS first-exec scan races.
        warm = subprocess.run([path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
        self.assertEqual(warm.returncode, 0, f"shim pre-warm failed for {name}: rc={warm.returncode}")
        return path

    def _write_pin(self, mapping):
        pin_path = os.path.join(self.fleet, "tools", "cli-sha256")
        with open(pin_path, "w", encoding="utf-8") as fh:
            for backend, digest in mapping.items():
                fh.write(f"{backend} {digest}\n")
        return pin_path

    # --- build_backend_cmd --------------------------------------------------

    def test_build_backend_cmd_all_backends_and_modes(self):
        for backend in ("agy", "codex", "grok"):
            ro = cd.build_backend_cmd(backend, f"/bin/{backend}", "m-test", "readonly", "hello")
            rw = cd.build_backend_cmd(backend, f"/bin/{backend}", "m-test", "full", "hello")
            self.assertIsNotNone(ro)
            self.assertIsNotNone(rw)
            self.assertEqual(ro[0], f"/bin/{backend}")
            self.assertEqual(rw[0], f"/bin/{backend}")

        agy_ro = cd.build_backend_cmd("agy", "/bin/agy", "gemini-pro-orchestrator-neon", "readonly", "p")
        self.assertIn("--sandbox", agy_ro)
        self.assertNotIn("--dangerously-skip-permissions", agy_ro)
        settings = json.loads(agy_ro[agy_ro.index("--settings") + 1])
        self.assertIn("orchestrator", settings)
        # Independent literal expectations (must not self-verify against cd.READONLY_DENY_RULES).
        self.assertEqual(settings["permissions"]["deny"], ["write_file(*)", "edit_file(*)", "command(*)"])
        # Ensure MODEL_SETTINGS constant was not mutated by readonly permissions.
        self.assertNotIn("permissions", cd.MODEL_SETTINGS["gemini-pro-orchestrator-neon"])

        agy_other = cd.build_backend_cmd("agy", "/bin/agy", "gemini-helium-xhigh", "full", "p")
        self.assertIn("--dangerously-skip-permissions", agy_other)
        self.assertNotIn("--settings", agy_other)

        codex_ro = cd.build_backend_cmd("codex", "/bin/codex", "gpt-x", "readonly", "p")
        self.assertIn("-s", codex_ro)
        self.assertIn("read-only", codex_ro)
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", codex_ro)

        codex_rw = cd.build_backend_cmd("codex", "/bin/codex", "gpt-x", "full", "p")
        self.assertIn("--dangerously-bypass-approvals-and-sandbox", codex_rw)

        grok_ro = cd.build_backend_cmd("grok", "/bin/grok", "grok-x", "readonly", "p")
        self.assertIn("--sandbox", grok_ro)
        self.assertIn("read-only", grok_ro)
        self.assertEqual(grok_ro[grok_ro.index("--tools") + 1], "read_file,grep,list_dir")
        self.assertNotIn("bypassPermissions", grok_ro)

        grok_rw = cd.build_backend_cmd("grok", "/bin/grok", "grok-x", "full", "p")
        self.assertIn("bypassPermissions", grok_rw)

        self.assertIsNone(cd.build_backend_cmd("unknown", "/bin/x", "m", "readonly", "p"))

    # --- _read_pin_manifest & verify_pin -----------------------------------

    def test_read_pin_manifest_negative_matrix(self):
        missing = os.path.join(self.tmpd, "does-not-exist")
        self.assertIsNone(cd._read_pin_manifest(missing))

        real_ok = os.path.join(self.tmpd, "real-pin")
        hex64 = "a" * 64
        with open(real_ok, "w", encoding="utf-8") as fh:
            fh.write(f"agy {hex64.upper()}\n")
        self.assertEqual(cd._read_pin_manifest(real_ok), {"agy": hex64})

        sym = os.path.join(self.tmpd, "sym-pin")
        os.symlink(real_ok, sym)
        self.assertIsNone(cd._read_pin_manifest(sym))

        fifo = os.path.join(self.tmpd, "fifo-pin")
        os.mkfifo(fifo)
        self.assertIsNone(cd._read_pin_manifest(fifo))

        dpath = os.path.join(self.tmpd, "dir-pin")
        os.makedirs(dpath)
        self.assertIsNone(cd._read_pin_manifest(dpath))

        oversize = os.path.join(self.tmpd, "big-pin")
        with open(oversize, "w", encoding="utf-8") as fh:
            fh.write("#" + ("x" * 70000) + "\n")
        self.assertIsNone(cd._read_pin_manifest(oversize))

        bad_utf8 = os.path.join(self.tmpd, "utf8-pin")
        with open(bad_utf8, "wb") as fh:
            fh.write(b"\xff\xfe\xfd")
        self.assertIsNone(cd._read_pin_manifest(bad_utf8))

        bad_cases = [
            "agy\n",
            f"agy {hex64} extra\n",
            f"agy {hex64}\nagy {hex64}\n",
            f"other {hex64}\n",
            f"agy {'a' * 63}\n",
            f"agy {'g' * 64}\n",
        ]
        for idx, content in enumerate(bad_cases):
            p = os.path.join(self.tmpd, f"bad-{idx}")
            with open(p, "w", encoding="utf-8") as fh:
                fh.write(content)
            self.assertIsNone(cd._read_pin_manifest(p), f"case {idx} should fail: {content!r}")

    def test_verify_pin_matches_and_detects_tamper_and_missing(self):
        agy = self._make_shim("agy", "#!/bin/sh\necho ok\n")
        digest = _sha256_file(agy)
        self._write_pin({"agy": digest})
        self.assertTrue(cd.verify_pin(self.fleet, "agy", agy))
        self.assertFalse(cd.verify_pin(self.fleet, "codex", agy))
        with open(agy, "a", encoding="utf-8") as fh:
            fh.write("# tampered\n")
        self.assertFalse(cd.verify_pin(self.fleet, "agy", agy))

    # --- resolve_cli_bin & trust chain -------------------------------------

    def test_resolve_cli_bin_trust_checks(self):
        self.assertEqual(cd.resolve_cli_bin(self.fleet, "nope", raw_path=self.shim_root, home=self.home), (None, 126))
        with mock.patch.dict(os.environ, {"HOME": self.home}, clear=False):
            # Also neutralize /opt/homebrew/bin and /usr/local/bin fallback lookups in this unit test.
            real_exists = os.path.exists
            def _hide_std_bins(p):
                if p.startswith(("/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/", "/bin/")):
                    return False
                return real_exists(p)
            with mock.patch("os.path.exists", side_effect=_hide_std_bins), \
                 mock.patch("os.path.islink", side_effect=_hide_std_bins):
                self.assertEqual(cd.resolve_cli_bin(self.fleet, "agy", raw_path=self.shim_root, home=self.home), (None, 127))

        self.assertTrue(cd.is_under_forbidden("/tmp/agy", self.fleet))
        self.assertTrue(cd.is_under_forbidden("/var/tmp/agy", self.fleet))
        self.assertTrue(cd.is_under_forbidden(os.path.join(self.fleet, "tools", "agy"), self.fleet))

        # Non-executable file is skipped (returns 127).
        nonexec = os.path.join(self.shim_root, "codex")
        with open(nonexec, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        os.chmod(nonexec, 0o644)
        real_exists = os.path.exists
        def _hide_std_codex(p):
            if p.startswith(("/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/", "/bin/")):
                return False
            return real_exists(p)
        with mock.patch("os.path.exists", side_effect=_hide_std_codex), \
             mock.patch("os.path.islink", side_effect=_hide_std_codex):
            self.assertEqual(cd.resolve_cli_bin(self.fleet, "codex", raw_path=self.shim_root, home=self.home), (None, 127))

        # World-writable executable is refused (126).
        ww_dir = os.path.join(self.shim_root, "ww")
        os.makedirs(ww_dir)
        os.chmod(ww_dir, 0o755)
        ww_bin = os.path.join(ww_dir, "grok")
        with open(ww_bin, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        os.chmod(ww_bin, 0o777)
        self.assertEqual(cd.resolve_cli_bin(self.fleet, "grok", raw_path=ww_dir, home=self.home), (None, 126))

        # World-writable parent dir is refused (126).
        ww_parent = os.path.join(self.shim_root, "wwp")
        os.makedirs(ww_parent)
        os.chmod(ww_parent, 0o777)
        wp_bin = os.path.join(ww_parent, "agy")
        with open(wp_bin, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        os.chmod(wp_bin, 0o755)
        self.assertEqual(cd.resolve_cli_bin(self.fleet, "agy", raw_path=ww_parent, home=self.home), (None, 126))

        # Symlink pointing into /tmp is refused (126). Explicitly use dir="/tmp"
        # because TMPDIR on macOS points to /var/folders/... rather than /tmp.
        tmp_dir = tempfile.mkdtemp(prefix="cli-tmp-target.", dir="/tmp")
        try:
            tmp_bin = os.path.join(tmp_dir, "agy")
            with open(tmp_bin, "w", encoding="utf-8") as fh:
                fh.write("#!/bin/sh\nexit 0\n")
            os.chmod(tmp_bin, 0o755)
            sym_dir = os.path.join(self.shim_root, "sym")
            os.makedirs(sym_dir)
            os.symlink(tmp_bin, os.path.join(sym_dir, "agy"))
            self.assertEqual(cd.resolve_cli_bin(self.fleet, "agy", raw_path=sym_dir, home=self.home), (None, 126))
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)

    # --- _reap_process_group SIGKILL escalation ----------------------------

    def test_reap_process_group_escalates_to_sigkill(self):
        wake_r, wake_w = os.pipe()
        os.set_blocking(wake_r, False)
        os.set_blocking(wake_w, False)
        ready_file = os.path.join(self.tmpd, "term-ready")
        gc_file = os.path.join(self.tmpd, "gc-pid")
        child = subprocess.Popen(
            [
                "/bin/sh",
                "-c",
                "trap '' TERM; sleep 30 & echo $! > \"$2\"; printf ready > \"$1\"; wait",
                "--",
                ready_file,
                gc_file,
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        try:
            deadline = time.monotonic() + 3.0
            while time.monotonic() < deadline and not (os.path.exists(ready_file) and os.path.exists(gc_file)):
                time.sleep(0.02)
            self.assertTrue(os.path.exists(ready_file), "child never registered TERM trap")
            with open(gc_file, encoding="utf-8") as fh:
                gc_pid = int(fh.read().strip())
            t0 = time.monotonic()
            cd._reap_process_group(child, wake_r, grace_sec=0.25, force_term=True)
            dt = time.monotonic() - t0
            self.assertEqual(child.returncode, -signal.SIGKILL)
            self.assertGreaterEqual(dt, 0.2)
            self.assertLess(dt, 3.0)
            with self.assertRaises(ProcessLookupError):
                os.kill(child.pid, 0)
            # Confirm grandchild in the same process group was also reaped/killed.
            gc_dead = False
            gc_deadline = time.monotonic() + 1.0
            while time.monotonic() < gc_deadline:
                try:
                    os.kill(gc_pid, 0)
                    time.sleep(0.02)
                except ProcessLookupError:
                    gc_dead = True
                    break
            self.assertTrue(gc_dead, f"grandchild {gc_pid} survived killpg")
        finally:
            if child.returncode is None:
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except OSError:
                    pass
            os.close(wake_r)
            os.close(wake_w)

    # --- _run_chain behavioral matrix --------------------------------------

    def _run_chain_capture(self, access_mode, chain, cwd, path_dir, extra_env=None):
        old_cwd = os.getcwd()
        old_stdout = sys.stdout
        old_stderr_fd = os.dup(2)
        prev_handlers = {
            s: signal.getsignal(s)
            for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGCHLD)
        }
        out_buf = io.BytesIO()
        fake_out = io.TextIOWrapper(out_buf, encoding="utf-8")
        err_tmp = tempfile.TemporaryFile()
        try:
            os.chdir(cwd)
            sys.stdout = fake_out
            os.dup2(err_tmp.fileno(), 2)
            clean_env = {k: v for k, v in os.environ.items() if not k.startswith("FLEET_CLI_")}
            clean_env["PATH"] = path_dir + os.pathsep + os.environ.get("PATH", "")
            clean_env["HOME"] = self.home
            if extra_env:
                clean_env.update(extra_env)
            with mock.patch.dict(os.environ, clean_env, clear=True):
                rc = cd._run_chain(self.fleet, access_mode, chain, "probe")
            fake_out.flush()
            err_tmp.seek(0)
            err_text = err_tmp.read().decode("utf-8", "replace")
            return rc, out_buf.getvalue().decode("utf-8", "replace"), err_text
        finally:
            for sig, handler in prev_handlers.items():
                try:
                    signal.signal(sig, handler)
                except (OSError, ValueError):
                    pass
            os.dup2(old_stderr_fd, 2)
            os.close(old_stderr_fd)
            err_tmp.close()
            os.chdir(old_cwd)
            sys.stdout = old_stdout

    def test_run_chain_restores_signal_handlers_even_on_mkdtemp_failure(self):
        sigs = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGCHLD)
        before = {s: signal.getsignal(s) for s in sigs}
        old_cwd = os.getcwd()
        old_stdout = sys.stdout
        orig_r = None
        orig_w = None
        prev_wfd = None
        old_stderr_fd = None
        err_tmp = None
        try:
            orig_r, orig_w = os.pipe()
            os.set_blocking(orig_r, False)
            os.set_blocking(orig_w, False)
            prev_wfd = signal.set_wakeup_fd(orig_w, warn_on_full_buffer=False)
            old_stderr_fd = os.dup(2)
            err_tmp = tempfile.TemporaryFile()
            # Path 1: mkdtemp OSError — call _run_chain directly with zero harness handler restore.
            with mock.patch.object(tempfile, "mkdtemp", side_effect=OSError("disk full")):
                rc = cd._run_chain(self.fleet, "readonly", [("agy", "m1")], "probe")
            self.assertEqual(rc, 2)
            self.assertEqual({s: signal.getsignal(s) for s in sigs}, before)
            self.assertEqual(signal.set_wakeup_fd(orig_w, warn_on_full_buffer=False), orig_w)

            # Path 2: normal success — call _run_chain directly and verify immediately on return.
            agy = self._make_shim("agy", "#!/bin/sh\necho ok-sig\nexit 0\n")
            self._write_pin({"agy": _sha256_file(agy)})
            out_buf = io.BytesIO()
            fake_out = io.TextIOWrapper(out_buf, encoding="utf-8")
            clean_env = {k: v for k, v in os.environ.items() if not k.startswith("FLEET_CLI_")}
            clean_env["PATH"] = self.shim_root + os.pathsep + os.environ.get("PATH", "")
            clean_env["HOME"] = self.home
            os.chdir(self.tmpd)
            sys.stdout = fake_out
            os.dup2(err_tmp.fileno(), 2)
            with mock.patch.dict(os.environ, clean_env, clear=True):
                rc_ok = cd._run_chain(self.fleet, "readonly", [("agy", "m1")], "probe")
            # Assert signal handlers & nondefault wakeup fd immediately after _run_chain returns.
            self.assertEqual({s: signal.getsignal(s) for s in sigs}, before)
            self.assertEqual(signal.set_wakeup_fd(orig_w, warn_on_full_buffer=False), orig_w)
            fake_out.flush()
            self.assertEqual(rc_ok, 0)
            self.assertEqual(out_buf.getvalue().decode("utf-8", "replace").strip(), "ok-sig")
        finally:
            if old_stderr_fd is not None:
                os.dup2(old_stderr_fd, 2)
                os.close(old_stderr_fd)
            if err_tmp is not None:
                err_tmp.close()
            os.chdir(old_cwd)
            sys.stdout = old_stdout
            for sig, handler in before.items():
                try:
                    signal.signal(sig, handler)
                except (OSError, ValueError):
                    pass
            if prev_wfd is not None:
                try:
                    signal.set_wakeup_fd(prev_wfd)
                except (OSError, ValueError):
                    signal.set_wakeup_fd(-1)
            if orig_r is not None:
                os.close(orig_r)
            if orig_w is not None:
                os.close(orig_w)

    def test_main_require_readonly_enforces_at_dispatch(self):
        err_buf = io.BytesIO()
        class _FakeStdErr:
            def __init__(self, buf):
                self.buffer = buf
        with mock.patch.object(cd, "_run_chain", return_value=0) as m_run, \
             mock.patch.object(sys, "stderr", _FakeStdErr(err_buf)):
            rc_deny = cd.main([REPO_ROOT, "--require-readonly", "vorenus", "probe"])
            self.assertEqual(rc_deny, 2)
            self.assertIn("refusing non-readonly role", err_buf.getvalue().decode("utf-8"))
            m_run.assert_not_called()

            rc_allow = cd.main([REPO_ROOT, "--require-readonly", "mark", "probe"])
            self.assertEqual(rc_allow, 0)
            self.assertEqual(m_run.call_count, 1)
            self.assertEqual(m_run.call_args.args[1], "readonly")

    def test_read_pin_manifest_rejects_each_invalid_shape(self):
        valid_hex = "a" * 64
        p_ok = os.path.join(self.tmpd, "pin-ok")
        with open(p_ok, "w", encoding="utf-8") as fh:
            fh.write(f"agy {valid_hex}\ncodex {'b' * 64}\n")
        self.assertEqual(cd._read_pin_manifest(p_ok), {"agy": valid_hex, "codex": "b" * 64})
        self.assertIsNone(cd._read_pin_manifest(os.path.join(self.tmpd, "pin-missing")))
        p_sym = os.path.join(self.tmpd, "pin-sym")
        os.symlink(p_ok, p_sym)
        self.assertIsNone(cd._read_pin_manifest(p_sym))
        invalid_contents = {
            "malformed": f"agy {valid_hex} extra\n",
            "duplicate": f"agy {valid_hex}\nagy {valid_hex}\n",
            "unknown": f"bogus {valid_hex}\n",
            "shorthex": f"agy {'a' * 63}\n",
            "nonhex": f"agy {'g' * 64}\n",
        }
        for label, body in invalid_contents.items():
            p_bad = os.path.join(self.tmpd, f"pin-{label}")
            with open(p_bad, "w", encoding="utf-8") as fh:
                fh.write(body)
            self.assertIsNone(cd._read_pin_manifest(p_bad), label)

    def test_run_chain_signal_exit_does_not_fallback(self):
        marker = os.path.join(self.tmpd, "sig-a2-ran")
        agy = self._make_shim(
            "agy",
            "#!/bin/sh\n"
            "if [ \"$1\" = \"--sandbox\" ] || [ \"$1\" = \"--dangerously-skip-permissions\" ]; then\n"
            "  printf 'before-kill\\n'\n"
            "  kill -KILL $$\n"
            "fi\n"
            "exit 0\n",
        )
        codex = self._make_shim("codex", "#!/bin/sh\n[ \"$1\" = \"exec\" ] && echo ran > \"$MARKER_FILE\"\nexit 0\n")
        self._write_pin({"agy": _sha256_file(agy), "codex": _sha256_file(codex)})
        repo = os.path.join(self.tmpd, "sig-repo")
        _init_git_repo(repo, self.home, self.tmpd)
        rc, out, _err = self._run_chain_capture(
            "full", [("agy", "m1"), ("codex", "m2")], repo, self.shim_root, {"MARKER_FILE": marker}
        )
        self.assertEqual(rc, 137)
        self.assertIn("before-kill", out)
        self.assertFalse(os.path.exists(marker))

    def test_run_chain_permanent_exit_does_not_fallback(self):
        marker = os.path.join(self.tmpd, "perm-a2-ran")
        for perm_rc in (2, 126, 127):
            if os.path.exists(marker):
                os.unlink(marker)
            agy = self._make_shim(
                "agy",
                f"#!/bin/sh\nif [ \"$#\" -gt 0 ]; then printf 'perm-{perm_rc}\\n'; exit {perm_rc}; fi\nexit 0\n",
            )
            codex = self._make_shim("codex", "#!/bin/sh\nif [ \"$#\" -gt 0 ]; then echo ran > \"$MARKER_FILE\"; fi\nexit 0\n")
            self._write_pin({"agy": _sha256_file(agy), "codex": _sha256_file(codex)})
            repo = os.path.join(self.tmpd, f"perm-repo-{perm_rc}")
            _init_git_repo(repo, self.home, self.tmpd)
            rc, out, err = self._run_chain_capture(
                "full", [("agy", "m1"), ("codex", "m2")], repo, self.shim_root, {"MARKER_FILE": marker}
            )
            self.assertEqual(rc, perm_rc)
            self.assertIn(f"perm-{perm_rc}", out)
            self.assertIn(f"permanent exit {perm_rc}", err)
            self.assertFalse(os.path.exists(marker))

    def test_run_chain_all_failed_returns_last_exit_and_stdout(self):
        seq_log = os.path.join(self.tmpd, "allfail-seq.log")
        agy = self._make_shim("agy", "#!/bin/sh\nif [ \"$#\" -gt 0 ]; then echo agy >> \"$SEQ_LOG\"; echo first-fail; exit 3; fi\nexit 0\n")
        grok = self._make_shim("grok", "#!/bin/sh\nif [ \"$#\" -gt 0 ]; then echo grok >> \"$SEQ_LOG\"; echo last-fail; exit 7; fi\nexit 0\n")
        self._write_pin({"agy": _sha256_file(agy), "grok": _sha256_file(grok)})
        repo = os.path.join(self.tmpd, "allfail-repo")
        _init_git_repo(repo, self.home, self.tmpd)
        rc, out, err = self._run_chain_capture(
            "full", [("agy", "m1"), ("grok", "m2")], repo, self.shim_root, {"SEQ_LOG": seq_log}
        )
        self.assertEqual(rc, 7)
        with open(seq_log, encoding="utf-8") as fh:
            self.assertEqual(fh.read().splitlines(), ["agy", "grok"])
        self.assertEqual(out.strip(), "last-fail")
        self.assertIn("all models failed; last exit 7", err)

    def test_run_chain_readonly_allows_fallback_in_nongit_dir(self):
        seq_log = os.path.join(self.tmpd, "ro-seq.log")
        agy = self._make_shim("agy", "#!/bin/sh\nif [ \"$#\" -gt 0 ]; then echo agy >> \"$SEQ_LOG\"; echo a1-err; exit 1; fi\nexit 0\n")
        grok = self._make_shim("grok", "#!/bin/sh\nif [ \"$#\" -gt 0 ]; then echo grok >> \"$SEQ_LOG\"; echo grok-ok; exit 0; fi\nexit 0\n")
        self._write_pin({"agy": _sha256_file(agy), "grok": _sha256_file(grok)})
        nongit = os.path.join(self.tmpd, "nongit-ro")
        os.makedirs(nongit)
        rc, out, _err = self._run_chain_capture(
            "readonly", [("agy", "m1"), ("grok", "m2")], nongit, self.shim_root, {"SEQ_LOG": seq_log}
        )
        self.assertEqual(rc, 0)
        with open(seq_log, encoding="utf-8") as fh:
            self.assertEqual(fh.read().splitlines(), ["agy", "grok"])
        self.assertEqual(out.strip(), "grok-ok")

    # --- _snapshot_workspace edge cases ------------------------------------

    def test_snapshot_workspace_unborn_detached_and_branch_switch(self):
        unborn = os.path.join(self.tmpd, "unborn")
        _init_git_repo(unborn, self.home, self.tmpd, commit=False)
        kind, snap = cd._snapshot_workspace(unborn)
        self.assertEqual(kind, "git")
        self.assertEqual(snap["head"], "UNBORN")

        repo = os.path.join(self.tmpd, "branches")
        _init_git_repo(repo, self.home, self.tmpd)
        s1 = cd._snapshot_workspace(repo)
        self.assertEqual(s1[0], "git")
        _git(repo, self.home, self.tmpd, "checkout", "-q", "-b", "alt")
        s2 = cd._snapshot_workspace(repo)
        self.assertIn("head_ref", cd._snapshot_changes(s1, s2))

        _git(repo, self.home, self.tmpd, "checkout", "-q", "--detach", "HEAD")
        s3 = cd._snapshot_workspace(repo)
        self.assertEqual(s3[1]["head_ref"], "DETACHED")

    def test_snapshot_workspace_rejects_submodule_nested_git_flags_fifo_and_tracks_symlink(self):
        # Submodule gitlink (mode 160000).
        sub_repo = os.path.join(self.tmpd, "sub")
        _init_git_repo(sub_repo, self.home, self.tmpd)
        commit_sha = _git(sub_repo, self.home, self.tmpd, "rev-parse", "HEAD").stdout.strip()
        _git(sub_repo, self.home, self.tmpd, "update-index", "--add", "--cacheinfo", f"160000,{commit_sha},vendor")
        self.assertEqual(cd._snapshot_workspace(sub_repo), ("unsafe", "submodule-present"))

        # Nested .git directory (git ls-files --others -z emits directory `inner/`, rejected by lstat).
        nested = os.path.join(self.tmpd, "nested")
        _init_git_repo(nested, self.home, self.tmpd)
        _init_git_repo(os.path.join(nested, "inner"), self.home, self.tmpd, commit=False)
        self.assertEqual(cd._snapshot_workspace(nested), ("unsafe", "untracked-special-file"))

        # Untracked .git pointer file (`sub/.git` regular file): stub ls-files --others -z
        # because git omits `.git` entries even when regular files; verifies nested-git-repo check.
        nested_ptr = os.path.join(self.tmpd, "nested-ptr")
        _init_git_repo(nested_ptr, self.home, self.tmpd)
        os.makedirs(os.path.join(nested_ptr, "sub"))
        with open(os.path.join(nested_ptr, "sub", ".git"), "w", encoding="utf-8") as fh:
            fh.write("gitdir: /tmp/x\n")
        real_run_git_bytes = cd._run_git_bytes
        def _run_git_with_nested_ptr(git_bin, args, cwd, env, timeout=cd.GIT_SNAPSHOT_TIMEOUT_SEC):
            if args == ["ls-files", "--others", "-z"]:
                return (0, b"sub/.git\x00")
            return real_run_git_bytes(git_bin, args, cwd, env, timeout=timeout)
        # Real-Git boundary: document that unstubbed `git ls-files --others -z` omits
        # regular `.git` pointer files (verified separately via stubbed branch test below).
        real_ptr_rc, raw_ptr = real_run_git_bytes(
            shutil.which("git"), ["ls-files", "--others", "-z"], nested_ptr, _clean_git_env(self.home, self.tmpd)
        )
        self.assertEqual(real_ptr_rc, 0)
        self.assertNotIn(b"sub/.git", raw_ptr)
        with mock.patch.object(cd, "_run_git_bytes", side_effect=_run_git_with_nested_ptr):
            self.assertEqual(cd._snapshot_workspace(nested_ptr), ("unsafe", "nested-git-repo"))

        # Hidden index flag (--assume-unchanged).
        flag_repo = os.path.join(self.tmpd, "flag-repo")
        _init_git_repo(flag_repo, self.home, self.tmpd)
        _git(flag_repo, self.home, self.tmpd, "update-index", "--assume-unchanged", "app.txt")
        self.assertEqual(cd._snapshot_workspace(flag_repo), ("unsafe", "hidden-index-flag"))

        # Untracked FIFO: stub only `ls-files --others -z` to emit `pipe\0` so we verify
        # lstat rejects the FIFO without hanging or opening it (git normally omits FIFOs).
        fifo_repo = os.path.join(self.tmpd, "fifo-repo")
        _init_git_repo(fifo_repo, self.home, self.tmpd)
        os.mkfifo(os.path.join(fifo_repo, "pipe"))
        def _run_git_with_fifo(git_bin, args, cwd, env, timeout=cd.GIT_SNAPSHOT_TIMEOUT_SEC):
            if args == ["ls-files", "--others", "-z"]:
                return (0, b"pipe\x00")
            return real_run_git_bytes(git_bin, args, cwd, env, timeout=timeout)
        # Real-Git boundary: document that unstubbed `git ls-files --others -z` omits FIFOs
        # (verified separately via stubbed branch test below).
        real_fifo_rc, raw_fifo = real_run_git_bytes(
            shutil.which("git"), ["ls-files", "--others", "-z"], fifo_repo, _clean_git_env(self.home, self.tmpd)
        )
        self.assertEqual(real_fifo_rc, 0)
        self.assertNotIn(b"pipe", raw_fifo)
        with mock.patch.object(cd, "_run_git_bytes", side_effect=_run_git_with_fifo):
            self.assertEqual(cd._snapshot_workspace(fifo_repo), ("unsafe", "untracked-special-file"))

        # Untracked symlink target mutation.
        sym_repo = os.path.join(self.tmpd, "sym-repo")
        _init_git_repo(sym_repo, self.home, self.tmpd)
        lnk = os.path.join(sym_repo, "lnk")
        os.symlink("target-a", lnk)
        s_a = cd._snapshot_workspace(sym_repo)
        os.unlink(lnk)
        os.symlink("target-b", lnk)
        s_b = cd._snapshot_workspace(sym_repo)
        self.assertIn("untracked", cd._snapshot_changes(s_a, s_b))

    # --- _copy_fd_to_stdout ------------------------------------------------

    def test_copy_fd_to_stdout_error_handling(self):
        self.assertFalse(cd._copy_fd_to_stdout(None))
        closed = io.BytesIO(b"x")
        closed.close()
        self.assertFalse(cd._copy_fd_to_stdout(closed))

        class _BrokenBuf:
            def write(self, _data):
                raise BrokenPipeError()

            def flush(self):
                pass

        class _ErrBuf:
            def write(self, _data):
                raise OSError("disk full")

            def flush(self):
                pass

        class _FakeStd:
            def __init__(self, buf):
                self.buffer = buf

        with mock.patch.object(sys, "stdout", _FakeStd(_BrokenBuf())):
            self.assertTrue(cd._copy_fd_to_stdout(io.BytesIO(b"hello")))
        with mock.patch.object(sys, "stdout", _FakeStd(_ErrBuf())):
            self.assertFalse(cd._copy_fd_to_stdout(io.BytesIO(b"hello")))

    # --- _redact_secrets & _tail_summary_fd --------------------------------

    def test_redact_secrets_and_tail_summary_edge_cases(self):
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b"")), "<empty>")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b"  \n\t\n")), "<empty>")

        samples = [
            ("Authorization: Bearer eyJsecretToken999", "eyJsecretToken999"),
            ("Basic dXNlcjpzZWNyZXQ=", "dXNlcjpzZWNyZXQ="),
            ("err sk-ant-1234567890abcdef", "sk-ant-1234567890abcdef"),
            ("tok ghp_abcdef1234567890", "ghp_abcdef1234567890"),
            ("aws AKIA1234567890ABCDEF", "AKIA1234567890ABCDEF"),
            ("gcp AIza1234567890abcdefGHIJ", "AIza1234567890abcdefGHIJ"),
            ("oa ya29.abcdef1234567890", "ya29.abcdef1234567890"),
        ]
        for raw, secret in samples:
            red = cd._redact_secrets(raw)
            self.assertNotIn(secret, red, f"leaked {secret!r} in {red!r}")
            self.assertIn("[REDACTED]", red)

        ansi_line = b"\x1b[31merror\x07line\x1b[0m\n"
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(ansi_line)), "error line")

        long_line = (b"x" * 260) + b"\n"
        tail = cd._tail_summary_fd(io.BytesIO(long_line))
        self.assertEqual(len(tail), 200)
        self.assertTrue(tail.endswith("..."))

        for name, payload in (
            ("lf", b'api_key="L1_SEC\nL2_SEC\nL3_TAIL"\n'),
            ("cr", b'api_key="L1_SEC\rL3_TAIL"\n'),
            ("vt", b'api_key="L1_SEC\x0bL3_TAIL"\n'),
            ("unclosed", b'api_key="L1_SEC\nL3_TAIL\n'),
            ("unclosed_spaces", b'api_key="L1_SEC\n  \n  L3_TAIL"\n'),
            ("esc_nl_ml", b'api_key="L1_SEC\\nL2_SEC\nL3_TAIL"\n'),
        ):
            out = cd._tail_summary_fd(io.BytesIO(payload))
            for tok in ("L1_SEC", "L2_SEC", "L3_TAIL"):
                self.assertNotIn(tok, out, f"{name}: leaked {tok!r} in {out!r}")

        # R3-1: two consecutive secret assignments where the first has an unclosed quote.
        r3_1 = cd._tail_summary_fd(io.BytesIO(b'api_key="unfinished\npassword="EXAMPLE_TAIL"\n'))
        self.assertEqual(r3_1, "password=[REDACTED]")
        r3_1_mid = cd._tail_summary_fd(io.BytesIO(b'api_key="unfinished\nLEAK_PREFIX" password="EXAMPLE_TAIL"\n'))
        self.assertEqual(r3_1_mid, "[REDACTED]")
        # R3-1 & R4-1 Round 4 counterexamples: prefixed assignment, key-looking continuation, and post-full-line latch.
        r3_1_pref = cd._tail_summary_fd(io.BytesIO(b'api_key="head\r\n[warn] password="SECOND_HEAD\nPRIVATE_TAIL"'))
        self.assertEqual(r3_1_pref, "[REDACTED]")
        r4_1_cont = cd._tail_summary_fd(io.BytesIO(b'api_key="head\ntoken=abc PRIVATE_TAIL"'))
        self.assertEqual(r4_1_cont, "[REDACTED]")
        r4_1_latch = cd._tail_summary_fd(io.BytesIO(b'api_key="head\npassword="EXAMPLE_TAIL"\nPRIVATE_TAIL"'))
        self.assertEqual(r4_1_latch, "[REDACTED]")
        # R3-1 Round 5 counterexample: embedded assignment with \" before _redact_secrets.
        r3_1_esc = cd._tail_summary_fd(io.BytesIO(b'api_key="head token=abc\\" more\nPRIVATE_TAIL"'))
        self.assertEqual(r3_1_esc, "[REDACTED]")
        r3_1_esc_80k = cd._tail_summary_fd(
            io.BytesIO(b'api_key="head token=abc\\" more\n' + b'mid_line_0123456789\n' * 4000 + b'PRIVATE_TAIL"')
        )
        self.assertEqual(r3_1_esc_80k, "[REDACTED]")
        r3_1_second_unclosed = cd._tail_summary_fd(io.BytesIO(b'api_key="a" password="unclosed\nPRIVATE_TAIL"'))
        self.assertEqual(r3_1_second_unclosed, "[REDACTED]")
        r3_1_closed_ctrl = cd._tail_summary_fd(io.BytesIO(b'api_key="head token=abc\\" more" ok\nnext line\n'))
        self.assertEqual(r3_1_closed_ctrl, "next line")
        # R3-1 Round 6 probe: inner single-quoted token= inside outer double-quoted password=.
        self.assertEqual(
            cd._tail_summary_fd(io.BytesIO(b'password="PRIVATE_HEAD token=\'abc"\n')),
            "password=[REDACTED]",
        )
        self.assertEqual(
            cd._tail_summary_fd(io.BytesIO(b'password="PRIVATE_HEAD token=\'abc" ok\n')),
            "password=[REDACTED] ok",
        )
        self.assertEqual(
            cd._tail_summary_fd(io.BytesIO(b'password="PRIVATE_HEAD token=\'abc" ok\nsafe final line\n')),
            "safe final line",
        )
        self.assertEqual(
            cd._tail_summary_fd(io.BytesIO(b'api_key="head authorization: bearer abc\\" more\nPRIVATE_TAIL"\n')),
            "[REDACTED]",
        )
        r3_1_nested = cd._tail_summary_fd(io.BytesIO(b'api_key="L1_SECRET\ntoken=inner_part\nL3_SECRET_TAIL"\n'))
        self.assertNotIn("L1_SECRET", r3_1_nested)
        self.assertNotIn("inner_part", r3_1_nested)
        self.assertNotIn("L3_SECRET_TAIL", r3_1_nested)
        r3_1_bs = cd._tail_summary_fd(io.BytesIO(b'api_key="L1_SEC\\\nL3_TAIL"\n'))
        self.assertNotIn("L1_SEC", r3_1_bs)
        self.assertNotIn("L3_TAIL", r3_1_bs)
        r2_4_80k_ml = cd._tail_summary_fd(
            io.BytesIO(b'api_key="L1_SEC\n' + b'L2_CHUNK_0123456789\n' * 4000 + b'L3_TAIL\n')
        )
        self.assertNotIn("L1_SEC", r2_4_80k_ml)
        self.assertNotIn("L3_TAIL", r2_4_80k_ml)

        # Round 6-10 + Round 2 follow-up: per-fixture (payload, want, leaks) tuples (R2-B3-F13).
        for payload, want, leaks in (
            (b"access_token=Bearer SYNTHETIC_TOKEN_12345\n", "access_token=[REDACTED]", ("SYNTHETIC_TOKEN_12345",)),
            (b"token: Basic YWJjZGVmZ2hp\n", "token: [REDACTED]", ("YWJjZGVmZ2hp",)),
            (b'access_token=Bearer "SYNTHETIC TOKEN" ok\n', "access_token=[REDACTED] ok", ("SYNTHETIC TOKEN",)),
            (b"access_token=Bearer\nSYNTHETIC_TOKEN_12345\n", "[REDACTED]", ("SYNTHETIC_TOKEN_12345",)),
            (b"Authorization:\nBearer SYNTHETIC_TOKEN_12345\n", "[REDACTED]", ("SYNTHETIC_TOKEN_12345",)),
            (b"password=first\\ PRIVATE_TAIL\n", "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b"password=first\\,PRIVATE_TAIL, ok=1\n", "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b"password=val, ok=1\n", "password=[REDACTED]", ("val",)),
            (b"password=first\\\nPRIVATE_TAIL\n", "[REDACTED]", ("PRIVATE_TAIL",)),
            (b'password=\\"PRIVATE_HEAD\\"\n', "password=[REDACTED]", ("PRIVATE_HEAD",)),
            (b'password=\\"PRIVATE HEAD\\" ok\n', "password=[REDACTED] ok", ("PRIVATE HEAD",)),
            (b'{\\"password\\":\\"PRIVATE_HEAD\\",\\"ok\\":1}\n', '{\\"password\\":[REDACTED],\\"ok\\":1}', ("PRIVATE_HEAD",)),
            (b'password=\\"UNCLOSED\nPRIVATE_TAIL\\"\n', "[REDACTED]", ("PRIVATE_TAIL",)),
            (b'password=\\\\"PRIVATE_HEAD\\\\"\n', "password=[REDACTED]", ("PRIVATE_HEAD",)),
            (b'{"api_key":\n"PRIVATE_TAIL"}\n', "[REDACTED]", ("PRIVATE_TAIL",)),
            (b'{"api_key":  \n  \n  "PRIVATE_TAIL"}\n', "[REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: |\n  SECRET_L1\n  SECRET_L2\n", "[REDACTED]", ("SECRET_L1", "SECRET_L2")),
            (b"api_key=val\nsafe next line\n", "safe next line", ("val",)),
            (b'{"api_key": "val", "ok": 1}\nsafe\n', "safe", ("val",)),
            (b"password=abc]PRIVATE_TAIL\n", "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b"password=abc)PRIVATE_TAIL\n", "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b"password=abc}PRIVATE_TAIL\n", "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b'{"password":abc}\n', '{"password":[REDACTED]}', ("abc",)),
            (b"Bearer\nPRIVATE_TAIL\n", "[REDACTED]", ("PRIVATE_TAIL",)),
            (b"Basic\nPRIVATE_TAIL\n", "[REDACTED]", ("PRIVATE_TAIL",)),
            (b'Bearer "PRIVATE_HEAD\nPRIVATE_TAIL"\n', "[REDACTED]", ("PRIVATE_HEAD", "PRIVATE_TAIL")),
            (b'Basic "PRIVATE_HEAD\nPRIVATE_TAIL"\n', "[REDACTED]", ("PRIVATE_HEAD", "PRIVATE_TAIL")),
            (b'Bearer "PRIVATE_HEAD" ok\n', "Bearer [REDACTED] ok", ("PRIVATE_HEAD",)),
            (b"a basic error occurred\n", "a basic error occurred", ()),
            (b"password: |2-\n  PRIVATE_TAIL\n", "[REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: >2+\n  PRIVATE_TAIL\n", "[REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: # note\n  PRIVATE_TAIL\n", "[REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: &anc\n  PRIVATE_TAIL\n", "[REDACTED]", ("PRIVATE_TAIL",)),
            (b'password: !!str "PRIVATE_TAIL"\n', "password: [REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: 'abc''PRIVATE_TAIL'\n", "password: [REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: 'abc''PRIVATE_TAIL\nMORE\n", "[REDACTED]", ("PRIVATE_TAIL", "MORE")),
            (b'password="abc""PRIVATE_TAIL"\n', "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b'password="abc"PRIVATE_TAIL\n', "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b"api_key='' ok\n", "api_key=[REDACTED] ok", ()),
            (b"Bearer token: PRIVATE_TAIL\n", "Bearer token: [REDACTED]", ("PRIVATE_TAIL",)),
            (b"Bearer value: PRIVATE_TAIL\n", "Bearer [REDACTED]", ("PRIVATE_TAIL",)),
            (b"Bearer Bearer PRIVATE_TAIL\n", "Bearer [REDACTED]", ("PRIVATE_TAIL",)),
            (b"Basic YTpi\n", "Basic [REDACTED]", ("YTpi",)),
            (b"basic YTpi\n", "basic [REDACTED]", ("YTpi",)),
            (b"Basic ajpq\n", "Basic [REDACTED]", ("ajpq",)),
            (b"a basic error: something happened\n", "a basic error: something happened", ()),
            (b"password=abc}}PRIVATE_TAIL\n", "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b"password=}PRIVATE_TAIL\n", "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b'{"a":{"password":abc}}\n', '{"a":{"password":[REDACTED]}}', ("abc",)),
            (b"password: 'abc\\'' PRIVATE_TAIL'\n", "password: [REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: 'abc\\'' PRIVATE_TAIL\nMORE_TAIL'\n", "[REDACTED]", ("PRIVATE_TAIL", "MORE_TAIL")),
            (b'password=\\"abc\\"PRIVATE_TAIL\n', "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b'password=\\"abc\\"PRIVATE_TAIL\nMORE\n', "[REDACTED]", ("PRIVATE_TAIL", "MORE")),
            (b"Authorization: Bearer token= PRIVATE_TAIL\n", "Authorization: [REDACTED]", ("PRIVATE_TAIL",)),
            (b"Authorization: Bearer Bearer PRIVATE_TAIL\n", "Authorization: [REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: !!str Bearer PRIVATE_TAIL\n", "password: [REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: &anc !!str Bearer\nPRIVATE_TAIL\n", "[REDACTED]", ("PRIVATE_TAIL",)),
            (b"basic ajpq\n", "basic [REDACTED]", ("ajpq",)),
            (b"bAsIc ajpq\n", "bAsIc [REDACTED]", ("ajpq",)),
            (b"Basic a:b\n", "Basic [REDACTED]", ("a:b",)),
            (b"Basic error occurred\n", "Basic error occurred", ()),
            (b"a basic question remains\n", "a basic question remains", ()),
            (b"a basic error: password=SECRET\n", "a basic error: password=[REDACTED]", ("SECRET",)),
            (b"password: abc,PRIVATE_TAIL\n", "password: [REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: abc, PRIVATE_TAIL\n", "password: [REDACTED]", ("PRIVATE_TAIL",)),
            (b"password=abc;PRIVATE_TAIL\n", "password=[REDACTED]", ("PRIVATE_TAIL",)),
            (b"password: my secret value\n", "password: [REDACTED]", ("secret value",)),
            (b"password=hello world\n", "password=[REDACTED]", ("hello world",)),
            (b"Authorization: Bearer abc def\n", "Authorization: [REDACTED]", ("abc def",)),
            (b"token: abc def\n", "token: [REDACTED]", ("abc def",)),
            (b"api_key=val extra\n", "api_key=[REDACTED]", ("val", "extra")),
            (b"AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY\n", "AWS_SECRET_ACCESS_KEY=[REDACTED]", ("EXAMPLEKEY",)),
            (b"aws_secret_access_key=SYNTHETIC_AWS_SECRET\n", "aws_secret_access_key=[REDACTED]", ("SYNTHETIC_AWS_SECRET",)),
            (b"secret_access_key=SYNTHETIC_AWS_SECRET\n", "secret_access_key=[REDACTED]", ("SYNTHETIC_AWS_SECRET",)),
            (b'password: "my secret value"\n', "password: [REDACTED]", ("secret value",)),
            (b"token=x token=y\n", "token=[REDACTED] token=[REDACTED]", ()),
            (b"password: my basic passphrase here\n", "password: [REDACTED]", ("passphrase",)),
            (b"password=foo basic bar baz\n", "password=[REDACTED]", ("bar baz",)),
            (b"Authorization: Bearer abc basic bar leaked\n", "Authorization: [REDACTED]", ("bar leaked",)),
            (b"AWS_SECRET_ACCESS_KEY=part1 basic leaked tail\n", "AWS_SECRET_ACCESS_KEY=[REDACTED]", ("leaked tail",)),
            (b"password=abc} secret_tail\n", "password=[REDACTED]", ("secret_tail",)),
            (b"password=abc}, secret_tail\n", "password=[REDACTED]", ("secret_tail",)),
            (b"password=} secret_tail\n", "password=[REDACTED]", ("secret_tail",)),
            (b"SECRET_KEY=my_django_secret_value\n", "SECRET_KEY=[REDACTED]", ("my_django_secret_value",)),
            (b"AWS_SECRET_KEY=SYNTHETIC_AWS_SECRET\n", "AWS_SECRET_KEY=[REDACTED]", ("SYNTHETIC_AWS_SECRET",)),
            (b"AWS_ACCESS_KEY_ID=ASIAIOSFODNN7EXAMPLE\n", "AWS_ACCESS_KEY_ID=[REDACTED]", ("ASIAIOSFODNN7EXAMPLE",)),
            (b"PASSWD=supersecret\n", "PASSWD=[REDACTED]", ("supersecret",)),
            (b"Cookie: session=abc\n", "Cookie: [REDACTED]", ("session=abc",)),
            (b"https://alice:SuperSecretPass@example.com/repo.git\n", "https://alice:[REDACTED]@example.com/repo.git", ("SuperSecretPass",)),
            # Codex Round-1 & Round-2 regressions (B2-H1..H3, B2-M2..M3, R2-B2-F01..F05, R2-B3-F12):
            (b"redis://:DEMO_VALUE@localhost:6379/0\n", "redis://:[REDACTED]@localhost:6379/0", ("DEMO_VALUE",)),
            (b"https://user:DemoCookie=Other@example.test\n", "https://user:[REDACTED]@example.test", ("DemoCookie", "Other")),
            (b"https://alice:p,1;2'3)4@example.test/r\n", "https://alice:[REDACTED]@example.test/r", ("p,1;2'3)4",)),
            (b"https://MYTOKEN@example.test/x\n", "https://[REDACTED]@example.test/x", ("MYTOKEN",)),
            (b"HTTPS://alice:SECRETPW@[::1]:8443/x\n", "HTTPS://alice:[REDACTED]@[::1]:8443/x", ("SECRETPW",)),
            (b'Cookie: token="DEMO1"; sid=DEMO2\n', "Cookie: [REDACTED]", ("DEMO1", "DEMO2")),
            (b'Set-Cookie: a="1"; b=2; HttpOnly\n', "Set-Cookie: [REDACTED]", ('a="1"', "b=2", "HttpOnly")),
            (b"Cookie: session=DEMO; token=\nOTHER\n", "[REDACTED]", ("DEMO", "OTHER")),
            (b'Cookie="a=DEMO"; b=OTHER\n', "Cookie=[REDACTED]", ("DEMO", "OTHER")),
            (b'{"msg":"password=abc}, secret_tail"}\n', '{"msg":"password=[REDACTED]', ("abc", "secret_tail")),
            (b'{"token":42,"status":401}\n', '{"token":[REDACTED],"status":401}', ("42",)),
            (b'{"token":42,"status":401}\nretry failed\n', "retry failed", ("42",)),
            (b'{"password":abc, PRIVATE_TAIL}\n', '{"password":[REDACTED]', ("abc", "PRIVATE_TAIL")),
            (b'{"token":42} {"status":401}\n', '{"token":[REDACTED]} {"status":401}', ("42",)),
            (b'{"token":42} {"status":401}\nretry failed\n', "retry failed", ("42",)),
            (b'{"ok":1} password=abc} secret_tail\n', '{"ok":1} password=[REDACTED]', ("abc", "secret_tail")),
            (b"dbPassword=DEMO\n", "dbPassword=[REDACTED]", ("DEMO",)),
            (b"githubToken=DEMO\n", "githubToken=[REDACTED]", ("DEMO",)),
            (b"myApiKey=DEMO\n", "myApiKey=[REDACTED]", ("DEMO",)),
            (b"proxyAuthorization=DEMO\n", "proxyAuthorization=[REDACTED]", ("DEMO",)),
            (b"mySecret=DEMO\n", "mySecret=[REDACTED]", ("DEMO",)),
            (b"DBPASSWORD=DEMO\n", "DBPASSWORD=[REDACTED]", ("DEMO",)),
            (b"nocookie=1 status=ok\n", "nocookie=1 status=ok", ()),
            (b"nocookie=1 status=ok\nretry failed\n", "retry failed", ()),
            (b"notoken=1\n", "notoken=1", ()),
            (b"NOCOOKIE=1 NOTOKEN=1\n", "NOCOOKIE=1 NOTOKEN=1", ()),
        ):
            red = cd._tail_summary_fd(io.BytesIO(payload))
            self.assertEqual(red, want, f"payload={payload!r}")
            for leak in leaks:
                self.assertNotIn(leak, red, f"payload={payload!r} leaked {leak!r}")

        # Output exceeding MAX_TAIL_SCAN_BYTES (1 MiB) and ALL oversized lines (>64 KiB) fail closed (R2-B2-F03).
        over_1mb = b"safe\n" * (cd.MAX_TAIL_SCAN_BYTES // 4 + 10)
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(over_1mb)), "<redacted-oversized-output>")
        for ov_payload in (
            b'api_key="' + (b"A" * 70000) + b'\nL3_TAIL"\n',
            (b"x" * 70000) + b" api_key:\nPRIVATE_TAIL\n",
            (b"x" * 70000) + b" Bearer\nLEAKED_NEXT_LINE\n",
            (b"x" * 70000) + b" Basic\nLEAKED_NEXT_LINE\n",
            (b"x" * 70000) + b" Bearer\x1b[0m\nDEMO_NEXT",
            (b"x" * 70000) + b" \x1b[31mBasic\x1b[0m\nDEMO_NEXT",
            (b"x" * 70000) + b" Bearer\x00\nDEMO_NEXT",
            (b"x" * 70000) + " Bearer\u00a0\nDEMO_NEXT".encode("utf-8"),
            (b"x" * 70000) + b" Bearer\x08\nDEMO_NEXT",
            (b"x" * 70000) + b" Bearer\x7f\nDEMO_NEXT",
            (b"x" * 70000) + " Bearer\u200b\nDEMO_NEXT".encode("utf-8"),
            (b"x" * 70000) + b" Bearer\xff\nDEMO_NEXT",
        ):
            self.assertEqual(cd._tail_summary_fd(io.BytesIO(ov_payload)), "<redacted-oversized-line>", f"ov={ov_payload[-30:]!r}")

    def test_build_backend_cmd_unknown_access_mode_returns_none(self):
        self.assertEqual(cd.DEFAULT_ATTEMPT_TIMEOUT_SEC, 600.0)
        for backend in ("agy", "codex", "grok"):
            self.assertIsNone(cd.build_backend_cmd(backend, f"/usr/bin/{backend}", "m", "unknown", "hi"))

    def test_run_chain_default_timeout_and_invalid_access_mode(self):
        # B3-M8 / R2-B3-F11: isolate both timeout env vars across the entire method.
        clean_env = {k: v for k, v in os.environ.items() if k not in ("FLEET_CLI_ATTEMPT_TIMEOUT_SEC", "FLEET_CLI_HEARTBEAT_SEC")}
        with unittest.mock.patch.dict(os.environ, clean_env, clear=True):
            seen_timeouts = []
            def fake_supervise(*args):
                seen_timeouts.append(args[7])
                return 0
            with unittest.mock.patch.object(cd, "resolve_cli_bin", return_value=("/bin/true", 0)), \
                 unittest.mock.patch.object(cd, "verify_pin", return_value=True), \
                 unittest.mock.patch.object(cd, "_supervise_attempt", side_effect=fake_supervise):
                rc = cd._run_chain(self.tmpd, "readonly", [("agy", "m")], "hi")
            self.assertEqual(rc, 0)
            self.assertEqual(seen_timeouts, [600.0])

            # B2-L2: invalid access_mode reports access_mode error (not "unknown backend").
            msgs = []
            with unittest.mock.patch.object(cd, "resolve_cli_bin", return_value=("/bin/true", 0)), \
                 unittest.mock.patch.object(cd, "verify_pin", return_value=True), \
                 unittest.mock.patch.object(cd, "_write_stderr", lambda m, **kw: msgs.append(m)):
                rc = cd._run_chain(self.tmpd, "bad-mode", [("agy", "m")], "hi")
            self.assertEqual(rc, 2)
            self.assertTrue(any("invalid access_mode" in m for m in msgs), f"msgs={msgs!r}")

        # Separate invalid-env test (R2-B3-F11).
        with unittest.mock.patch.dict(os.environ, {"FLEET_CLI_ATTEMPT_TIMEOUT_SEC": "0"}):
            msgs = []
            with unittest.mock.patch.object(cd, "_write_stderr", lambda m, **kw: msgs.append(m)):
                rc = cd._run_chain(self.tmpd, "readonly", [("agy", "m")], "hi")
            self.assertEqual(rc, 2)
            self.assertTrue(any("invalid timeout setting" in m for m in msgs), f"msgs={msgs!r}")

    def test_supervision_failure_aborts_fallback_without_synthesizing_zero(self):
        # B2-M4 / R2-B2-F06..F08 / R2-B3-F10,F11: drive real _supervise_attempt() with mocked OS primitives.
        clean_env = {k: v for k, v in os.environ.items() if k not in ("FLEET_CLI_ATTEMPT_TIMEOUT_SEC", "FLEET_CLI_HEARTBEAT_SEC")}
        class MockChild:
            def __init__(self, pid=424242):
                self.pid = pid
                self.returncode = None

        with unittest.mock.patch.dict(os.environ, clean_env, clear=True):
            # 1. Non-waitid running polls send ZERO signals and return exact exit status (R2-B2-F06).
            sigs = []
            polls = [(0, 0), (0, 0), (424242, 3 << 8)]
            def fake_waitpid_run(pid, opts):
                return polls.pop(0)
            wake_r, wake_w = os.pipe()
            try:
                real_hasattr = hasattr
                with mock.patch.object(cd.subprocess, "Popen", return_value=MockChild()), \
                     mock.patch.object(os, "waitpid", side_effect=fake_waitpid_run), \
                     mock.patch.object(cd, "_killpg_safe", side_effect=lambda pg, s: sigs.append((pg, s)) or True), \
                     mock.patch.object(cd.select, "select", return_value=([], [], [])):
                    saved_waitid = getattr(os, "waitid", None)
                    if saved_waitid is not None:
                        delattr(os, "waitid")
                    try:
                        rc = cd._supervise_attempt(["true"], io.BytesIO(), 1, 2, "m", None, 30.0, 600.0, wake_r, lambda: None)
                    finally:
                        if saved_waitid is not None:
                            setattr(os, "waitid", saved_waitid)
                self.assertEqual(rc, 3)
                # No SIGKILL while running (only post-exit residual group settle).
                self.assertEqual(polls, [])
                self.assertEqual(sigs[0], (424242, signal.SIGTERM))
                self.assertEqual(len(sigs), 2)

                # Direct _waitpid_reap test when child returns (0, 0) with timeout=1.0 -> exits cleanly before kill.
                sigs_reap = []
                reap_seq = [(0, 0), (424242, 0)]
                with mock.patch.object(os, "waitpid", side_effect=lambda p, o: reap_seq.pop(0)), \
                     mock.patch.object(cd, "_killpg_safe", side_effect=lambda pg, s: sigs_reap.append((pg, s)) or True):
                    self.assertTrue(cd._waitpid_reap(MockChild(), timeout=1.0))
                self.assertEqual(sigs_reap, [])

                # 2. Lost waitid status returns SUPERVISION_ERROR_SENTINEL with ZERO killpg calls (R2-B2-F07).
                if real_hasattr(os, "waitid"):
                    sigs_lost = []
                    with mock.patch.object(cd.subprocess, "Popen", return_value=MockChild()), \
                         mock.patch.object(os, "waitid", side_effect=ChildProcessError), \
                         mock.patch.object(cd, "_killpg_safe", side_effect=lambda pg, s: sigs_lost.append((pg, s)) or True):
                        rc_lost = cd._supervise_attempt(["true"], io.BytesIO(), 1, 2, "m", None, 30.0, 600.0, wake_r, lambda: None)
                    self.assertEqual(rc_lost, cd.SUPERVISION_ERROR_SENTINEL)
                    self.assertEqual(sigs_lost, [])

                    # 3. Interrupted waitid retries and succeeds (R2-B2-F08).
                    wid_calls = [0]
                    def fake_wid_eintr(_idtype, pid, _opts):
                        wid_calls[0] += 1
                        if wid_calls[0] == 1:
                            raise InterruptedError
                        return type("SI", (), {"si_pid": pid})()
                    with mock.patch.object(cd.subprocess, "Popen", return_value=MockChild()), \
                         mock.patch.object(os, "waitid", side_effect=fake_wid_eintr), \
                         mock.patch.object(os, "waitpid", return_value=(424242, 0)), \
                         mock.patch.object(cd, "_killpg_safe", return_value=False):
                        rc_eintr = cd._supervise_attempt(["true"], io.BytesIO(), 1, 2, "m", None, 30.0, 600.0, wake_r, lambda: None)
                    self.assertEqual(rc_eintr, 0)
                    self.assertGreaterEqual(wid_calls[0], 2)

                    # 4. Timeout with failed reap returns SUPERVISION_ERROR_SENTINEL, aborting _run_chain fallback (R2-B2-F08).
                    calls = []
                    msgs = []
                    with mock.patch.object(cd.subprocess, "Popen", return_value=MockChild()), \
                         mock.patch.object(cd, "_child_exited_nowait", return_value="running"), \
                         mock.patch.object(cd, "_reap_process_group", return_value=False), \
                         mock.patch.object(cd, "_write_stderr", lambda m, **kw: msgs.append(m)):
                        rc_to = cd._supervise_attempt(["true"], io.BytesIO(), 1, 2, "m", None, 30.0, 0.05, wake_r, lambda: None)
                    self.assertEqual(rc_to, cd.SUPERVISION_ERROR_SENTINEL)
                    with mock.patch.object(cd, "resolve_cli_bin", return_value=("/bin/true", 0)), \
                         mock.patch.object(cd, "verify_pin", return_value=True), \
                         mock.patch.object(cd, "_snapshot_workspace", return_value=("git", {"toplevel": "t", "head": "h", "head_ref": "r", "status": "s", "diff": "d", "staged": "st", "index_stage": "is", "tracked_modes": "tm", "untracked": ()})), \
                         mock.patch.object(cd, "_supervise_attempt", side_effect=lambda *a: (calls.append(a[2]), cd.SUPERVISION_ERROR_SENTINEL)[1]), \
                         mock.patch.object(cd, "_write_stderr", lambda m, **kw: msgs.append(m)):
                        rc_chain = cd._run_chain(self.tmpd, "full", [("agy", "m1"), ("codex", "m2")], "hi")
                    self.assertEqual(rc_chain, 1)
                    self.assertEqual(calls, [1])
                    self.assertTrue(any("supervision failure" in m for m in msgs), f"msgs={msgs!r}")
            finally:
                os.close(wake_r)
                os.close(wake_w)

    def test_snapshot_detects_conflict_stage_and_malformed_index(self):
        # R2-B2-F09: unmerged conflict stage or malformed ls-files -s -z record returns unsafe.
        orig_run = cd._run_git_bytes
        def fake_conflict(git_bin, args, cwd, env, timeout=cd.GIT_SNAPSHOT_TIMEOUT_SEC):
            if args == ["ls-files", "-s", "-z"]:
                return 0, b"100644 " + (b"a" * 40) + b" 1\ta.txt\x00"
            if args == ["rev-parse", "--show-toplevel"]:
                return 0, b"/repo\n"
            if args == ["rev-parse", "--verify", "-q", "HEAD"]:
                return 0, (b"b" * 40) + b"\n"
            if args == ["symbolic-ref", "-q", "HEAD"]:
                return 0, b"refs/heads/main\n"
            return orig_run(git_bin, args, cwd, env, timeout=timeout)
        with mock.patch.object(cd, "_run_git_bytes", side_effect=fake_conflict):
            snap = cd._snapshot_workspace("/repo")
        self.assertEqual(snap, ("unsafe", "unmerged-index"))

        def fake_malformed(git_bin, args, cwd, env, timeout=cd.GIT_SNAPSHOT_TIMEOUT_SEC):
            if args == ["ls-files", "-s", "-z"]:
                return 0, b"badrecord\x00"
            return fake_conflict(git_bin, args, cwd, env, timeout=timeout)
        with mock.patch.object(cd, "_run_git_bytes", side_effect=fake_malformed):
            snap2 = cd._snapshot_workspace("/repo")
        self.assertEqual(snap2, ("unsafe", "index-record-malformed"))

    def test_snapshot_detects_tracked_file_permission_change(self):
        # B3-H3: permission-only chmod on a tracked file must invalidate snapshot equality.
        repo = os.path.join(self.tmpd, "tracked-chmod-repo")
        os.makedirs(repo)
        env = {"PATH": os.environ["PATH"], "HOME": self.tmpd, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}
        subprocess.run(["git", "init", "-q", repo], env=env, check=True)
        subprocess.run(["git", "-C", repo, "config", "user.name", "t"], env=env, check=True)
        subprocess.run(["git", "-C", repo, "config", "user.email", "t@example.test"], env=env, check=True)
        f = os.path.join(repo, "cfg.txt")
        with open(f, "w", encoding="utf-8") as fh:
            fh.write("x\n")
        os.chmod(f, 0o600)
        subprocess.run(["git", "-C", repo, "add", "cfg.txt"], env=env, check=True)
        subprocess.run(["git", "-C", repo, "commit", "-qm", "init"], env=env, check=True)
        s1 = cd._snapshot_workspace(repo)
        os.chmod(f, 0o644)
        s2 = cd._snapshot_workspace(repo)
        self.assertIn("tracked_modes", cd._snapshot_changes(s1, s2))

    def test_redact_secrets_linear_time(self):
        # Ensure combined trigger + URL userinfo redaction scale linearly on repeated/long inputs.
        s500 = "token=x " * 500
        s2000 = "token=x " * 2000
        t0 = time.monotonic()
        r500 = cd._redact_secrets(s500)
        dt500 = time.monotonic() - t0
        t0 = time.monotonic()
        r2000 = cd._redact_secrets(s2000)
        dt2000 = time.monotonic() - t0
        self.assertEqual(r500, "token=[REDACTED] " * 500)
        self.assertEqual(r2000, "token=[REDACTED] " * 2000)
        self.assertLess(dt2000, 0.1, f"n=2000 took {dt2000:.4f}s")
        self.assertLess(dt2000, max(dt500 * 10.0, 0.02), f"non-linear scaling: dt500={dt500:.4f}s dt2000={dt2000:.4f}s")

        long_basic = "basic " + ("a" * 20000)
        t0 = time.monotonic()
        self.assertEqual(cd._redact_secrets(long_basic), "basic [REDACTED]")
        dt_basic = time.monotonic() - t0
        self.assertLess(dt_basic, 0.1, f"long basic took {dt_basic:.4f}s")

        # B2-M1 / R2-B3-F12: guard against quadratic URL regex backtracking across alpha, '://', and 'a://'.
        for label, unit in (("alpha", b"A"), ("sep", b"://"), ("scheme_sep", b"a://")):
            buf16 = (unit * (16384 // len(unit)))[:16384]
            buf64 = (unit * (65536 // len(unit)))[:65536]
            t0 = time.monotonic()
            r16 = cd._tail_summary_fd(io.BytesIO(buf16))
            dt16 = time.monotonic() - t0
            t0 = time.monotonic()
            r64 = cd._tail_summary_fd(io.BytesIO(buf64))
            dt64 = time.monotonic() - t0
            expected_prefix = (unit * (200 // len(unit) + 1)).decode("ascii")[:197] + "..."
            self.assertEqual(r16, expected_prefix, label)
            self.assertEqual(r64, expected_prefix, label)
            self.assertLess(dt64, 0.2, f"64 KiB {label} line took {dt64:.4f}s")
            self.assertLess(dt64, max(dt16 * 12.0, 0.05), f"non-linear {label} scaling: dt16={dt16:.4f}s dt64={dt64:.4f}s")

    # --- validate_prompt ---------------------------------------------------

    def test_validate_prompt_utf8_byte_boundaries(self):
        # 5461 * 3 = 16383 bytes, + 'a' = 16384 bytes (allowed), + 'b' = 16385 (rejected).
        p_ok = ("中" * 5461) + "a"
        p_bad = p_ok + "b"
        self.assertEqual(len(p_ok.encode("utf-8")), 16384)
        self.assertEqual(len(p_bad.encode("utf-8")), 16385)
        self.assertTrue(cd.validate_prompt(p_ok))
        self.assertFalse(cd.validate_prompt(p_bad))
        self.assertFalse(cd.validate_prompt("   -flag"))
        self.assertFalse(cd.validate_prompt("  /model"))
        self.assertFalse(cd.validate_prompt("   \t "))

    # --- policy.py cross-table checks --------------------------------------

    def test_policy_validation_negative_cases(self):
        base_contract = (
            "mark|Read, Grep, Glob, Bash|inherit|ACCURATE|review_cli\n"
            "reviewer|Read, Grep|inherit|GO|review_only\n"
            "vorenus|Read, Write, Edit, Bash|inherit|PASS|executor\n"
        )
        base_routes = (
            "mark|readonly|agy:gemini-test\n"
            "vorenus|full|agy:gemini-test\n"
        )
        c_path = os.path.join(self.fleet, "config", "agent-contract.tsv")
        r_path = os.path.join(self.fleet, "config", "cli-routes.tsv")
        with open(c_path, "w", encoding="utf-8") as fh:
            fh.write(base_contract)
        with open(r_path, "w", encoding="utf-8") as fh:
            fh.write(base_routes)

        contract, routes = policy.load_fleet_policy(self.fleet)
        self.assertEqual(len(contract), 3)
        self.assertEqual(len(routes), 2)

        sym_c = os.path.join(self.tmpd, "sym-contract.tsv")
        os.symlink(c_path, sym_c)
        with self.assertRaises(policy.PolicyError):
            policy.load_contract(sym_c)

        with open(c_path, "w", encoding="utf-8") as fh:
            fh.write(base_contract + "mark|Read, Bash|inherit|ACCURATE|review_cli\n")
        with self.assertRaises(policy.PolicyError):
            policy.load_contract(c_path)

        with open(c_path, "w", encoding="utf-8") as fh:
            fh.write(base_contract)
        bad_routes_list = [
            base_routes + "ghost|readonly|agy:m\n",
            base_routes + "reviewer|readonly|agy:m\n",
            "mark|full|agy:gemini-test\nvorenus|full|agy:gemini-test\n",
            "mark|readonly|agy:gemini-test\n",
        ]
        for bad_routes in bad_routes_list:
            with open(r_path, "w", encoding="utf-8") as fh:
                fh.write(bad_routes)
            with self.assertRaises(policy.PolicyError):
                policy.load_routes(r_path, contract=contract)


if __name__ == "__main__":
    result = unittest.main(verbosity=2, exit=False).result
    bad_count = (
        len(result.failures)
        + len(result.errors)
        + len(result.unexpectedSuccesses)
    )
    skip_count = len(result.skipped)
    for tc, reason in result.skipped:
        print(f"SKIP  {tc.id()} ({reason})")
    passed_count = result.testsRun - bad_count - skip_count - len(result.expectedFailures)
    print(f"==> result: {passed_count} passed, {bad_count} failed, {skip_count} skipped")
    if result.testsRun == 0 or not result.wasSuccessful():
        sys.exit(1)
    sys.exit(0)
