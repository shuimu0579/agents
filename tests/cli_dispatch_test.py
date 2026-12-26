"""Unit tests for hooks/lib/py/cli_dispatch.py and policy.py (F21).

Prerequisites:
  - Writable TMPDIR for temp fleet repos and manifests.
  - Writable $HOME/.cache (or FLEET_TEST_SHIM_BASE pointing to an existing,
    user-owned, non-symlink, non-world-writable directory outside /tmp and the
    fleet root whose full ancestor chain passes production trust policy) for
    positive executable shim fixtures.

Run all tests:
  python3 -I -B tests/cli_dispatch_test.py
Run fixture-free trust policy tests or timing tests independently:
  python3 -I -B tests/cli_dispatch_test.py TrustPolicyUnitTests
  python3 -I -B tests/cli_dispatch_test.py RedactionAndPolicyTests.test_redact_secrets_budget_and_scaling
"""
import grp
import hashlib
import io
import json
import os
import shutil
import signal
import stat
import statistics
import subprocess
import sys
import tempfile
import time
import types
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
        ["git", "-c", "core.hooksPath=/dev/null", "-C", cwd, *args],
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


def _make_stat(mode, st_uid, st_gid, file_type=stat.S_IFREG, st_nlink=1, st_ino=1, st_mtime_ns=0, st_size=0):
    return os.stat_result((file_type | mode, st_ino, 1, st_nlink, st_uid, st_gid, st_size, 0, st_mtime_ns, 0))


def _build_ancestry(target_path, target_stat, default_dir, dir_overrides=None):
    table = {target_path: target_stat}
    overrides = dir_overrides or {}
    cur = os.path.dirname(target_path)
    while True:
        table[cur] = overrides.get(cur, default_dir)
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return table


def _ns_stat(mode, file_type, st_ino, st_mtime_ns, st_size=5):
    return types.SimpleNamespace(
        st_mode=file_type | mode,
        st_dev=1,
        st_ino=st_ino,
        st_nlink=1,
        st_uid=os.getuid(),
        st_gid=0,
        st_size=st_size,
        st_mtime_ns=st_mtime_ns,
    )


# Calibrated benchmark constants for O(n) redaction checks (#22, #26, #30).
# Each base workload is batched up to _BENCH_MAX_BATCH until its 5-run median
# reaches _BENCH_MIN_BASE_SEC so the 4x growth ratio is evaluated above scheduler
# noise without a timing floor; hitting _BENCH_MAX_BATCH below threshold fails loudly.
_BENCH_RUNS = 5
_BENCH_BUDGET_SEC = 0.5
_BENCH_MAX_4X_RATIO = 7.5
_BENCH_MIN_BASE_SEC = 0.01
_BENCH_MAX_BATCH = 256
_BENCH_TOKEN_BASE_REPS = 1000
_BENCH_TOKEN_LARGE_REPS = 4000
_BENCH_BASIC_LEN = 20000
_BENCH_TAIL_BASE_BYTES = 16384
_BENCH_TAIL_LARGE_BYTES = 65536


_CONC_PIN_DRIVER = (
    "import os, sys, time\n"
    "py_dir, fleet, backend, role, p1_loaded, p2_started, p1_written, p2_order = sys.argv[1:9]\n"
    "sys.path.insert(0, py_dir)\n"
    "import cli_dispatch as cd\n"
    "def _wait(p):\n"
    "    end = time.monotonic() + 3.0\n"
    "    while not os.path.exists(p) and time.monotonic() < end:\n"
    "        time.sleep(0.01)\n"
    "    if not os.path.exists(p):\n"
    "        raise RuntimeError(f'timed out waiting for {p}')\n"
    "orig_load = cd._load_existing_for_write\n"
    "orig_write = cd._write_pin_manifest_atomic\n"
    "orig_lock = cd._acquire_tools_dir_lock\n"
    "if role == 'p1':\n"
    "    def _load1(*a, **kw):\n"
    "        res = orig_load(*a, **kw)\n"
    "        with open(p1_loaded, 'w', encoding='utf-8'):\n"
    "            pass\n"
    "        _wait(p2_started)\n"
    "        time.sleep(0.25)\n"
    "        return res\n"
    "    def _write1(*a, **kw):\n"
    "        ok = orig_write(*a, **kw)\n"
    "        if ok:\n"
    "            with open(p1_written, 'w', encoding='utf-8'):\n"
    "                pass\n"
    "        return ok\n"
    "    cd._load_existing_for_write = _load1\n"
    "    cd._write_pin_manifest_atomic = _write1\n"
    "else:\n"
    "    def _lock2(tools_dir):\n"
    "        _wait(p1_loaded)\n"
    "        with open(p2_started, 'w', encoding='utf-8'):\n"
    "            pass\n"
    "        return orig_lock(tools_dir)\n"
    "    def _load2(*a, **kw):\n"
    "        state = 'after' if os.path.exists(p1_written) else 'before'\n"
    "        with open(p2_order, 'w', encoding='utf-8') as fh:\n"
    "            fh.write(state)\n"
    "        return orig_load(*a, **kw)\n"
    "    cd._acquire_tools_dir_lock = _lock2\n"
    "    cd._load_existing_for_write = _load2\n"
    "raise SystemExit(cd.main(['--pin-clis', fleet, '--backend', backend]))\n"
)


def _exact_pattern_bytes(unit, size):
    reps = (size + len(unit) - 1) // len(unit)
    buf = (unit * reps)[:size]
    if len(buf) != size:
        raise AssertionError(f"expected {size} bytes, got {len(buf)}")
    return buf


def _median_sec(fn, runs=_BENCH_RUNS):
    samples = []
    out = None
    for _ in range(runs):
        t0 = time.monotonic()
        out = fn()
        samples.append(time.monotonic() - t0)
    return statistics.median(samples), out


def _calibrate_batch_median(fn_base, fn_large):
    batch = 1
    med_base, out_base = 0.0, None
    while True:
        def _run_base(k=batch):
            res = None
            for _ in range(k):
                res = fn_base()
            return res

        med_base, out_base = _median_sec(_run_base)
        if med_base >= _BENCH_MIN_BASE_SEC or batch >= _BENCH_MAX_BATCH:
            break
        batch *= 2
    if med_base < _BENCH_MIN_BASE_SEC:
        raise AssertionError(
            f"benchmark calibration hit _BENCH_MAX_BATCH={_BENCH_MAX_BATCH} "
            f"below _BENCH_MIN_BASE_SEC={_BENCH_MIN_BASE_SEC:.4f}s (med_base={med_base:.6f}s)"
        )

    def _run_large(k=batch):
        res = None
        for _ in range(k):
            res = fn_large()
        return res

    med_large, out_large = _median_sec(_run_large)
    return batch, med_base, med_large, out_base, out_large


def _wait_for_paths(paths, timeout_sec=3.0):
    deadline = time.monotonic() + timeout_sec
    while time.monotonic() < deadline and not all(os.path.exists(p) for p in paths):
        time.sleep(0.02)
    return all(os.path.exists(p) for p in paths)


def _raise_walk_err(exc):
    raise exc


def _hide_std_paths():
    real_exists = os.path.exists
    real_islink = os.path.islink
    std_prefixes = ("/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/", "/bin/")

    def _exists(p):
        return False if p.startswith(std_prefixes) else real_exists(p)

    def _islink(p):
        return False if p.startswith(std_prefixes) else real_islink(p)

    return _exists, _islink


class _MockChild:
    def __init__(self, pid=424242):
        self.pid = pid
        self.returncode = None


def _shared_mode_trust_cases(uid, approved_dir):
    return [
        ("uid gid0 dir", 0o775, uid, 0, stat.S_IFDIR, approved_dir, False),
        ("uid gid0 reg file", 0o775, uid, 0, stat.S_IFREG, approved_dir, False),
        ("root gid0 dir", 0o775, 0, 0, stat.S_IFDIR, approved_dir, True),
        ("root gid0 reg file", 0o775, 0, 0, stat.S_IFREG, approved_dir, True),
        ("world-writable dir", 0o777, 0, 0, stat.S_IFDIR, approved_dir, False),
        ("world-writable reg file", 0o777, uid, 0, stat.S_IFREG, approved_dir, False),
        ("foreign uid dir", 0o755, 999, 0, stat.S_IFDIR, approved_dir, False),
        ("foreign uid reg file", 0o755, 999, 0, stat.S_IFREG, approved_dir, False),
    ]


def _darwin_mode_cases(uid, admin_gid, staff_gid, approved_dir):
    shared = [
        (label, mode, st_uid, st_gid, ftype, dpath, True, want)
        for label, mode, st_uid, st_gid, ftype, dpath, want in _shared_mode_trust_cases(uid, approved_dir)
    ]
    return shared + [
        ("uid admin dir approved", 0o775, uid, admin_gid, stat.S_IFDIR, approved_dir, True, True),
        ("root admin dir approved", 0o775, 0, admin_gid, stat.S_IFDIR, "/usr/local/bin", True, True),
        ("apps admin dir approved", 0o775, uid, admin_gid, stat.S_IFDIR, "/Applications/App", True, True),
        ("case mismatch homebrew", 0o775, uid, admin_gid, stat.S_IFDIR, "/OPT/HOMEBREW/Caskroom", True, False),
        ("case mismatch applications", 0o775, uid, admin_gid, stat.S_IFDIR, "/applications/App", True, False),
        ("case mismatch usr local", 0o775, uid, admin_gid, stat.S_IFDIR, "/USR/LOCAL/bin", True, False),
        ("unapproved user dir", 0o775, uid, admin_gid, stat.S_IFDIR, "/Users/alice/bin", True, False),
        ("prefix lookalike dir", 0o775, uid, admin_gid, stat.S_IFDIR, "/opt/homebrew-evil/bin", True, False),
        ("missing dir_path", 0o775, uid, admin_gid, stat.S_IFDIR, None, True, False),
        ("admin exception disabled", 0o775, uid, admin_gid, stat.S_IFDIR, approved_dir, False, False),
        ("uid staff dir", 0o775, uid, staff_gid, stat.S_IFDIR, approved_dir, True, False),
        ("root staff dir", 0o775, 0, staff_gid, stat.S_IFDIR, approved_dir, True, False),
        ("uid admin reg file", 0o775, uid, admin_gid, stat.S_IFREG, approved_dir, True, False),
        ("root admin reg file", 0o775, 0, admin_gid, stat.S_IFREG, approved_dir, True, False),
    ]


class _CaptureStream:
    def __init__(self):
        self.buffer = io.BytesIO()

    def write(self, text):
        self.buffer.write(text.encode("utf-8"))
        return len(text)

    def flush(self):
        pass

    def text(self):
        return self.buffer.getvalue().decode("utf-8", "replace")


