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
            ("trunc70k", b'api_key="' + (b"A" * 70000) + b'\nL3_TAIL"\n'),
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

        # Round 6 follow-up: scheme-prefixed assignments, escaped bare/quoted values, multiline JSON/YAML, and oversized pending keys.
        for payload, want in (
            (b"access_token=Bearer SYNTHETIC_TOKEN_12345\n", "access_token=[REDACTED]"),
            (b"token: Basic YWJjZGVmZ2hp\n", "token: [REDACTED]"),
            (b'access_token=Bearer "SYNTHETIC TOKEN" ok\n', "access_token=[REDACTED] ok"),
            (b"access_token=Bearer\nSYNTHETIC_TOKEN_12345\n", "[REDACTED]"),
            (b"Authorization:\nBearer SYNTHETIC_TOKEN_12345\n", "[REDACTED]"),
            (b"password=first\\ PRIVATE_TAIL\n", "password=[REDACTED]"),
            (b"password=first\\,PRIVATE_TAIL, ok=1\n", "password=[REDACTED]"),
            (b"password=val, ok=1\n", "password=[REDACTED]"),
            (b"password=first\\\nPRIVATE_TAIL\n", "[REDACTED]"),
            (b'password=\\"PRIVATE_HEAD\\"\n', "password=[REDACTED]"),
            (b'password=\\"PRIVATE HEAD\\" ok\n', "password=[REDACTED] ok"),
            (b'{\\"password\\":\\"PRIVATE_HEAD\\",\\"ok\\":1}\n', '{\\"password\\":[REDACTED],\\"ok\\":1}'),
            (b'password=\\"UNCLOSED\nPRIVATE_TAIL\\"\n', "[REDACTED]"),
            (b'password=\\\\"PRIVATE_HEAD\\\\"\n', "password=[REDACTED]"),
            (b'{"api_key":\n"PRIVATE_TAIL"}\n', "[REDACTED]"),
            (b'{"api_key":  \n  \n  "PRIVATE_TAIL"}\n', "[REDACTED]"),
            (b"password: |\n  SECRET_L1\n  SECRET_L2\n", "[REDACTED]"),
            (b"api_key=val\nsafe next line\n", "safe next line"),
            (b'{"api_key": "val", "ok": 1}\nsafe\n', "safe"),
            # Round 7 follow-up: ]/)/} regression guard, standalone auth, YAML block/comment/anchor/tag, doubled '', glued quotes.
            (b"password=abc]PRIVATE_TAIL\n", "password=[REDACTED]"),
            (b"password=abc)PRIVATE_TAIL\n", "password=[REDACTED]"),
            (b"password=abc}PRIVATE_TAIL\n", "password=[REDACTED]"),
            (b'{"password":abc}\n', '{"password":[REDACTED]}'),
            (b"Bearer\nPRIVATE_TAIL\n", "[REDACTED]"),
            (b"Basic\nPRIVATE_TAIL\n", "[REDACTED]"),
            (b'Bearer "PRIVATE_HEAD\nPRIVATE_TAIL"\n', "[REDACTED]"),
            (b'Basic "PRIVATE_HEAD\nPRIVATE_TAIL"\n', "[REDACTED]"),
            (b'Bearer "PRIVATE_HEAD" ok\n', "Bearer [REDACTED] ok"),
            (b"a basic error occurred\n", "a basic error occurred"),
            (b"password: |2-\n  PRIVATE_TAIL\n", "[REDACTED]"),
            (b"password: >2+\n  PRIVATE_TAIL\n", "[REDACTED]"),
            (b"password: # note\n  PRIVATE_TAIL\n", "[REDACTED]"),
            (b"password: &anc\n  PRIVATE_TAIL\n", "[REDACTED]"),
            (b'password: !!str "PRIVATE_TAIL"\n', "password: [REDACTED]"),
            (b"password: 'abc''PRIVATE_TAIL'\n", "password: [REDACTED]"),
            (b"password: 'abc''PRIVATE_TAIL\nMORE\n", "[REDACTED]"),
            (b'password="abc""PRIVATE_TAIL"\n', "password=[REDACTED]"),
            (b'password="abc"PRIVATE_TAIL\n', "password=[REDACTED]"),
            (b"api_key='' ok\n", "api_key=[REDACTED] ok"),
            # Round 8 follow-up: fail-closed single-regex overlap cases.
            (b"Bearer token: PRIVATE_TAIL\n", "Bearer token: [REDACTED]"),
            (b"Bearer value: PRIVATE_TAIL\n", "Bearer [REDACTED]"),
            (b"Bearer Bearer PRIVATE_TAIL\n", "Bearer [REDACTED]"),
            (b"Basic YTpi\n", "Basic [REDACTED]"),
            (b"basic YTpi\n", "basic [REDACTED]"),
            (b"Basic ajpq\n", "Basic [REDACTED]"),
            (b"a basic error: something happened\n", "a basic error: something happened"),
            (b"password=abc}}PRIVATE_TAIL\n", "password=[REDACTED]"),
            (b"password=}PRIVATE_TAIL\n", "password=[REDACTED]"),
            (b'{"a":{"password":abc}}\n', '{"a":{"password":[REDACTED]}}'),
            (b"password: 'abc\\'' PRIVATE_TAIL'\n", "password: [REDACTED]"),
            (b"password: 'abc\\'' PRIVATE_TAIL\nMORE_TAIL'\n", "[REDACTED]"),
            (b'password=\\"abc\\"PRIVATE_TAIL\n', "password=[REDACTED]"),
            (b'password=\\"abc\\"PRIVATE_TAIL\nMORE\n', "[REDACTED]"),
            # Round 9 follow-up: unified prefix loop, bare ,/; fail-closed, short Basic base64 vs prose.
            (b"Authorization: Bearer token= PRIVATE_TAIL\n", "Authorization: [REDACTED]"),
            (b"Authorization: Bearer Bearer PRIVATE_TAIL\n", "Authorization: [REDACTED]"),
            (b"password: !!str Bearer PRIVATE_TAIL\n", "password: [REDACTED]"),
            (b"password: &anc !!str Bearer\nPRIVATE_TAIL\n", "[REDACTED]"),
            (b"basic ajpq\n", "basic [REDACTED]"),
            (b"bAsIc ajpq\n", "bAsIc [REDACTED]"),
            (b"Basic a:b\n", "Basic [REDACTED]"),
            (b"Basic error occurred\n", "Basic error occurred"),
            (b"a basic question remains\n", "a basic question remains"),
            (b"a basic error: password=SECRET\n", "a basic error: password=[REDACTED]"),
            (b"password: abc,PRIVATE_TAIL\n", "password: [REDACTED]"),
            (b"password: abc, PRIVATE_TAIL\n", "password: [REDACTED]"),
            (b"password=abc;PRIVATE_TAIL\n", "password=[REDACTED]"),
            # Round 10: unquoted space-separated secrets and AWS secret access keys.
            (b"password: my secret value\n", "password: [REDACTED]"),
            (b"password=hello world\n", "password=[REDACTED]"),
            (b"Authorization: Bearer abc def\n", "Authorization: [REDACTED]"),
            (b"token: abc def\n", "token: [REDACTED]"),
            (b"api_key=val extra\n", "api_key=[REDACTED]"),
            (b"AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY\n", "AWS_SECRET_ACCESS_KEY=[REDACTED]"),
            (b"aws_secret_access_key=SYNTHETIC_AWS_SECRET\n", "aws_secret_access_key=[REDACTED]"),
            (b"secret_access_key=SYNTHETIC_AWS_SECRET\n", "secret_access_key=[REDACTED]"),
            (b"password: \"my secret value\"\n", "password: [REDACTED]"),
            (b"token=x token=y\n", "token=[REDACTED] token=[REDACTED]"),
        ):
            self.assertEqual(cd._tail_summary_fd(io.BytesIO(payload)), want, f"payload={payload!r}")
            red = cd._tail_summary_fd(io.BytesIO(payload))
            for leak in (b"secret value", b"hello world", b"abc def", b"EXAMPLEKEY", b"SYNTHETIC_AWS_SECRET"):
                self.assertNotIn(leak.decode("ascii"), red, f"payload={payload!r} leaked {leak!r}")

        # Output exceeding MAX_TAIL_SCAN_BYTES (1 MiB) returns oversized-output placeholder.
        over_1mb = b"safe\n" * (cd.MAX_TAIL_SCAN_BYTES // 4 + 10)
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(over_1mb)), "<redacted-oversized-output>")
        self.assertEqual(
            cd._tail_summary_fd(io.BytesIO(b'api_key="' + (b"A" * 70000) + b'\nL3_TAIL"\n')),
            "<redacted-oversized-line>",
        )
        self.assertEqual(
            cd._tail_summary_fd(io.BytesIO((b"x" * 70000) + b" api_key:\nPRIVATE_TAIL\n")),
            "<redacted-oversized-line>",
        )

    def test_redact_secrets_linear_time(self):
        # Ensure single combined trigger regex scales linearly on repeated assignments and long tokens.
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