class _TempFleetTestCase(unittest.TestCase):
    """Temp fixture base for dispatcher tests requiring real filesystem trees.

    Positive executable shims cannot reside under /tmp or the fleet root because
    the resolver rejects those trees as forbidden. Shims default to $HOME/.cache
    and may be redirected via FLEET_TEST_SHIM_BASE to an existing user-owned,
    non-symlink, non-world-writable directory outside forbidden roots whose full
    ancestor chain passes production trust policy. Cleanup registers immediately
    after creation, repairs only non-symlink directories via parent dir_fd
    (descriptor fchmod / no-follow chmod, never widening dirs or chmodding regular
    files), and verifies the fixture root no longer exists afterward.
    """

    def _resolve_shim_base(self):
        override = os.environ.get("FLEET_TEST_SHIM_BASE", "").strip()
        if override:
            st = os.lstat(override)
            uid = os.getuid()
            if not stat.S_ISDIR(st.st_mode) or st.st_uid != uid:
                raise RuntimeError(f"invalid FLEET_TEST_SHIM_BASE: {override}")
            abs_override = os.path.abspath(override)
            real_override = os.path.realpath(override)
            if cd.is_under_forbidden(abs_override, self.fleet) or cd.is_under_forbidden(real_override, self.fleet):
                raise RuntimeError(f"FLEET_TEST_SHIM_BASE is under a forbidden root: {override}")
            gid_resolver = cd._make_admin_gid_resolver()
            cur = real_override
            for _ in range(64):
                dst = os.stat(cur)
                if not stat.S_ISDIR(dst.st_mode) or not cd._mode_trusted(
                    dst, uid, dir_path=cur, allow_macos_admin_dir=True, admin_gid=gid_resolver
                ):
                    raise RuntimeError(f"untrusted FLEET_TEST_SHIM_BASE ancestor: {cur}")
                parent = os.path.dirname(cur)
                if parent == cur:
                    return real_override
                cur = parent
            raise RuntimeError(f"FLEET_TEST_SHIM_BASE ancestor walk exceeded depth limit: {override}")
        real_cache = os.path.join(os.path.expanduser("~"), ".cache")
        os.makedirs(real_cache, mode=0o700, exist_ok=True)
        return real_cache

    def setUp(self):
        self.tmpd = tempfile.mkdtemp(prefix="cli-dispatch-ut.")
        self.addCleanup(self._remove_tree_strict, self.tmpd)
        self.home = os.path.realpath(os.path.join(self.tmpd, "home"))
        os.makedirs(os.path.join(self.home, ".cache"), mode=0o700, exist_ok=True)
        self.fleet = os.path.join(self.tmpd, "fleet")
        os.makedirs(os.path.join(self.fleet, "tools"), exist_ok=True)
        os.makedirs(os.path.join(self.fleet, "config"), exist_ok=True)
        shim_base = self._resolve_shim_base()
        self.shim_root = tempfile.mkdtemp(prefix="fleet-ut-shims.", dir=shim_base)
        self.addCleanup(self._remove_tree_strict, self.shim_root)
        os.chmod(self.shim_root, 0o700)

    def _ensure_dir_0700(self, path):
        parent, name = os.path.split(os.path.normpath(path))
        if not name:
            return
        pflags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
        pfd = os.open(os.path.realpath(parent or "."), pflags)
        try:
            st = os.stat(name, dir_fd=pfd, follow_symlinks=False)
            if not stat.S_ISDIR(st.st_mode) or (st.st_mode & 0o700) == 0o700:
                return
            try:
                dfd = os.open(name, pflags, dir_fd=pfd)
            except PermissionError:
                if hasattr(os, "O_PATH"):
                    dfd = os.open(
                        name,
                        os.O_PATH | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0),
                        dir_fd=pfd,
                    )
                    try:
                        if not stat.S_ISDIR(os.fstat(dfd).st_mode):
                            return
                        proc_fd = f"/proc/self/fd/{dfd}"
                        if not os.path.exists(proc_fd):
                            raise
                        os.chmod(proc_fd, 0o700)
                    finally:
                        os.close(dfd)
                elif os.chmod in os.supports_dir_fd and os.chmod in os.supports_follow_symlinks:
                    # Darwin lacks O_PATH and refuses O_RDONLY on 0o000 dirs, so parent-dir_fd
                    # fchmodat(..., AT_SYMLINK_NOFOLLOW) is the strongest test-cleanup primitive.
                    os.chmod(name, 0o700, dir_fd=pfd, follow_symlinks=False)
                else:
                    raise
            else:
                try:
                    os.fchmod(dfd, 0o700)
                finally:
                    os.close(dfd)
        finally:
            os.close(pfd)

    def _remove_tree_strict(self, root):
        try:
            st = os.lstat(root)
        except FileNotFoundError:
            return
        if stat.S_ISDIR(st.st_mode):
            self._ensure_dir_0700(root)
            for dirpath, dirnames, _filenames in os.walk(root, topdown=True, onerror=_raise_walk_err):
                for name in dirnames:
                    self._ensure_dir_0700(os.path.join(dirpath, name))
            shutil.rmtree(root)
        else:
            os.unlink(root)
        with self.assertRaises(FileNotFoundError):
            os.lstat(root)

    def _make_shim(self, name, body, directory=None):
        base = directory or self.shim_root
        path = os.path.join(base, name)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(body)
        os.chmod(path, 0o755)
        # Pre-warm newly created executable to avoid macOS first-exec scan races.
        warm = subprocess.run([path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
        self.assertEqual(warm.returncode, 0, f"shim pre-warm failed for {name}: rc={warm.returncode}")
        return path

    def _write_pin(self, mapping, pin_path=None):
        path = pin_path or os.path.join(self.fleet, "tools", "cli-sha256")
        with open(path, "w", encoding="utf-8") as fh:
            for backend, digest in mapping.items():
                fh.write(f"{backend} {digest}\n")
        os.chmod(path, 0o644)
        return path


class TrustPolicyUnitTests(unittest.TestCase):
    """Fixture-free unit tests for mode, ancestry, descriptor, and Git trust policy (#25)."""

    def _strict_admin_getgrnam(self, gid):
        def _lookup(group_name):
            self.assertEqual(group_name, "admin", f"unexpected group lookup: {group_name!r}")
            return types.SimpleNamespace(gr_gid=gid)
        return _lookup

    def test_mode_trusted_darwin_matrix(self):
        uid, staff_gid, approved_dir = 501, 20, "/opt/homebrew/Caskroom"
        for admin_gid in (80, 54321):
            cases = _darwin_mode_cases(uid, admin_gid, staff_gid, approved_dir)
            with self.subTest(admin_gid=admin_gid), \
                 mock.patch.object(cd.sys, "platform", "darwin"), \
                 mock.patch.object(grp, "getgrnam", side_effect=self._strict_admin_getgrnam(admin_gid)):
                for label, mode, st_uid, st_gid, ftype, dpath, allow_admin, want in cases:
                    with self.subTest(case=label):
                        st = _make_stat(mode, st_uid, st_gid, file_type=ftype)
                        got = cd._mode_trusted(st, uid, dir_path=dpath, allow_macos_admin_dir=allow_admin)
                        self.assertIs(got, want)

        # Missing macOS admin group fails closed.
        with mock.patch.object(cd.sys, "platform", "darwin"), \
             mock.patch.object(grp, "getgrnam", side_effect=KeyError("admin")):
            st_dir = _make_stat(0o775, uid, 80, file_type=stat.S_IFDIR)
            self.assertFalse(cd._mode_trusted(st_dir, uid, dir_path=approved_dir))

    def test_mode_trusted_non_darwin_matrix(self):
        uid = 501
        cases = _shared_mode_trust_cases(uid, "/opt/homebrew/bin") + [
            ("uid gid80 dir", 0o775, uid, 80, stat.S_IFDIR, "/opt/homebrew/bin", False),
            ("root gid80 dir", 0o775, 0, 80, stat.S_IFDIR, "/opt/homebrew/bin", False),
        ]
        with mock.patch.object(cd.sys, "platform", "linux"), \
             mock.patch.object(grp, "getgrnam", side_effect=AssertionError("getgrnam called off Darwin")) as m_grp:
            for label, mode, st_uid, st_gid, ftype, dpath, want in cases:
                with self.subTest(case=label):
                    st = _make_stat(mode, st_uid, st_gid, file_type=ftype)
                    self.assertIs(cd._mode_trusted(st, uid, dir_path=dpath), want)
            m_grp.assert_not_called()

    def _ancestry_fixture(self):
        uid, admin_gid = 501, 54321
        target = "/opt/homebrew/Caskroom/tool/pkg/bin/tool"
        reg_ok = _make_stat(0o755, uid, admin_gid, file_type=stat.S_IFREG)
        dir_root_ok = _make_stat(0o755, 0, 0, file_type=stat.S_IFDIR)
        dir_admin_ok = _make_stat(0o775, uid, admin_gid, file_type=stat.S_IFDIR)
        table_ok = _build_ancestry(
            target,
            reg_ok,
            dir_root_ok,
            {"/opt/homebrew/Caskroom": dir_admin_ok, "/opt/homebrew": dir_admin_ok},
        )
        return uid, admin_gid, target, reg_ok, dir_root_ok, dir_admin_ok, table_ok

    def test_chain_trusted_mocked_ancestry_order_and_caching(self):
        # Mocked ancestry unit test (does not touch the real filesystem).
        uid, admin_gid, target, _reg_ok, _dir_root_ok, _dir_admin_ok, table_ok = self._ancestry_fixture()
        visited = []

        def _stat_record(path):
            visited.append(path)
            if path not in table_ok:
                raise FileNotFoundError(path)
            return table_ok[path]

        with mock.patch.object(cd.sys, "platform", "darwin"), \
             mock.patch.object(grp, "getgrnam", side_effect=self._strict_admin_getgrnam(admin_gid)) as m_grp, \
             mock.patch.object(cd.os, "stat", side_effect=_stat_record):
            self.assertTrue(cd.chain_trusted(target, uid))
            self.assertEqual(m_grp.call_count, 1)
        self.assertEqual(
            visited,
            [
                target,
                "/opt/homebrew/Caskroom/tool/pkg/bin",
                "/opt/homebrew/Caskroom/tool/pkg",
                "/opt/homebrew/Caskroom/tool",
                "/opt/homebrew/Caskroom",
                "/opt/homebrew",
                "/opt",
                "/",
            ],
        )

    def test_chain_trusted_rejects_bad_ancestors_and_targets(self):
        uid, admin_gid, target, reg_ok, dir_root_ok, dir_admin_ok, table_ok = self._ancestry_fixture()
        unapproved = "/Users/alice/local/bin/tool"
        table_unapproved = _build_ancestry(unapproved, reg_ok, dir_root_ok, {"/Users/alice/local": dir_admin_ok})
        with mock.patch.object(cd.sys, "platform", "darwin"), \
             mock.patch.object(grp, "getgrnam", side_effect=self._strict_admin_getgrnam(admin_gid)), \
             mock.patch.object(cd.os, "stat", side_effect=lambda p: table_unapproved[p]):
            self.assertFalse(cd.chain_trusted(unapproved, uid))

        # Early stop traversal order when an ancestor fails.
        t_stop = dict(table_ok)
        t_stop["/opt/homebrew/Caskroom"] = _make_stat(0o775, uid, 20, stat.S_IFDIR)
        visited_stop = []
        with mock.patch.object(cd.sys, "platform", "darwin"), \
             mock.patch.object(grp, "getgrnam", side_effect=self._strict_admin_getgrnam(admin_gid)), \
             mock.patch.object(cd.os, "stat", side_effect=lambda p: (visited_stop.append(p), t_stop[p])[1]):
            self.assertFalse(cd.chain_trusted(target, uid))
        self.assertEqual(
            visited_stop,
            [
                target,
                "/opt/homebrew/Caskroom/tool/pkg/bin",
                "/opt/homebrew/Caskroom/tool/pkg",
                "/opt/homebrew/Caskroom/tool",
                "/opt/homebrew/Caskroom",
            ],
        )

        bad_cases = (
            ("admin-writable target", target, _make_stat(0o775, uid, admin_gid, stat.S_IFREG)),
            ("untrusted root 0777", "/", _make_stat(0o777, 0, 0, stat.S_IFDIR)),
            ("untrusted root foreign uid", "/", _make_stat(0o755, 999, 0, stat.S_IFDIR)),
            ("non-dir ancestor reg", "/opt/homebrew", _make_stat(0o755, 0, 0, stat.S_IFREG)),
            ("non-dir ancestor fifo", "/opt/homebrew", _make_stat(0o755, 0, 0, stat.S_IFIFO)),
            ("non-reg target dir", target, _make_stat(0o755, uid, admin_gid, stat.S_IFDIR)),
            ("non-reg target fifo", target, _make_stat(0o755, uid, admin_gid, stat.S_IFIFO)),
            ("non-reg target symlink", target, _make_stat(0o755, uid, admin_gid, stat.S_IFLNK)),
        )
        for label, bad_path, bad_st in bad_cases:
            with self.subTest(case=label):
                t_bad = dict(table_ok)
                t_bad[bad_path] = bad_st
                with mock.patch.object(cd.sys, "platform", "darwin"), \
                     mock.patch.object(grp, "getgrnam", side_effect=self._strict_admin_getgrnam(admin_gid)), \
                     mock.patch.object(cd.os, "stat", side_effect=lambda p: t_bad[p]):
                    self.assertFalse(cd.chain_trusted(target, uid))

    def test_chain_trusted_depth_boundary_and_os_errors(self):
        uid = 501
        reg_ok = _make_stat(0o755, uid, 0, stat.S_IFREG)
        dir_ok = _make_stat(0o755, 0, 0, stat.S_IFDIR)
        # 63 subdirectories + "/" == 64 iterations (passes); 64 subdirectories + "/" == 65 (fails).
        path_64 = "/" + "/".join(["d"] * 63) + "/bin"
        path_65 = "/" + "/".join(["d"] * 64) + "/bin"
        t_64 = _build_ancestry(path_64, reg_ok, dir_ok)
        t_65 = _build_ancestry(path_65, reg_ok, dir_ok)
        with mock.patch.object(cd.os, "stat", side_effect=lambda p: t_64[p]):
            self.assertTrue(cd.chain_trusted(path_64, uid))
        with mock.patch.object(cd.os, "stat", side_effect=lambda p: t_65[p]):
            self.assertFalse(cd.chain_trusted(path_65, uid))

        target = "/usr/local/bin/tool"
        table = _build_ancestry(target, reg_ok, dir_ok)
        for label, fail_path, exc in (
            ("target ENOENT", target, FileNotFoundError(target)),
            ("target EACCES", target, PermissionError(target)),
            ("ancestor ENOENT", "/usr/local", FileNotFoundError("/usr/local")),
            ("ancestor EACCES", "/usr/local", PermissionError("/usr/local")),
            ("ancestor OSError", "/usr", OSError("io error")),
        ):
            with self.subTest(case=label):
                def _stat_err(p, _fp=fail_path, _exc=exc):
                    if p == _fp:
                        raise _exc
                    return table[p]
                with mock.patch.object(cd.os, "stat", side_effect=_stat_err):
                    self.assertFalse(cd.chain_trusted(target, uid))

    def test_open_and_hash_trusted_flags_and_success(self):
        uid = os.getuid()
        want_flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
        seen_flags, closed_fds, chunks = [], [], [b"abc", b""]
        with mock.patch.object(cd, "is_under_forbidden", return_value=False), \
             mock.patch.object(cd, "chain_trusted", return_value=True), \
             mock.patch.object(cd.os, "open", side_effect=lambda _p, f: (seen_flags.append(f), 99)[1]), \
             mock.patch.object(cd.os, "fstat", return_value=_make_stat(0o755, uid, 0, stat.S_IFREG)), \
             mock.patch.object(cd.os, "read", side_effect=lambda _fd, _n: chunks.pop(0)), \
             mock.patch.object(cd.os, "close", side_effect=lambda fd: closed_fds.append(fd)):
            res = cd._open_and_hash_trusted("/fleet", "agy", "/opt/homebrew/bin/agy")
        self.assertEqual(seen_flags, [want_flags])
        self.assertEqual(closed_fds, [99])
        self.assertIsNotNone(res)
        self.assertEqual(res[1], hashlib.sha256(b"abc").hexdigest())

    def test_open_and_hash_trusted_rejects_untrusted_fd_and_blocking_read(self):
        uid = os.getuid()
        for label, bad_st in (
            ("world-writable", _make_stat(0o777, uid, 0, stat.S_IFREG)),
            ("uid gid0 group-writable", _make_stat(0o775, uid, 0, stat.S_IFREG)),
            ("fifo", _make_stat(0o755, uid, 0, stat.S_IFIFO)),
        ):
            with self.subTest(case=label):
                closed, err = [], _CaptureStream()
                with mock.patch.object(cd, "is_under_forbidden", return_value=False), \
                     mock.patch.object(cd, "chain_trusted", return_value=True), \
                     mock.patch.object(cd.os, "open", return_value=77), \
                     mock.patch.object(cd.os, "fstat", return_value=bad_st), \
                     mock.patch.object(cd.os, "read", side_effect=AssertionError("os.read called on untrusted fd")) as m_read, \
                     mock.patch.object(cd.os, "close", side_effect=lambda fd: closed.append(fd)), \
                     mock.patch.object(sys, "stderr", err):
                    self.assertIsNone(cd._open_and_hash_trusted("/fleet", "agy", "/opt/homebrew/bin/agy"))
                m_read.assert_not_called()
                self.assertIn("refusing untrusted executable file", err.text())
                self.assertEqual(closed, [77])

        closed = []
        with mock.patch.object(cd, "is_under_forbidden", return_value=False), \
             mock.patch.object(cd, "chain_trusted", return_value=True), \
             mock.patch.object(cd.os, "open", return_value=88), \
             mock.patch.object(cd.os, "fstat", return_value=_make_stat(0o755, uid, 0, stat.S_IFREG)), \
             mock.patch.object(cd.os, "read", side_effect=BlockingIOError("would block")), \
             mock.patch.object(cd.os, "close", side_effect=lambda fd: closed.append(fd)):
            self.assertIsNone(cd._open_and_hash_trusted("/fleet", "agy", "/opt/homebrew/bin/agy"))
        self.assertEqual(closed, [88])

    def test_hash_pin_admin_dir_policy(self):
        uid, admin_gid = os.getuid(), 54321
        for label, target, admin_dir, want_rc in (
            ("approved", "/opt/homebrew/Caskroom/codex/bin/codex", "/opt/homebrew/Caskroom", 0),
            ("unapproved", "/Users/alice/local/bin/codex", "/Users/alice/local", 126),
        ):
            with self.subTest(case=label):
                reg = _make_stat(0o755, uid, admin_gid, stat.S_IFREG)
                table = _build_ancestry(target, reg, _make_stat(0o755, 0, 0, stat.S_IFDIR), {admin_dir: _make_stat(0o775, uid, admin_gid, stat.S_IFDIR)})
                chunks, so, se, closed = [b"codex-bytes", b""], _CaptureStream(), _CaptureStream(), []
                with mock.patch.object(cd.sys, "platform", "darwin"), \
                     mock.patch.object(grp, "getgrnam", side_effect=self._strict_admin_getgrnam(admin_gid)), \
                     mock.patch.object(cd, "is_under_forbidden", return_value=False), \
                     mock.patch.object(cd.os.path, "exists", side_effect=lambda p, _t=target: p == _t), \
                     mock.patch.object(cd.os.path, "islink", return_value=False), \
                     mock.patch.object(cd.os, "access", side_effect=lambda p, _m, _t=target: p == _t), \
                     mock.patch.object(cd.os.path, "realpath", side_effect=lambda p: p), \
                     mock.patch.object(cd.os, "stat", side_effect=lambda p, _tbl=table: _tbl[p]), \
                     mock.patch.object(cd.os, "open", return_value=55), \
                     mock.patch.object(cd.os, "fstat", return_value=reg), \
                     mock.patch.object(cd.os, "read", side_effect=lambda _fd, _n, _c=chunks: _c.pop(0)), \
                     mock.patch.object(cd.os, "close", side_effect=lambda fd, _cl=closed: _cl.append(fd)), \
                     mock.patch.dict(os.environ, {"PATH": os.path.dirname(target), "HOME": "/nonexistent"}, clear=True), \
                     mock.patch.object(sys, "stdout", so), \
                     mock.patch.object(sys, "stderr", se):
                    rc = cd.main(["--hash-pin", "/fleet", "codex"])
                self.assertEqual(rc, want_rc)
                if want_rc == 0:
                    self.assertEqual(so.text(), f"codex {hashlib.sha256(b'codex-bytes').hexdigest()}\n")
                    self.assertEqual(closed, [55])
                else:
                    self.assertEqual(so.text(), "")
                    self.assertIn("refusing untrusted executable path", se.text())
                    self.assertEqual(closed, [])

    def test_trusted_git_bin_strict_policy(self):
        admin_gid, uid = 80, os.getuid()
        seen_allow_flags = []

        def _fake_chain(real, _uid, allow_macos_admin_dir=True):
            seen_allow_flags.append((real, allow_macos_admin_dir))
            if real == "/opt/homebrew/bin/git":
                return allow_macos_admin_dir
            return real == "/usr/bin/git"

        with mock.patch.object(cd.os.path, "isfile", return_value=True), \
             mock.patch.object(cd.os, "access", return_value=True), \
             mock.patch.object(cd.os.path, "realpath", side_effect=lambda p: p), \
             mock.patch.object(cd.os, "stat", return_value=_make_stat(0o755, 0, 0, stat.S_IFREG)), \
             mock.patch.object(cd, "chain_trusted", side_effect=_fake_chain):
            self.assertEqual(cd._trusted_git_bin(), "/usr/bin/git")
        self.assertEqual(seen_allow_flags, [("/usr/bin/git", False)])

        hb_git = "/opt/homebrew/Caskroom/git/bin/git"
        t_hb = _build_ancestry(
            hb_git,
            _make_stat(0o755, uid, admin_gid, stat.S_IFREG),
            _make_stat(0o755, 0, 0, stat.S_IFDIR),
            {"/opt/homebrew/Caskroom": _make_stat(0o775, uid, admin_gid, stat.S_IFDIR)},
        )
        with mock.patch.object(cd.sys, "platform", "darwin"), \
             mock.patch.object(grp, "getgrnam", side_effect=self._strict_admin_getgrnam(admin_gid)), \
             mock.patch.object(cd.os.path, "isfile", side_effect=lambda p: p == "/opt/homebrew/bin/git"), \
             mock.patch.object(cd.os, "access", side_effect=lambda p, _m: p == "/opt/homebrew/bin/git"), \
             mock.patch.object(cd.os.path, "realpath", side_effect=lambda p: hb_git if p == "/opt/homebrew/bin/git" else p), \
             mock.patch.object(cd.os, "stat", side_effect=lambda p: t_hb[p]):
            self.assertIsNone(cd._trusted_git_bin())


class BackendCmdAndPromptTests(unittest.TestCase):
    """Fixture-free tests for backend argv generation, prompt validation, and stdout copy."""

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

    def test_build_backend_cmd_unknown_access_mode_returns_none(self):
        self.assertEqual(cd.DEFAULT_ATTEMPT_TIMEOUT_SEC, 600.0)
        for backend in ("agy", "codex", "grok"):
            self.assertIsNone(cd.build_backend_cmd(backend, f"/usr/bin/{backend}", "m", "unknown", "hi"))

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


class ManifestAndResolverTests(_TempFleetTestCase):
    """Manifest validation (#2, #8), symlink resolution (#32), and CLI helper modes (#33)."""

    def test_remove_tree_strict_propagates_lstat_and_walk_errors(self):
        target = os.path.join(self.tmpd, "strict-err-dir")
        os.makedirs(target)
        with mock.patch.object(os, "lstat", side_effect=PermissionError("lstat denied")):
            with self.assertRaises(PermissionError):
                self._remove_tree_strict(target)

        def _failing_walk(_root, topdown=True, onerror=None):
            self.assertTrue(topdown)
            onerror(PermissionError("walk denied"))
            return iter(())

        with mock.patch.object(os, "walk", side_effect=_failing_walk):
            with self.assertRaises(PermissionError):
                self._remove_tree_strict(target)

    def test_remove_tree_strict_preserves_external_hardlink_and_repairs_dir_0700(self):
        ext_file = os.path.join(self.tmpd, "external-secret")
        with open(ext_file, "w", encoding="utf-8") as fh:
            fh.write("x")
        os.chmod(ext_file, 0o600)
        ext_dir = os.path.join(self.tmpd, "external-dir")
        os.makedirs(ext_dir, mode=0o500)
        self.addCleanup(lambda: os.chmod(ext_dir, 0o700) if os.path.exists(ext_dir) else None)
        tree = os.path.join(self.tmpd, "rm-tree")
        sub = os.path.join(tree, "locked")
        os.makedirs(sub, mode=0o700)
        os.link(ext_file, os.path.join(sub, "hl"))
        os.symlink(ext_dir, os.path.join(tree, "ext-link"))
        os.chmod(sub, 0o000)
        self._remove_tree_strict(tree)
        self.assertEqual(stat.S_IMODE(os.lstat(ext_file).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.lstat(ext_dir).st_mode), 0o500)

    def test_resolve_shim_base_validates_full_ancestor_trust(self):
        uid = os.getuid()
        base = "/opt/fixture/shims"
        good_dir = _make_stat(0o755, uid, 0, stat.S_IFDIR)
        gw_dir = _make_stat(0o775, uid, 20, stat.S_IFDIR)
        table_ok = _build_ancestry(base, good_dir, good_dir)
        table_bad_self = _build_ancestry(base, gw_dir, good_dir)
        table_bad_anc = _build_ancestry(base, good_dir, good_dir, {"/opt": gw_dir})
        with mock.patch.dict(os.environ, {"FLEET_TEST_SHIM_BASE": base}), \
             mock.patch.object(os.path, "realpath", return_value=base), \
             mock.patch.object(os.path, "abspath", return_value=base), \
             mock.patch.object(cd, "is_under_forbidden", return_value=False), \
             mock.patch.object(os, "getuid", return_value=uid):
            with mock.patch.object(os, "lstat", return_value=good_dir), \
                 mock.patch.object(os, "stat", side_effect=lambda p: table_ok[p]):
                self.assertEqual(self._resolve_shim_base(), base)
            with mock.patch.object(os, "lstat", return_value=gw_dir), \
                 mock.patch.object(os, "stat", side_effect=lambda p: table_bad_self[p]):
                with self.assertRaisesRegex(RuntimeError, "untrusted FLEET_TEST_SHIM_BASE ancestor"):
                    self._resolve_shim_base()
            with mock.patch.object(os, "lstat", return_value=good_dir), \
                 mock.patch.object(os, "stat", side_effect=lambda p: table_bad_anc[p]):
                with self.assertRaisesRegex(RuntimeError, "untrusted FLEET_TEST_SHIM_BASE ancestor: /opt"):
                    self._resolve_shim_base()

    def test_read_pin_manifest_types_and_permissions(self):
        self.assertIsNone(cd._read_pin_manifest(os.path.join(self.tmpd, "does-not-exist")))
        real_ok = os.path.join(self.tmpd, "real-pin")
        hex64 = "a" * 64
        with open(real_ok, "w", encoding="utf-8") as fh:
            fh.write(f"agy {hex64.upper()}\ncodex {'b' * 64}\n")
        os.chmod(real_ok, 0o644)
        self.assertEqual(cd._read_pin_manifest(real_ok), {"agy": hex64, "codex": "b" * 64})
        self.assertIsNone(cd._read_pin_manifest(real_ok, require_complete=True))

        sym = os.path.join(self.tmpd, "sym-pin")
        os.symlink(real_ok, sym)
        dpath = os.path.join(self.tmpd, "dir-pin")
        os.makedirs(dpath)
        for bad in (sym, dpath):
            self.assertIsNone(cd._read_pin_manifest(bad))

        fifo = os.path.join(self.tmpd, "fifo-pin")
        os.mkfifo(fifo)
        probe = subprocess.run(
            [sys.executable, "-I", "-B", "-c", f"import sys; sys.path.insert(0, {PY_DIR!r}); import cli_dispatch as cd; print('NONE' if cd._read_pin_manifest({fifo!r}) is None else 'FAIL')"],
            capture_output=True,
            text=True,
            timeout=3.0,
        )
        self.assertEqual(probe.returncode, 0, probe.stderr)
        self.assertEqual(probe.stdout.strip(), "NONE")

        hl1, hl2 = os.path.join(self.tmpd, "pin-hl1"), os.path.join(self.tmpd, "pin-hl2")
        with open(hl1, "w", encoding="utf-8") as fh:
            fh.write(f"agy {hex64}\n")
        os.chmod(hl1, 0o644)
        os.link(hl1, hl2)
        self.assertIsNone(cd._read_pin_manifest(hl1))

        self._assert_manifest_owner_mode_rules(real_ok, hex64)

    def _assert_manifest_owner_mode_rules(self, real_ok, hex64):
        for label, uid_val, st_val, want_none in (
            ("nonroot group-writable", 501, _make_stat(0o664, 501, 20, stat.S_IFREG, st_nlink=1), True),
            ("root:0 group-writable", 0, _make_stat(0o664, 0, 0, stat.S_IFREG, st_nlink=1), False),
            ("world-writable", 501, _make_stat(0o666, 501, 20, stat.S_IFREG, st_nlink=1), True),
            ("foreign owner", 501, _make_stat(0o644, 999, 0, stat.S_IFREG, st_nlink=1), True),
        ):
            with self.subTest(case=label), \
                 mock.patch.object(cd.os, "getuid", return_value=uid_val), \
                 mock.patch.object(cd.os, "fstat", return_value=st_val):
                got = cd._read_pin_manifest(real_ok)
                self.assertIs(got is None, want_none)
        if os.geteuid() != 0:
            pm = os.path.join(self.tmpd, "pin-real-gw")
            with open(pm, "w", encoding="utf-8") as fh:
                fh.write(f"agy {hex64}\n")
            os.chmod(pm, 0o664)
            self.assertIsNone(cd._read_pin_manifest(pm))

    def test_read_pin_manifest_content_validation(self):
        hex64 = "a" * 64
        oversize = os.path.join(self.tmpd, "big-pin")
        with open(oversize, "w", encoding="utf-8") as fh:
            fh.write("#" + ("x" * 70000) + "\n")
        os.chmod(oversize, 0o644)
        self.assertIsNone(cd._read_pin_manifest(oversize))

        bad_utf8 = os.path.join(self.tmpd, "utf8-pin")
        with open(bad_utf8, "wb") as fh:
            fh.write(b"\xff\xfe\xfd")
        os.chmod(bad_utf8, 0o644)
        self.assertIsNone(cd._read_pin_manifest(bad_utf8))

        invalid_contents = {
            "missing_hash": "agy\n",
            "extra_token": f"agy {hex64} extra\n",
            "duplicate": f"agy {hex64}\nagy {hex64}\n",
            "unknown_backend": f"bogus {hex64}\n",
            "shorthex": f"agy {'a' * 63}\n",
            "nonhex": f"agy {'g' * 64}\n",
        }
        for label, body in invalid_contents.items():
            with self.subTest(case=label):
                p_bad = os.path.join(self.tmpd, f"bad-{label}")
                with open(p_bad, "w", encoding="utf-8") as fh:
                    fh.write(body)
                os.chmod(p_bad, 0o644)
                self.assertIsNone(cd._read_pin_manifest(p_bad))

    def test_verify_pin_matches_and_detects_tamper_and_missing(self):
        agy = self._make_shim("agy", "#!/bin/sh\necho ok\n")
        digest = _sha256_file(agy)
        self._write_pin({"agy": digest})
        self.assertTrue(cd.verify_pin(self.fleet, "agy", agy))
        self.assertFalse(cd.verify_pin(self.fleet, "codex", agy))
        with open(agy, "a", encoding="utf-8") as fh:
            fh.write("# tampered\n")
        err = _CaptureStream()
        with mock.patch.object(sys, "stderr", err):
            self.assertFalse(cd.verify_pin(self.fleet, "agy", agy))
        self.assertIn("--backend agy", err.text())
        self.assertIn("--check", err.text())

    def test_resolve_cli_bin_unknown_missing_and_permissions(self):
        self.assertEqual(cd.resolve_cli_bin(self.fleet, "nope", raw_path=self.shim_root, home=self.home), (None, 126))
        hide_exists, hide_islink = _hide_std_paths()
        with mock.patch("shutil.which", return_value=None), \
             mock.patch("os.path.exists", side_effect=hide_exists), \
             mock.patch("os.path.islink", side_effect=hide_islink):
            self.assertEqual(cd.resolve_cli_bin(self.fleet, "agy", raw_path=self.shim_root, home=self.home), (None, 127))

        self.assertTrue(cd.is_under_forbidden("/tmp/agy", self.fleet))
        self.assertTrue(cd.is_under_forbidden("/var/tmp/agy", self.fleet))
        self.assertTrue(cd.is_under_forbidden(os.path.join(self.fleet, "tools", "agy"), self.fleet))

        nonexec = os.path.join(self.shim_root, "codex")
        with open(nonexec, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        os.chmod(nonexec, 0o644)
        with mock.patch("os.path.exists", side_effect=hide_exists), \
             mock.patch("os.path.islink", side_effect=hide_islink):
            self.assertEqual(cd.resolve_cli_bin(self.fleet, "codex", raw_path=self.shim_root, home=self.home), (None, 127))

        ww_dir = os.path.join(self.shim_root, "ww")
        os.makedirs(ww_dir)
        ww_bin = os.path.join(ww_dir, "grok")
        with open(ww_bin, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        os.chmod(ww_bin, 0o777)
        self.assertEqual(cd.resolve_cli_bin(self.fleet, "grok", raw_path=ww_dir, home=self.home), (None, 126))

        ww_parent = os.path.join(self.shim_root, "wwp")
        os.makedirs(ww_parent)
        os.chmod(ww_parent, 0o777)
        wp_bin = os.path.join(ww_parent, "agy")
        with open(wp_bin, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        os.chmod(wp_bin, 0o755)
        self.assertEqual(cd.resolve_cli_bin(self.fleet, "agy", raw_path=ww_parent, home=self.home), (None, 126))

    def test_resolve_cli_bin_symlink_shapes(self):
        real_dir = os.path.join(self.shim_root, "real-bin")
        os.makedirs(real_dir)
        real_agy = self._make_shim("agy", "#!/bin/sh\nexit 0\n", directory=real_dir)
        real_codex = self._make_shim("codex", "#!/bin/sh\nexit 0\n", directory=real_dir)
        hop1_dir, hop2_dir = os.path.join(self.shim_root, "hop1"), os.path.join(self.shim_root, "hop2")
        os.makedirs(hop1_dir)
        os.makedirs(hop2_dir)
        hop1_link = os.path.join(hop1_dir, "agy-hop")
        os.symlink(real_agy, hop1_link)
        os.symlink(hop1_link, os.path.join(hop2_dir, "agy"))
        self.assertEqual(cd.resolve_cli_bin(self.fleet, "agy", raw_path=hop2_dir, home=self.home), (os.path.realpath(real_agy), 0))

        inter_dir_link = os.path.join(self.shim_root, "dir-link")
        os.symlink(real_dir, inter_dir_link)
        self.assertEqual(cd.resolve_cli_bin(self.fleet, "agy", raw_path=inter_dir_link, home=self.home), (os.path.realpath(real_agy), 0))

        dangling_dir = os.path.join(self.shim_root, "dangling")
        os.makedirs(dangling_dir)
        dangling_link = os.path.join(dangling_dir, "codex")
        os.symlink(os.path.join(self.shim_root, "missing-target"), dangling_link)
        hide_exists, hide_islink = _hide_std_paths()
        real_access, accessed = os.access, []
        with mock.patch("os.path.exists", side_effect=hide_exists), \
             mock.patch("os.path.islink", side_effect=hide_islink), \
             mock.patch("os.access", side_effect=lambda p, m: (accessed.append(p), real_access(p, m))[1]):
            self.assertFalse(os.path.exists(dangling_link))
            self.assertTrue(os.path.islink(dangling_link))
            self.assertEqual(cd.resolve_cli_bin(self.fleet, "codex", raw_path=dangling_dir, home=self.home), (None, 127))
            self.assertIn(dangling_link, accessed)
            self.assertEqual(
                cd.resolve_cli_bin(self.fleet, "codex", raw_path=f"{dangling_dir}{os.pathsep}{real_dir}", home=self.home),
                (os.path.realpath(real_codex), 0),
            )

        tmp_dir = tempfile.mkdtemp(prefix="cli-tmp-target.", dir="/tmp")
        self.addCleanup(self._remove_tree_strict, tmp_dir)
        tmp_bin = os.path.join(tmp_dir, "agy")
        with open(tmp_bin, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        os.chmod(tmp_bin, 0o755)
        mid_tmp, sym_dir = os.path.join(self.shim_root, "mid-tmp"), os.path.join(self.shim_root, "sym")
        os.makedirs(mid_tmp)
        os.makedirs(sym_dir)
        mid_link = os.path.join(mid_tmp, "agy-tmp")
        os.symlink(tmp_bin, mid_link)
        os.symlink(mid_link, os.path.join(sym_dir, "agy"))
        self.assertEqual(cd.resolve_cli_bin(self.fleet, "agy", raw_path=sym_dir, home=self.home), (None, 126))

    def _call_main_with_shims(self, args):
        so, se = _CaptureStream(), _CaptureStream()
        with mock.patch.dict(os.environ, {"PATH": self.shim_root, "HOME": self.home}, clear=False), \
             mock.patch.object(sys, "stdout", so), \
             mock.patch.object(sys, "stderr", se):
            rc = cd.main(args)
        return rc, so.text(), se.text()

    def _prepare_three_shims(self):
        digests = {}
        for name in ("agy", "codex", "grok"):
            p = self._make_shim(name, "#!/bin/sh\nexit 0\n")
            digests[name] = _sha256_file(p)
        cur_pin = self._write_pin(digests, os.path.join(self.fleet, "tools", "cli-sha256"))
        exp_pin = self._write_pin(digests, os.path.join(self.tmpd, "exp-pin"))
        return digests, cur_pin, exp_pin

    def test_main_list_hash_and_dump_modes(self):
        digests, cur_pin, _exp_pin = self._prepare_three_shims()
        rc, out, _err = self._call_main_with_shims(["--list-backends"])
        self.assertEqual(rc, 0)
        self.assertEqual(out.splitlines(), ["agy", "codex", "grok"])

        rc, out, _err = self._call_main_with_shims(["--hash-pin", self.fleet, "agy"])
        self.assertEqual(rc, 0)
        self.assertEqual(out.strip(), f"agy {digests['agy']}")

        rc, out, _err = self._call_main_with_shims(["--dump-manifest", cur_pin])
        self.assertEqual(rc, 0)
        self.assertEqual(out.splitlines(), [f"{k} {digests[k]}" for k in sorted(digests)])

        partial_pin = self._write_pin({"agy": digests["agy"], "codex": digests["codex"]}, os.path.join(self.tmpd, "partial-dump"))
        rc, _out, err = self._call_main_with_shims(["--dump-manifest", partial_pin])
        self.assertEqual(rc, 2)
        self.assertIn("invalid or untrusted pin manifest", err)

    def test_main_check_pin_exit_codes(self):
        digests, cur_pin, exp_pin = self._prepare_three_shims()
        rc, out, _err = self._call_main_with_shims(["--check-pin", cur_pin, exp_pin])
        self.assertEqual(rc, 0)
        self.assertIn("matches the installed CLIs", out)

        rc, _out, err = self._call_main_with_shims(["--check-pin", os.path.join(self.tmpd, "missing-pin"), exp_pin])
        self.assertEqual(rc, 1)
        self.assertIn("missing", err)

        stale_pin = self._write_pin({"agy": "0" * 64, "codex": digests["codex"], "grok": digests["grok"]}, os.path.join(self.tmpd, "stale-pin"))
        rc, _out, err = self._call_main_with_shims(["--check-pin", stale_pin, exp_pin])
        self.assertEqual(rc, 1)
        self.assertIn(f"-agy {'0' * 64}", err)

        partial_pin = self._write_pin({"agy": digests["agy"], "codex": digests["codex"]}, os.path.join(self.tmpd, "partial-pin"))
        rc, _out, err = self._call_main_with_shims(["--check-pin", partial_pin, exp_pin])
        self.assertEqual(rc, 2)
        self.assertIn("invalid or untrusted pin manifest", err)
        rc, _out, err = self._call_main_with_shims(["--check-pin", cur_pin, partial_pin])
        self.assertEqual(rc, 2)
        self.assertIn("invalid generated pin manifest", err)

        sym_pin = os.path.join(self.tmpd, "sym-check-pin")
        os.symlink(cur_pin, sym_pin)
        rc, _out, err = self._call_main_with_shims(["--check-pin", sym_pin, exp_pin])
        self.assertEqual(rc, 2)
        self.assertIn("invalid or untrusted", err)

        for label, exc in (("permission", PermissionError("denied")), ("oserror", OSError("io error"))):
            with self.subTest(case=label), mock.patch.object(cd.os, "lstat", side_effect=exc):
                rc, _out, err = self._call_main_with_shims(["--check-pin", cur_pin, exp_pin])
                self.assertEqual(rc, 2)
                self.assertIn("cannot inspect pin manifest", err)

    def _assert_pin_preserved(self, cur_pin, want_bytes):
        with open(cur_pin, "rb") as fh:
            self.assertEqual(fh.read(), want_bytes)
        leftovers = [n for n in os.listdir(os.path.join(self.fleet, "tools")) if n.startswith(".cli-sha256.")]
        self.assertEqual(leftovers, [])

    def _cleanup_proc(self, proc):
        try:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)
        finally:
            for stream in (proc.stdout, proc.stderr):
                if stream is not None:
                    stream.close()

    def test_pin_clis_arg_parsing_and_error_modes(self):
        digests, cur_pin, _exp_pin = self._prepare_three_shims()
        with open(cur_pin, "rb") as fh:
            orig_bytes = fh.read()
        bad_invocations = (
            ("--help",),
            ("--chek",),
            ("--check", "extra"),
            ("--backend",),
            ("--backend", "-x"),
            ("--backend", "nope"),
            ("--check", "--backend", "codex"),
            ("--check", "--force-replace"),
            ("--backend", "codex", "--force-replace"),
            ("--backend", "codex", "--backend", "codex"),
        )
        for bad in bad_invocations:
            with self.subTest(args=bad):
                rc, _out, _err = self._call_main_with_shims(["--pin-clis", self.fleet, *bad])
                self.assertEqual(rc, 2)
                self._assert_pin_preserved(cur_pin, orig_bytes)

        with open(cur_pin, "w", encoding="utf-8") as fh:
            fh.write("corrupt\n")
        os.chmod(cur_pin, 0o644)
        rc, _out, err = self._call_main_with_shims(["--pin-clis", self.fleet])
        self.assertEqual(rc, 2)
        self.assertIn("--force-replace", err)
        self._assert_pin_preserved(cur_pin, b"corrupt\n")
        rc, _out, _err = self._call_main_with_shims(["--pin-clis", self.fleet, "--force-replace"])
        self.assertEqual(rc, 0)
        self.assertEqual(cd._read_pin_manifest(cur_pin, require_complete=True), digests)

        self._write_pin({"agy": digests["agy"], "codex": digests["codex"]}, cur_pin)
        with open(cur_pin, "rb") as fh:
            inc_bytes = fh.read()
        rc, _out, err = self._call_main_with_shims(["--pin-clis", self.fleet, "--backend", "codex"])
        self.assertEqual(rc, 2)
        self.assertIn("complete, trusted manifest", err)
        self._assert_pin_preserved(cur_pin, inc_bytes)

        os.unlink(cur_pin)
        os.makedirs(cur_pin)
        rc, _out, err = self._call_main_with_shims(["--pin-clis", self.fleet])
        self.assertEqual(rc, 2)
        self.assertIn("directory destination", err)
        self.assertTrue(os.path.isdir(cur_pin))
        self.assertEqual([n for n in os.listdir(os.path.join(self.fleet, "tools")) if n.startswith(".cli-sha256.")], [])

    def test_pin_clis_refresh_failure_injection_preserves_manifest(self):
        _digests, cur_pin, _exp_pin = self._prepare_three_shims()
        with open(cur_pin, "rb") as fh:
            orig_bytes = fh.read()
        with mock.patch.object(cd.os, "lstat", side_effect=PermissionError("denied")):
            for extra in ([], ["--backend", "codex"]):
                rc, _out, err = self._call_main_with_shims(["--pin-clis", self.fleet, *extra])
                self.assertEqual(rc, 2)
                self.assertIn("cannot inspect pin manifest", err)
        self._assert_pin_preserved(cur_pin, orig_bytes)

        orig_hash = cd._open_and_hash_trusted_ex

        def _fail_codex(fleet_root, backend, bin_path, **kw):
            if backend == "codex":
                return None, None, None, 2
            return orig_hash(fleet_root, backend, bin_path, **kw)

        with mock.patch.object(cd, "_open_and_hash_trusted_ex", side_effect=_fail_codex):
            rc, _out, err = self._call_main_with_shims(["--pin-clis", self.fleet, "--backend", "agy", "--backend", "codex"])
        self.assertEqual(rc, 2)
        self.assertIn("refusing untrusted or unhashable", err)
        self._assert_pin_preserved(cur_pin, orig_bytes)

        with mock.patch.object(cd.os, "replace", side_effect=OSError("boom")):
            rc, _out, err = self._call_main_with_shims(["--pin-clis", self.fleet, "--backend", "codex"])
        self.assertEqual(rc, 2)
        self.assertIn("failed to publish manifest", err)
        self._assert_pin_preserved(cur_pin, orig_bytes)

        self._make_shim("codex", "#!/bin/sh\n# diff-fail-codex\nexit 0\n")
        with mock.patch.object(cd, "_emit_pin_diff", side_effect=OSError("diff boom")):
            rc, _out, err = self._call_main_with_shims(["--pin-clis", self.fleet, "--backend", "codex"])
        self.assertEqual(rc, 2)
        self.assertIn("failed to emit pin diff", err)
        self._assert_pin_preserved(cur_pin, orig_bytes)

    def test_pin_clis_concurrent_selective_updates_serialized(self):
        digests, cur_pin, _exp_pin = self._prepare_three_shims()
        for name in ("agy", "codex"):
            self._make_shim(name, f"#!/bin/sh\n# v2-{name}\nexit 0\n")
        want_agy = _sha256_file(os.path.join(self.shim_root, "agy"))
        want_codex = _sha256_file(os.path.join(self.shim_root, "codex"))
        env = {**os.environ, "PATH": self.shim_root, "HOME": self.home}
        sync = [os.path.join(self.tmpd, n) for n in ("p1-loaded", "p2-started", "p1-written", "p2-order")]
        p1 = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", _CONC_PIN_DRIVER, PY_DIR, self.fleet, "agy", "p1", *sync],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        self.addCleanup(self._cleanup_proc, p1)
        p2 = subprocess.Popen(
            [sys.executable, "-I", "-B", "-c", _CONC_PIN_DRIVER, PY_DIR, self.fleet, "codex", "p2", *sync],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        self.addCleanup(self._cleanup_proc, p2)
        _o1, e1 = p1.communicate(timeout=10)
        _o2, e2 = p2.communicate(timeout=10)
        self.assertEqual(p1.returncode, 0, e1)
        self.assertEqual(p2.returncode, 0, e2)
        with open(sync[3], encoding="utf-8") as fh:
            self.assertEqual(fh.read().strip(), "after")
        final = cd._read_pin_manifest(cur_pin, require_complete=True)
        self.assertEqual(final, {"agy": want_agy, "codex": want_codex, "grok": digests["grok"]})
        self.assertEqual([n for n in os.listdir(os.path.join(self.fleet, "tools")) if n.startswith(".cli-sha256.")], [])


class SupervisionAndChainTests(_TempFleetTestCase):
    """Process-group supervision, ordering, signal restoration, and fallback chain tests."""

    def test_reap_process_group_escalates_to_sigkill(self):
        wake_r, wake_w = os.pipe()
        os.set_blocking(wake_r, False)
        os.set_blocking(wake_w, False)
        ready_file = os.path.join(self.tmpd, "term-ready")
        gc_file = os.path.join(self.tmpd, "gc-pid")
        child = subprocess.Popen(
            ["/bin/sh", "-c", "trap '' TERM; sleep 30 & echo $! > \"$2\"; printf ready > \"$1\"; wait", "--", ready_file, gc_file],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        try:
            self.assertTrue(_wait_for_paths((ready_file, gc_file)), "child never registered TERM trap")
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
                try:
                    child.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    pass
            os.close(wake_r)
            os.close(wake_w)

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

    def _install_wakeup_guard(self):
        sigs = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGCHLD)
        before = {s: signal.getsignal(s) for s in sigs}
        orig_r, orig_w = os.pipe()
        os.set_blocking(orig_r, False)
        os.set_blocking(orig_w, False)
        prev_wfd = signal.set_wakeup_fd(orig_w, warn_on_full_buffer=False)

        def _restore():
            for sig, handler in before.items():
                try:
                    signal.signal(sig, handler)
                except (OSError, ValueError):
                    pass
            try:
                signal.set_wakeup_fd(prev_wfd)
            except (OSError, ValueError):
                signal.set_wakeup_fd(-1)
            os.close(orig_r)
            os.close(orig_w)

        self.addCleanup(_restore)
        return sigs, before, orig_w

    def test_run_chain_restores_signal_handlers_on_mkdtemp_failure(self):
        sigs, before, orig_w = self._install_wakeup_guard()
        with mock.patch.object(tempfile, "mkdtemp", side_effect=OSError("disk full")):
            rc = cd._run_chain(self.fleet, "readonly", [("agy", "m1")], "probe")
        self.assertEqual(rc, 2)
        self.assertEqual({s: signal.getsignal(s) for s in sigs}, before)
        self.assertEqual(signal.set_wakeup_fd(orig_w, warn_on_full_buffer=False), orig_w)

    def test_run_chain_restores_signal_handlers_on_success(self):
        sigs, before, orig_w = self._install_wakeup_guard()
        agy = self._make_shim("agy", "#!/bin/sh\necho ok-sig\nexit 0\n")
        self._write_pin({"agy": _sha256_file(agy)})
        rc_ok, out_text, _err = self._run_chain_capture("readonly", [("agy", "m1")], self.tmpd, self.shim_root)
        self.assertEqual({s: signal.getsignal(s) for s in sigs}, before)
        self.assertEqual(signal.set_wakeup_fd(orig_w, warn_on_full_buffer=False), orig_w)
        self.assertEqual(rc_ok, 0)
        self.assertEqual(out_text.strip(), "ok-sig")

    def test_main_require_readonly_enforces_at_dispatch(self):
        err = _CaptureStream()
        with mock.patch.object(cd, "_run_chain", return_value=0) as m_run, \
             mock.patch.object(sys, "stderr", err):
            rc_deny = cd.main([REPO_ROOT, "--require-readonly", "vorenus", "probe"])
            self.assertEqual(rc_deny, 2)
            self.assertIn("refusing non-readonly role", err.text())
            m_run.assert_not_called()

            rc_allow = cd.main([REPO_ROOT, "--require-readonly", "mark", "probe"])
            self.assertEqual(rc_allow, 0)
            self.assertEqual(m_run.call_count, 1)
            self.assertEqual(m_run.call_args.args[1], "readonly")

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

    def test_run_chain_default_timeout_and_invalid_access_mode(self):
        clean_env = {k: v for k, v in os.environ.items() if k not in ("FLEET_CLI_ATTEMPT_TIMEOUT_SEC", "FLEET_CLI_HEARTBEAT_SEC")}
        with mock.patch.dict(os.environ, clean_env, clear=True):
            seen_timeouts = []
            with mock.patch.object(cd, "resolve_cli_bin", return_value=("/bin/true", 0)), \
                 mock.patch.object(cd, "verify_pin", return_value=True), \
                 mock.patch.object(cd, "_supervise_attempt", side_effect=lambda *a: (seen_timeouts.append(a[7]), 0)[1]):
                rc = cd._run_chain(self.tmpd, "readonly", [("agy", "m")], "hi")
            self.assertEqual(rc, 0)
            self.assertEqual(seen_timeouts, [600.0])

            msgs = []
            with mock.patch.object(cd, "resolve_cli_bin", return_value=("/bin/true", 0)), \
                 mock.patch.object(cd, "verify_pin", return_value=True), \
                 mock.patch.object(cd, "_write_stderr", lambda m, **kw: msgs.append(m)):
                rc = cd._run_chain(self.tmpd, "bad-mode", [("agy", "m")], "hi")
            self.assertEqual(rc, 2)
            self.assertTrue(any("invalid access_mode" in m for m in msgs), f"msgs={msgs!r}")

        with mock.patch.dict(os.environ, {"FLEET_CLI_ATTEMPT_TIMEOUT_SEC": "0"}):
            msgs = []
            with mock.patch.object(cd, "_write_stderr", lambda m, **kw: msgs.append(m)):
                rc = cd._run_chain(self.tmpd, "readonly", [("agy", "m")], "hi")
            self.assertEqual(rc, 2)
            self.assertTrue(any("invalid timeout setting" in m for m in msgs), f"msgs={msgs!r}")

    def test_supervision_poll_and_signal_ordering(self):
        events, polls = [], [(0, 0), (0, 0), (424242, 3 << 8)]
        wake_r, wake_w = os.pipe()
        self.addCleanup(os.close, wake_r)
        self.addCleanup(os.close, wake_w)
        clean_env = {k: v for k, v in os.environ.items() if k not in ("FLEET_CLI_ATTEMPT_TIMEOUT_SEC", "FLEET_CLI_HEARTBEAT_SEC")}
        saved_waitid = getattr(os, "waitid", None)
        with mock.patch.dict(os.environ, clean_env, clear=True), \
             mock.patch.object(cd.subprocess, "Popen", return_value=_MockChild()), \
             mock.patch.object(os, "waitpid", side_effect=lambda _p, _o: (item := polls.pop(0), events.append(("poll", item[0])), item)[2]), \
             mock.patch.object(cd, "_killpg_safe", side_effect=lambda pg, sig: (events.append(("sig", pg, sig)), True)[1]), \
             mock.patch.object(cd.select, "select", return_value=([], [], [])):
            if saved_waitid is not None:
                delattr(os, "waitid")
            try:
                rc = cd._supervise_attempt(["true"], io.BytesIO(), 1, 2, "m", None, 30.0, 600.0, wake_r, lambda: None)
            finally:
                if saved_waitid is not None:
                    setattr(os, "waitid", saved_waitid)
        self.assertEqual(rc, 3)
        self.assertEqual(
            events,
            [("poll", 0), ("poll", 0), ("poll", 424242), ("sig", 424242, signal.SIGTERM), ("sig", 424242, signal.SIGKILL)],
        )

    def test_waitpid_reap_does_not_signal_exited_child(self):
        sigs_reap, reap_seq = [], [(0, 0), (424242, 0)]
        with mock.patch.object(os, "waitpid", side_effect=lambda _p, _o: reap_seq.pop(0)), \
             mock.patch.object(cd, "_killpg_safe", side_effect=lambda pg, s: sigs_reap.append((pg, s)) or True):
            self.assertTrue(cd._waitpid_reap(_MockChild(), timeout=1.0))
        self.assertEqual(sigs_reap, [])

    def test_supervision_timeout_reap_failure_aborts_fallback(self):
        # Platform-independent: mocked _child_exited_nowait / _reap_process_group (#36).
        wake_r, wake_w = os.pipe()
        self.addCleanup(os.close, wake_r)
        self.addCleanup(os.close, wake_w)
        calls, msgs = [], []
        with mock.patch.object(cd.subprocess, "Popen", return_value=_MockChild()), \
             mock.patch.object(cd, "_child_exited_nowait", return_value="running"), \
             mock.patch.object(cd, "_reap_process_group", return_value=False), \
             mock.patch.object(cd, "_write_stderr", lambda m, **kw: msgs.append(m)):
            rc_to = cd._supervise_attempt(["true"], io.BytesIO(), 1, 2, "m", None, 30.0, 0.05, wake_r, lambda: None)
        self.assertEqual(rc_to, cd.SUPERVISION_ERROR_SENTINEL)
        snap = ("git", {"toplevel": "t", "head": "h", "head_ref": "r", "status": "s", "diff": "d", "staged": "st", "index_stage": "is", "tracked_modes": "tm", "untracked": ()})
        with mock.patch.object(cd, "resolve_cli_bin", return_value=("/bin/true", 0)), \
             mock.patch.object(cd, "verify_pin", return_value=True), \
             mock.patch.object(cd, "_snapshot_workspace", return_value=snap), \
             mock.patch.object(cd, "_supervise_attempt", side_effect=lambda *a: (calls.append(a[2]), cd.SUPERVISION_ERROR_SENTINEL)[1]), \
             mock.patch.object(cd, "_write_stderr", lambda m, **kw: msgs.append(m)):
            rc_chain = cd._run_chain(self.tmpd, "full", [("agy", "m1"), ("codex", "m2")], "hi")
        self.assertEqual(rc_chain, 1)
        self.assertEqual(calls, [1])
        self.assertTrue(any("supervision failure" in m for m in msgs), f"msgs={msgs!r}")

    def test_supervision_waitid_lost_and_eintr(self):
        if not (hasattr(os, "waitid") and hasattr(os, "WEXITED") and hasattr(os, "WNOWAIT")):
            self.skipTest("os.waitid unavailable on this platform")
        wake_r, wake_w = os.pipe()
        self.addCleanup(os.close, wake_r)
        self.addCleanup(os.close, wake_w)
        sigs_lost = []
        with mock.patch.object(cd.subprocess, "Popen", return_value=_MockChild()), \
             mock.patch.object(os, "waitid", side_effect=ChildProcessError), \
             mock.patch.object(cd, "_killpg_safe", side_effect=lambda pg, s: sigs_lost.append((pg, s)) or True):
            rc_lost = cd._supervise_attempt(["true"], io.BytesIO(), 1, 2, "m", None, 30.0, 600.0, wake_r, lambda: None)
        self.assertEqual(rc_lost, cd.SUPERVISION_ERROR_SENTINEL)
        self.assertEqual(sigs_lost, [])

        wid_calls = [0]

        def fake_wid_eintr(_idtype, pid, _opts):
            wid_calls[0] += 1
            if wid_calls[0] == 1:
                raise InterruptedError
            return types.SimpleNamespace(si_pid=pid)

        with mock.patch.object(cd.subprocess, "Popen", return_value=_MockChild()), \
             mock.patch.object(os, "waitid", side_effect=fake_wid_eintr), \
             mock.patch.object(os, "waitpid", return_value=(424242, 0)), \
             mock.patch.object(cd, "_killpg_safe", return_value=False):
            rc_eintr = cd._supervise_attempt(["true"], io.BytesIO(), 1, 2, "m", None, 30.0, 600.0, wake_r, lambda: None)
        self.assertEqual(rc_eintr, 0)
        self.assertGreaterEqual(wid_calls[0], 2)

    def test_supervise_attempt_linux_exec_fd_binding(self):
        wake_r, wake_w = os.pipe()
        self.addCleanup(os.close, wake_r)
        self.addCleanup(os.close, wake_w)
        seen_kwargs = {}
        closed = []
        msgs = []

        def _fake_popen(_cmd, **kwargs):
            seen_kwargs.update(kwargs)
            return _MockChild()

        with mock.patch.object(cd.sys, "platform", "linux"), \
             mock.patch.object(cd.os.path, "exists", side_effect=lambda p: p == "/proc/self/fd/77"), \
             mock.patch.object(cd.subprocess, "Popen", side_effect=_fake_popen), \
             mock.patch.object(cd, "_child_exited_nowait", return_value="exited"), \
             mock.patch.object(cd, "_reap_process_group", side_effect=lambda c, *_a, **_kw: (setattr(c, "returncode", 0), True)[1]), \
             mock.patch.object(cd.os, "close", side_effect=lambda fd: closed.append(fd)):
            rc = cd._supervise_attempt(["/bin/true"], io.BytesIO(), 1, 1, "m", None, 30.0, 60.0, wake_r, lambda: None, exec_fd=77)
        self.assertEqual(rc, 0)
        self.assertEqual(seen_kwargs.get("executable"), "/proc/self/fd/77")
        self.assertEqual(seen_kwargs.get("pass_fds"), (77,))
        self.assertEqual(closed, [77])

        closed.clear()
        with mock.patch.object(cd.sys, "platform", "linux"), \
             mock.patch.object(cd.os.path, "exists", return_value=False), \
             mock.patch.object(cd.subprocess, "Popen") as m_popen, \
             mock.patch.object(cd, "_write_stderr", lambda m, **kw: msgs.append(m)), \
             mock.patch.object(cd.os, "close", side_effect=lambda fd: closed.append(fd)):
            rc_miss = cd._supervise_attempt(["/bin/true"], io.BytesIO(), 1, 1, "m", None, 30.0, 60.0, wake_r, lambda: None, exec_fd=77)
        self.assertEqual(rc_miss, cd.SPAWN_ERROR_SENTINEL)
        m_popen.assert_not_called()
        self.assertEqual(closed, [77])
        self.assertTrue(any("refusing pathname fallback on Linux" in m for m in msgs), msgs)


class SnapshotTests(_TempFleetTestCase):
    """Workspace snapshot integrity and race detection tests (#34)."""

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

    def test_snapshot_workspace_rejects_submodule_flags_and_tracks_symlink(self):
        sub_repo = os.path.join(self.tmpd, "sub")
        _init_git_repo(sub_repo, self.home, self.tmpd)
        commit_sha = _git(sub_repo, self.home, self.tmpd, "rev-parse", "HEAD").stdout.strip()
        _git(sub_repo, self.home, self.tmpd, "update-index", "--add", "--cacheinfo", f"160000,{commit_sha},vendor")
        self.assertEqual(cd._snapshot_workspace(sub_repo), ("unsafe", "submodule-present"))

        flag_repo = os.path.join(self.tmpd, "flag-repo")
        _init_git_repo(flag_repo, self.home, self.tmpd)
        _git(flag_repo, self.home, self.tmpd, "update-index", "--assume-unchanged", "app.txt")
        self.assertEqual(cd._snapshot_workspace(flag_repo), ("unsafe", "hidden-index-flag"))

        sym_repo = os.path.join(self.tmpd, "sym-repo")
        _init_git_repo(sym_repo, self.home, self.tmpd)
        lnk = os.path.join(sym_repo, "lnk")
        os.symlink("target-a", lnk)
        s_a = cd._snapshot_workspace(sym_repo)
        os.unlink(lnk)
        os.symlink("target-b", lnk)
        s_b = cd._snapshot_workspace(sym_repo)
        self.assertIn("untracked", cd._snapshot_changes(s_a, s_b))

    def test_snapshot_workspace_rejects_nested_git_and_fifo(self):
        nested = os.path.join(self.tmpd, "nested")
        _init_git_repo(nested, self.home, self.tmpd)
        _init_git_repo(os.path.join(nested, "inner"), self.home, self.tmpd, commit=False)
        self.assertEqual(cd._snapshot_workspace(nested), ("unsafe", "untracked-special-file"))

        def _setup_nested_ptr(r):
            os.makedirs(os.path.join(r, "sub"))
            with open(os.path.join(r, "sub", ".git"), "w", encoding="utf-8") as fh:
                fh.write("gitdir: /tmp/x\n")

        real_run_git_bytes = cd._run_git_bytes
        for label, rel_bytes, setup, want in (
            ("nested_ptr", b"sub/.git\x00", _setup_nested_ptr, ("unsafe", "nested-git-repo")),
            ("fifo", b"pipe\x00", lambda r: os.mkfifo(os.path.join(r, "pipe")), ("unsafe", "untracked-special-file")),
        ):
            with self.subTest(case=label):
                repo = os.path.join(self.tmpd, f"special-{label}")
                _init_git_repo(repo, self.home, self.tmpd)
                setup(repo)
                rc_raw, raw = real_run_git_bytes(shutil.which("git"), ["ls-files", "--others", "-z"], repo, _clean_git_env(self.home, self.tmpd))
                self.assertEqual(rc_raw, 0)
                self.assertNotIn(rel_bytes[:-1], raw)
                with mock.patch.object(cd, "_run_git_bytes", side_effect=lambda gb, a, c, e, timeout=cd.GIT_SNAPSHOT_TIMEOUT_SEC, _rb=rel_bytes: (0, _rb) if a == ["ls-files", "--others", "-z"] else real_run_git_bytes(gb, a, c, e, timeout=timeout)):
                    self.assertEqual(cd._snapshot_workspace(repo), want)

    def test_snapshot_untracked_lstat_fstat_and_post_read_race(self):
        repo = os.path.join(self.tmpd, "race-repo")
        _init_git_repo(repo, self.home, self.tmpd)
        target = os.path.join(repo, "u.txt")
        with open(target, "w", encoding="utf-8") as fh:
            fh.write("data\n")
        real_lstat, real_fstat = os.lstat, os.fstat
        target_real, target_abs = os.path.realpath(target), os.path.abspath(target)

        def _fake_lstat_reg(p):
            if p in (target, target_abs, target_real) or os.path.basename(p) == "u.txt":
                return _ns_stat(0o644, stat.S_IFREG, st_ino=111, st_mtime_ns=10)
            return real_lstat(p)

        for label, fstats, want in (
            ("type_changed", [_ns_stat(0o644, stat.S_IFIFO, st_ino=111, st_mtime_ns=10)], ("unsafe", "untracked-type-changed")),
            ("inode_mismatch", [_ns_stat(0o644, stat.S_IFREG, st_ino=222, st_mtime_ns=10)], ("unsafe", "untracked-raced")),
            ("post_read_mtime_changed", [_ns_stat(0o644, stat.S_IFREG, st_ino=111, st_mtime_ns=10), _ns_stat(0o644, stat.S_IFREG, st_ino=111, st_mtime_ns=99)], ("unsafe", "untracked-raced")),
        ):
            with self.subTest(case=label):
                seq = list(fstats)
                with mock.patch.object(cd.os, "lstat", side_effect=_fake_lstat_reg), \
                     mock.patch.object(cd.os, "fstat", side_effect=lambda fd, _seq=seq: _seq.pop(0) if _seq else real_fstat(fd)):
                    self.assertEqual(cd._snapshot_workspace(repo), want)

    def test_snapshot_detects_conflict_stage_and_malformed_index(self):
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
            self.assertEqual(cd._snapshot_workspace("/repo"), ("unsafe", "unmerged-index"))

        def fake_malformed(git_bin, args, cwd, env, timeout=cd.GIT_SNAPSHOT_TIMEOUT_SEC):
            if args == ["ls-files", "-s", "-z"]:
                return 0, b"badrecord\x00"
            return fake_conflict(git_bin, args, cwd, env, timeout=timeout)

        with mock.patch.object(cd, "_run_git_bytes", side_effect=fake_malformed):
            self.assertEqual(cd._snapshot_workspace("/repo"), ("unsafe", "index-record-malformed"))

    def test_snapshot_detects_tracked_file_permission_change(self):
        repo = os.path.join(self.tmpd, "tracked-chmod-repo")
        os.makedirs(repo)
        env = _clean_git_env(self.tmpd, self.tmpd)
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


_REDACT_SINGLE_SAMPLES = (
    ("Authorization: Bearer eyJsecretToken999", "eyJsecretToken999"),
    ("Basic dXNlcjpzZWNyZXQ=", "dXNlcjpzZWNyZXQ="),
    ("err sk-ant-1234567890abcdef", "sk-ant-1234567890abcdef"),
    ("tok ghp_abcdef1234567890", "ghp_abcdef1234567890"),
    ("aws AKIA1234567890ABCDEF", "AKIA1234567890ABCDEF"),
    ("gcp AIza1234567890abcdefGHIJ", "AIza1234567890abcdefGHIJ"),
    ("oa ya29.abcdef1234567890", "ya29.abcdef1234567890"),
)

_REDACT_MULTILINE_CASES = (
    ("lf", b'api_key="L1_SEC\nL2_SEC\nL3_TAIL"\n'),
    ("cr", b'api_key="L1_SEC\rL3_TAIL"\n'),
    ("vt", b'api_key="L1_SEC\x0bL3_TAIL"\n'),
    ("unclosed", b'api_key="L1_SEC\nL3_TAIL\n'),
    ("unclosed_spaces", b'api_key="L1_SEC\n  \n  L3_TAIL"\n'),
    ("esc_nl_ml", b'api_key="L1_SEC\\nL2_SEC\nL3_TAIL"\n'),
)

_REDACT_PAYLOAD_CASES = (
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
)

_REDACT_OVERSIZED_CASES = (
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
)


class RedactionAndPolicyTests(_TempFleetTestCase):
    """Secret redaction, robust linear-time scaling (#26), and policy cross-table tests."""

    def test_redact_secrets_basic_and_formatting(self):
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b"")), "<empty>")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b"  \n\t\n")), "<empty>")
        for raw, secret in _REDACT_SINGLE_SAMPLES:
            red = cd._redact_secrets(raw)
            self.assertNotIn(secret, red, f"leaked {secret!r} in {red!r}")
            self.assertIn("[REDACTED]", red)
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b"\x1b[31merror\x07line\x1b[0m\n")), "error line")
        tail = cd._tail_summary_fd(io.BytesIO((b"x" * 260) + b"\n"))
        self.assertEqual(len(tail), 200)
        self.assertTrue(tail.endswith("..."))

    def test_tail_summary_multiline_quotes(self):
        for name, payload in _REDACT_MULTILINE_CASES:
            out = cd._tail_summary_fd(io.BytesIO(payload))
            for tok in ("L1_SEC", "L2_SEC", "L3_TAIL"):
                self.assertNotIn(tok, out, f"{name}: leaked {tok!r} in {out!r}")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'api_key="unfinished\npassword="EXAMPLE_TAIL"\n')), "password=[REDACTED]")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'api_key="unfinished\nLEAK_PREFIX" password="EXAMPLE_TAIL"\n')), "[REDACTED]")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'api_key="head\r\n[warn] password="SECOND_HEAD\nPRIVATE_TAIL"')), "[REDACTED]")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'api_key="head\ntoken=abc PRIVATE_TAIL"')), "[REDACTED]")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'api_key="head\npassword="EXAMPLE_TAIL"\nPRIVATE_TAIL"')), "[REDACTED]")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'api_key="head token=abc\\" more\nPRIVATE_TAIL"')), "[REDACTED]")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'api_key="head token=abc\\" more\n' + b'mid_line_0123456789\n' * 4000 + b'PRIVATE_TAIL"')), "[REDACTED]")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'api_key="a" password="unclosed\nPRIVATE_TAIL"')), "[REDACTED]")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'api_key="head token=abc\\" more" ok\nnext line\n')), "next line")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'password="PRIVATE_HEAD token=\'abc"\n')), "password=[REDACTED]")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'password="PRIVATE_HEAD token=\'abc" ok\n')), "password=[REDACTED] ok")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'password="PRIVATE_HEAD token=\'abc" ok\nsafe final line\n')), "safe final line")
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(b'api_key="head authorization: bearer abc\\" more\nPRIVATE_TAIL"\n')), "[REDACTED]")
        r3_1_nested = cd._tail_summary_fd(io.BytesIO(b'api_key="L1_SECRET\ntoken=inner_part\nL3_SECRET_TAIL"\n'))
        for tok in ("L1_SECRET", "inner_part", "L3_SECRET_TAIL"):
            self.assertNotIn(tok, r3_1_nested)
        r3_1_bs = cd._tail_summary_fd(io.BytesIO(b'api_key="L1_SEC\\\nL3_TAIL"\n'))
        self.assertNotIn("L1_SEC", r3_1_bs)
        self.assertNotIn("L3_TAIL", r3_1_bs)
        r2_4_80k_ml = cd._tail_summary_fd(io.BytesIO(b'api_key="L1_SEC\n' + b'L2_CHUNK_0123456789\n' * 4000 + b'L3_TAIL\n'))
        self.assertNotIn("L1_SEC", r2_4_80k_ml)
        self.assertNotIn("L3_TAIL", r2_4_80k_ml)

    def test_tail_summary_secret_patterns_matrix(self):
        for payload, want, leaks in _REDACT_PAYLOAD_CASES:
            red = cd._tail_summary_fd(io.BytesIO(payload))
            self.assertEqual(red, want, f"payload={payload!r}")
            for leak in leaks:
                self.assertNotIn(leak, red, f"payload={payload!r} leaked {leak!r}")

    def test_tail_summary_oversized_fail_closed(self):
        over_1mb = b"safe\n" * (cd.MAX_TAIL_SCAN_BYTES // 4 + 10)
        self.assertEqual(cd._tail_summary_fd(io.BytesIO(over_1mb)), "<redacted-oversized-output>")
        for ov_payload in _REDACT_OVERSIZED_CASES:
            self.assertEqual(cd._tail_summary_fd(io.BytesIO(ov_payload)), "<redacted-oversized-line>", f"ov={ov_payload[-30:]!r}")

    def test_calibrate_batch_median_rejects_under_calibrated_workload(self):
        with mock.patch.object(sys.modules[__name__], "_BENCH_MAX_BATCH", 2), \
             mock.patch.object(sys.modules[__name__], "_BENCH_MIN_BASE_SEC", 1.0):
            with self.assertRaisesRegex(AssertionError, "benchmark calibration hit _BENCH_MAX_BATCH=2"):
                _calibrate_batch_median(lambda: None, lambda: None)

    def test_redact_secrets_budget_and_scaling(self):
        s_base, s_large = "token=x " * _BENCH_TOKEN_BASE_REPS, "token=x " * _BENCH_TOKEN_LARGE_REPS
        k_tok, med_base, med_large, r_base, r_large = _calibrate_batch_median(
            lambda: cd._redact_secrets(s_base),
            lambda: cd._redact_secrets(s_large),
        )
        self.assertEqual(r_base, "token=[REDACTED] " * _BENCH_TOKEN_BASE_REPS)
        self.assertEqual(r_large, "token=[REDACTED] " * _BENCH_TOKEN_LARGE_REPS)
        self.assertLess(med_large / k_tok, _BENCH_BUDGET_SEC, f"token large took {med_large / k_tok:.4f}s")
        self.assertLess(med_large, med_base * _BENCH_MAX_4X_RATIO, f"non-linear token scaling: base={med_base:.4f}s large={med_large:.4f}s (k={k_tok})")

        med_basic, r_basic = _median_sec(lambda: cd._redact_secrets("basic " + ("a" * _BENCH_BASIC_LEN)))
        self.assertEqual(r_basic, "basic [REDACTED]")
        self.assertLess(med_basic, _BENCH_BUDGET_SEC, f"long basic took {med_basic:.4f}s")

        for label, unit in (("alpha", b"A"), ("sep", b"://"), ("scheme_sep", b"a://")):
            buf_base = _exact_pattern_bytes(unit, _BENCH_TAIL_BASE_BYTES)
            buf_large = _exact_pattern_bytes(unit, _BENCH_TAIL_LARGE_BYTES)
            k_tail, m_base, m_large, out_base, out_large = _calibrate_batch_median(
                lambda b=buf_base: cd._tail_summary_fd(io.BytesIO(b)),
                lambda b=buf_large: cd._tail_summary_fd(io.BytesIO(b)),
            )
            want = _exact_pattern_bytes(unit, 200).decode("ascii")[:197] + "..."
            self.assertEqual(out_base, want, label)
            self.assertEqual(out_large, want, label)
            self.assertLess(m_large / k_tail, _BENCH_BUDGET_SEC, f"64 KiB {label} took {m_large / k_tail:.4f}s")
            self.assertLess(m_large, m_base * _BENCH_MAX_4X_RATIO, f"non-linear {label} scaling: base={m_base:.4f}s large={m_large:.4f}s (k={k_tail})")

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
        for bad_routes in (
            base_routes + "ghost|readonly|agy:m\n",
            base_routes + "reviewer|readonly|agy:m\n",
            "mark|full|agy:gemini-test\nvorenus|full|agy:gemini-test\n",
            "mark|readonly|agy:gemini-test\n",
        ):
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
