"""Unified external-CLI resolver, pin verifier, flag builder, and supervisor.

Replaces cli_resolve.py, cli_verify_pin.py, cli_supervise.py, and duplicate
backend flag logic (C05, C06, C09, F06, F07, F13, F14, F15, F18, F25, F28).

Modes and exit codes:
  --list-backends
      Print sorted canonical backend names (one per line); exit 0 / 2.
  --dump-manifest <pin_path>
      Validate a complete, trusted manifest and print sorted "<backend> <sha256>"
      rows; exit 0 / 2.
  --check-pin <pin_path> <expected_path>
      Compare two complete, trusted manifests and emit unified diff on mismatch;
      exit 0 (match), 1 (missing/stale), 2 (invalid/untrusted/inspection error).
  --pin-clis <fleet_root> [--check | --force-replace | --backend NAME [--backend NAME]...]
      Manage <fleet_root>/tools/cli-sha256:
        --check         Read-only, unlocked comparison of live installed CLIs
                        against manifest (0 ok / 1 missing or stale / 2 invalid
                        or error / 127 CLI missing).
        (default)       Under directory flock on tools/, refresh all backends
                        (0/2/127; refuses invalid existing manifest unless
                        --force-replace is passed and refuses directory targets).
        --force-replace Under directory flock on tools/, rewrite all backends
                        even if existing manifest is invalid (still refuses
                        directory destinations).
        --backend NAME  Under directory flock on tools/, selectively refresh
                        named backend(s) from a complete, trusted existing
                        manifest without hashing unselected CLIs.
  --resolve <fleet_root> <backend>
      Print trusted physical path for <backend>; exit 0 / 2 (usage error) /
      126 (untrusted) / 127 (missing).
  --hash-pin <fleet_root> <backend>
      Resolve, open once with O_NOFOLLOW|O_NONBLOCK, validate trust chain and
      fstat, and print "<backend> <sha256>"; exit 0 / 126 / 127 / 2 (read error).
  <fleet_root> [--require-readonly] <role> [prompt words...]
      Validate cross-table policy (contract + routes) and prompt, supervise every
      route (single or multi-attempt) with anonymous fds, snapshot clean workspace
      before final pin check, and emit redacted failure tail summaries.
      Exit 0 (ok), 1 (post-launch/output/supervision error), 2 (policy/pin/
      untrusted-binary/usage error), 124 (timeout), 127 (missing CLI),
      128+sig (signal), or last rc.
"""
import base64
import difflib
import fcntl
import grp
import hashlib
import json
import math
import os
import re
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time

_PY_DIR = os.path.dirname(os.path.realpath(__file__))
if _PY_DIR not in sys.path:
    sys.path.insert(0, _PY_DIR)

from policy import (  # noqa: E402
    VALID_BACKENDS,
    PolicyError,
    load_fleet_policy,
)

MAX_PROMPT_BYTES = 16384
DEFAULT_STDIN_TIMEOUT_SEC = 2.0
DEFAULT_HEARTBEAT_SEC = 30.0
DEFAULT_ATTEMPT_TIMEOUT_SEC = 600.0
GIT_SNAPSHOT_TIMEOUT_SEC = 10.0
MAX_UNTRACKED_HASH_BYTES = 50 * 1024 * 1024
MAX_TAIL_SCAN_BYTES = 1024 * 1024
MAX_PIN_MANIFEST_BYTES = 65536
PIN_MANIFEST_READ_CHUNK_BYTES = 8192
READONLY_DENY_RULES = ["write_file(*)", "edit_file(*)", "command(*)"]
GROK_READONLY_TOOLS = "read_file,grep,list_dir"
_UNSET = object()
# Approved macOS physical installation roots where Homebrew/macOS legitimately
# sets 0775 group-writable permissions for the privileged `admin` group (#5).
MACOS_ADMIN_WRITABLE_DIR_ROOTS = (
    "/opt/homebrew",
    "/usr/local",
    "/Applications",
)

# ADR 0019: agy Orchestrator models take planner/executor effort via --settings.
MODEL_SETTINGS = {
    "gemini-pro-orchestrator-neon": {
        "orchestrator": {
            "planner": "Gemini Neon (XHigh)",
            "executor": "Gemini Helium (XHigh)",
        }
    }
}

SPAWN_ERROR_SENTINEL = -1
SUPERVISION_ERROR_SENTINEL = -2
TIMEOUT_RC = 124
PERMANENT_EXIT_CODES = frozenset({2, 126, 127})
ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
SECRET_KEY_ALT = (
    r"aws[_-]?secret[_-]?access[_-]?key|aws[_-]?secret[_-]?key|"
    r"secret[_-]?access[_-]?key|secret[_-]?key|"
    r"api[_-]?key|access[_-]?token|auth[_-]?token|client[_-]?secret|"
    r"refresh[_-]?token|private[_-]?key|set-cookie|cookie|"
    r"authorization|token|secret|password|passwd"
)
# Case-sensitive uppercase initial allows camelCase compound keys (dbPassword,
# githubToken, myApiKey, proxyAuthorization, mySecret) without matching nocookie/notoken (R2-B2-F05).
SECRET_KEY_CAMEL_ALT = (
    r"A(?i:ws[_-]?secret[_-]?access[_-]?key)|A(?i:ws[_-]?secret[_-]?key)|"
    r"S(?i:ecret[_-]?access[_-]?key)|S(?i:ecret[_-]?key)|"
    r"A(?i:pi[_-]?key)|A(?i:ccess[_-]?token)|A(?i:uth[_-]?token)|C(?i:lient[_-]?secret)|"
    r"R(?i:efresh[_-]?token)|P(?i:rivate[_-]?key)|S(?i:et-cookie)|C(?i:ookie)|"
    r"A(?i:uthorization)|T(?i:oken)|S(?i:ecret)|P(?i:assword)|P(?i:asswd)"
)
_SECRET_KEY_MATCH = (
    r"(?:(?<![A-Za-z0-9])(?i:" + SECRET_KEY_ALT + r")"
    r"|(?<![A-Za-z0-9])[A-Za-z0-9]{1,32}(?<=[a-z0-9])(?:" + SECRET_KEY_CAMEL_ALT + r")"
    r"|(?<![A-Za-z0-9])(?!NO(?:COOKIE|TOKEN)(?![A-Za-z0-9]))[A-Z0-9]{1,32}"
    r"(?:PASSWORD|PASSWD|TOKEN|SECRET|APIKEY|AUTHORIZATION|COOKIE))"
)
SECRET_KEY_PREFIX_RE = re.compile(
    r"(?:\\?[\"'])?" + _SECRET_KEY_MATCH + r"(?:\\?[\"'])?[ \t]*[:=][ \t]*"
)
SECRET_TRIGGER_RE = re.compile(
    r"(?P<assign>(?:\\?[\"'])?" + _SECRET_KEY_MATCH + r"(?:\\?[\"'])?[ \t]*[:=][ \t]*)"
    r"|"
    r"(?P<bearer>(?i:(?<![A-Za-z0-9_.-])bearer(?=[ \t]|$)[ \t]*))"
    r"|"
    r"(?P<basic>(?i:(?<![A-Za-z0-9_.-])basic(?=[ \t]|$)[ \t]*))"
)
_COOKIE_ASSIGN_RE = re.compile(
    r"(?i)^(?:\\?[\"'])?(?:set-)?cookie(?:\\?[\"'])?[ \t]*[:=][ \t]*$"
)
CLEAN_BARE_TOKEN_RE = re.compile(r"[A-Za-z0-9._~+/=-]+")
AUTH_SCHEME_RE = re.compile(r"(?i)(?:bearer|basic|digest|token)(?=[ \t]|$)")
YAML_TAG_ANCHOR_RE = re.compile(r"(?:&[^\s#]+|![^\s#]*)[ \t]*")
YAML_BLOCK_SCALAR_RE = re.compile(r"[|>](?:[+-][1-9]?|[1-9][+-]?)?[ \t]*(?:#.*)?$")
PENDING_COMMENT_RE = re.compile(r"#.*$")
_JSON_NEXT_KEY_RE = re.compile(r'"(?:\\.|[^"\\])*"[ \t]*:')
SECRET_PATTERNS = (
    re.compile(
        r"\b(?:sk-ant-[A-Za-z0-9_-]{8,}|sk-[A-Za-z0-9_-]{8,}|github_pat_[A-Za-z0-9_]{10,}|"
        r"gh[pousr]_[A-Za-z0-9]{8,}|(?:AKIA|ASIA)[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{8,}|"
        r"AIza[0-9A-Za-z_-]{16,}|ya29\.[0-9A-Za-z._-]{10,})"
    ),
)
_URL_SCHEME_CHAR_SET = frozenset("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+.-")
_URL_AUTH_DELIMS = frozenset(" \t\r\n/?#\"<>[]")
SECRET_FULL_LINE_RE = re.compile(
    r"^[ \t]*([\"']?" + _SECRET_KEY_MATCH + r"[\"']?[ \t]*[:=][ \t]*)"
    r"(?:\"(?:\\.|[^\"\\\n\r\x0b\x0c])*\"|'(?:\\.|[^'\\\n\r\x0b\x0c])*')[ \t]*$"
)
GIT_ALLOWED_ENV_KEYS = ("PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "USER", "LOGNAME")


def _cf(value):
    return value.casefold() if sys.platform == "darwin" else value


def _write_stderr(text, nonblocking=False):
    data = text.encode("utf-8", errors="replace")
    if not nonblocking:
        try:
            sys.stderr.buffer.write(data)
            sys.stderr.buffer.flush()
        except OSError:
            pass
        return
    try:
        fd = sys.stderr.fileno()
        view = memoryview(data)
        written = 0
        deadline = time.monotonic() + 0.05
        while written < len(view):
            rem = deadline - time.monotonic()
            if rem <= 0:
                break
            _, ready, _ = select.select([], [fd], [], rem)
            if not ready:
                break
            n = os.write(fd, view[written:])
            if n <= 0:
                break
            written += n
    except (OSError, ValueError):
        pass


def _dev_ino(path):
    try:
        st = os.stat(path)
    except OSError:
        return None
    return (st.st_dev, st.st_ino)


def _forbidden_roots(fleet_root):
    raw_roots = [
        fleet_root,
        "/tmp",
        "/private/tmp",
        "/var/tmp",
        "/private/var/tmp",
    ]
    roots = []
    root_ids = set()
    for r in raw_roots:
        if not r:
            continue
        for cand in (r, os.path.realpath(r)):
            if cand not in roots:
                roots.append(cand)
            ident = _dev_ino(cand)
            if ident is not None:
                root_ids.add(ident)
    return roots, root_ids


def is_under_forbidden(path, fleet_root):
    """Check both casefolded lexical prefixes and APFS ancestor inodes (F14)."""
    roots, root_ids = _forbidden_roots(fleet_root)
    for cand in (path, os.path.realpath(path)):
        cand_cf = _cf(cand)
        for root in roots:
            root_cf = _cf(root).rstrip(os.sep)
            if cand_cf == root_cf or cand_cf.startswith(root_cf + os.sep):
                return True
        cur = cand
        while True:
            if os.path.lexists(cur):
                break
            parent = os.path.dirname(cur)
            if parent == cur:
                break
            cur = parent
        while True:
            ident = _dev_ino(cur)
            if ident is not None and ident in root_ids:
                return True
            parent = os.path.dirname(cur)
            if parent == cur:
                break
            cur = parent
    return False


def _macos_admin_gid():
    if sys.platform != "darwin":
        return None
    try:
        return grp.getgrnam("admin").gr_gid
    except KeyError:
        return None


def _make_admin_gid_resolver():
    cache = []

    def _resolve():
        if not cache:
            cache.append(_macos_admin_gid())
        return cache[0]

    return _resolve


def _is_approved_macos_admin_dir(path):
    if not path or sys.platform != "darwin":
        return False
    norm = os.path.normpath(path)
    for root in MACOS_ADMIN_WRITABLE_DIR_ROOTS:
        if norm == root or norm.startswith(root + os.sep):
            return True
    return False


def _mode_trusted(st, uid, dir_path=None, allow_macos_admin_dir=True, admin_gid=_UNSET):
    if st.st_mode & stat.S_IWOTH:
        return False
    if st.st_uid not in (uid, 0):
        return False
    if st.st_mode & stat.S_IWGRP:
        if not stat.S_ISDIR(st.st_mode):
            return st.st_uid == 0 and st.st_gid == 0
        if st.st_gid == 0:
            return st.st_uid == 0
        if not allow_macos_admin_dir or not _is_approved_macos_admin_dir(dir_path):
            return False
        if callable(admin_gid):
            resolved_gid = admin_gid()
        elif admin_gid is _UNSET:
            resolved_gid = _macos_admin_gid()
        else:
            resolved_gid = admin_gid
        return resolved_gid is not None and st.st_gid == resolved_gid
    return True


def _stat_trusted_file(st, uid):
    if not stat.S_ISREG(st.st_mode):
        return False
    return _mode_trusted(st, uid)


def chain_trusted(real, uid, allow_macos_admin_dir=True, admin_gid=_UNSET):
    """Validate file plus every ancestor all the way to '/'."""
    try:
        st = os.stat(real)
    except OSError:
        return False
    if not _stat_trusted_file(st, uid):
        return False
    gid_resolver = _make_admin_gid_resolver() if admin_gid is _UNSET else admin_gid
    current = os.path.dirname(real)
    for _ in range(64):
        try:
            dst = os.stat(current)
        except OSError:
            return False
        if not stat.S_ISDIR(dst.st_mode):
            return False
        if not _mode_trusted(
            dst,
            uid,
            dir_path=current,
            allow_macos_admin_dir=allow_macos_admin_dir,
            admin_gid=gid_resolver,
        ):
            return False
        parent = os.path.dirname(current)
        if parent == current:
            return True
        current = parent
    return False


def resolve_cli_bin(fleet_root, name, raw_path=None, home=None, admin_gid=_UNSET, verify_chain=True):
    """Resolve vendor CLI to a trusted physical path. Returns (path, rc)."""
    if name not in VALID_BACKENDS:
        _write_stderr(f"agent-cli: unknown backend {name}\n")
        return None, 126
    if raw_path is None:
        raw_path = os.environ.get("PATH", "")
    if home is None:
        home = os.environ.get("HOME", "")

    search_dirs = []
    for entry in raw_path.split(os.pathsep):
        if entry and os.path.isabs(entry):
            search_dirs.append(entry)
    for std_dir in (
        "/opt/homebrew/bin",
        "/usr/local/bin",
        os.path.join(home, ".local", "bin") if home else "",
        "/usr/bin",
        "/bin",
    ):
        if std_dir and os.path.isabs(std_dir) and std_dir not in search_dirs:
            search_dirs.append(std_dir)

    uid = os.getuid()
    for directory in search_dirs:
        candidate = os.path.join(directory, name)
        if not os.path.exists(candidate) and not os.path.islink(candidate):
            continue
        if not os.access(candidate, os.X_OK):
            continue
        abs_cand = os.path.abspath(candidate)
        real = os.path.realpath(candidate)
        if is_under_forbidden(abs_cand, fleet_root) or is_under_forbidden(real, fleet_root):
            _write_stderr(
                f"agent-cli: refusing untrusted executable path for {name}: {abs_cand} -> {real}\n"
            )
            return None, 126
        if verify_chain and not chain_trusted(real, uid, admin_gid=admin_gid):
            _write_stderr(
                f"agent-cli: refusing untrusted executable path for {name}: {real}\n"
            )
            return None, 126
        return real, 0
    return None, 127


def _open_and_hash_trusted_ex(fleet_root, backend, bin_path, admin_gid=_UNSET, keep_fd=False):
    """Validate ancestry and hash from one O_NOFOLLOW|O_NONBLOCK descriptor.

    Returns (real, digest, fd_or_none, err_rc). On Linux, callers passing keep_fd=True
    receive the verified descriptor for fail-closed /proc/self/fd execution binding
    (no pathname fallback) and must close it. On macOS (no fexecve(2), and relocating
    signed Mach-O executables/bundles can disrupt @rpath/loader-relative dependencies
    without providing fexecve(2) semantics), pathname-based Popen retains
    an accepted narrow post-verification residual window, minimized by verifying
    immediately before Popen and scoping admin-writable directory exceptions to
    MACOS_ADMIN_WRITABLE_DIR_ROOTS (#5, #6, #11).
    """
    fleet_real = os.path.realpath(fleet_root)
    uid = os.getuid()
    try:
        real = os.path.realpath(bin_path)
    except OSError:
        _write_stderr(f"agent-cli: refusing untrusted executable path for {backend}: {bin_path}\n")
        return None, None, None, 126
    if is_under_forbidden(real, fleet_real) or not chain_trusted(real, uid, admin_gid=admin_gid):
        _write_stderr(f"agent-cli: refusing untrusted executable path for {backend}: {real}\n")
        return None, None, None, 126
    open_flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(real, open_flags)
    except OSError as exc:
        _write_stderr(f"agent-cli: refusing untrusted executable path for {backend}: {real} ({exc})\n")
        return None, None, None, 126
    transferred = False
    try:
        st = os.fstat(fd)
        if not _stat_trusted_file(st, uid):
            _write_stderr(f"agent-cli: refusing untrusted executable file for {backend}: {real}\n")
            return None, None, None, 126
        digest = hashlib.sha256()
        while True:
            chunk = os.read(fd, 1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
        if keep_fd:
            transferred = True
            return real, digest.hexdigest(), fd, 0
        return real, digest.hexdigest(), None, 0
    except OSError as exc:
        _write_stderr(f"agent-cli: failed to read executable {real} ({exc})\n")
        return None, None, None, 2
    finally:
        if not transferred:
            os.close(fd)


def _open_and_hash_trusted(fleet_root, backend, bin_path):
    """Backward-compatible wrapper returning (real, digest) or None."""
    real, digest, _fd, err_rc = _open_and_hash_trusted_ex(fleet_root, backend, bin_path)
    if err_rc != 0:
        return None
    return real, digest


def _read_pin_manifest(pin_path, require_complete=False):
    """Open tools/cli-sha256 with O_NOFOLLOW|O_NONBLOCK and validate trust and syntax.

    Completeness policy (#11): maintenance commands (--dump-manifest, --check-pin,
    --pin-clis) pass require_complete=True so every backend in VALID_BACKENDS must
    be present. Runtime verify_pin passes require_complete=False and fails closed
    when the requested backend row is absent.
    """
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(pin_path, flags)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        uid = os.getuid()
        if not _stat_trusted_file(st, uid) or st.st_nlink != 1:
            return None
        chunks = []
        total = 0
        while total <= MAX_PIN_MANIFEST_BYTES:
            try:
                chunk = os.read(fd, PIN_MANIFEST_READ_CHUNK_BYTES)
            except BlockingIOError:
                return None
            if not chunk:
                break
            total += len(chunk)
            chunks.append(chunk)
        if total > MAX_PIN_MANIFEST_BYTES:
            return None
    except OSError:
        return None
    finally:
        os.close(fd)

    try:
        text = b"".join(chunks).decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        return None

    pins = {}
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) != 2:
            return None
        backend, digest = parts[0], parts[1].lower()
        if backend not in VALID_BACKENDS or backend in pins:
            return None
        if len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
            return None
        pins[backend] = digest
    if require_complete and set(pins.keys()) != set(VALID_BACKENDS):
        return None
    return pins


def _verify_pin_for_exec(fleet_root, backend, bin_path, admin_gid=_UNSET, keep_fd=False):
    """Verify binary against tools/cli-sha256; optionally retain verified fd for exec."""
    pin_path = os.path.join(fleet_root, "tools", "cli-sha256")
    fleet_real = os.path.realpath(fleet_root)

    pins = _read_pin_manifest(pin_path, require_complete=False)
    if pins is None:
        _write_stderr(f"agent-cli: cannot read or validate pin file {pin_path}\n")
        return False, None
    expected = pins.get(backend)
    if expected is None:
        _write_stderr(f"agent-cli: no sha256 pin for {backend} in {pin_path}\n")
        return False, None

    real, actual, fd, err_rc = _open_and_hash_trusted_ex(
        fleet_real, backend, bin_path, admin_gid=admin_gid, keep_fd=keep_fd
    )
    if err_rc != 0:
        return False, None
    if actual != expected:
        if fd is not None:
            os.close(fd)
        _write_stderr(
            f"agent-cli: sha256 mismatch for {real}: expected {expected} actual {actual}\n"
            "If the CLI was upgraded deliberately, verify publisher provenance first, then re-pin only this backend:\n"
            f"  bash {fleet_real}/tools/pin-clis.sh --backend {backend}\n"
            f"  bash {fleet_real}/tools/pin-clis.sh --check\n"
        )
        return False, None
    return True, fd


def verify_pin(fleet_root, backend, bin_path):
    """Verify binary against tools/cli-sha256 from a single O_NOFOLLOW descriptor (F09, F14)."""
    ok, _fd = _verify_pin_for_exec(fleet_root, backend, bin_path, keep_fd=False)
    return ok


_DEFAULT_VERIFY_PIN = verify_pin


def _parse_bounded_float_env(name, default, lo, hi):
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        val = float(raw)
    except ValueError:
        return default
    if not math.isfinite(val) or val < lo or val > hi:
        return default
    return val


def _parse_strict_float_env(name, default, lo, hi):
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        val = float(raw)
    except ValueError:
        raise ValueError(f"{name}={raw!r} (expected finite number in [{lo}, {hi}])")
    if not math.isfinite(val) or val < lo or val > hi:
        raise ValueError(f"{name}={raw!r} (expected finite number in [{lo}, {hi}])")
    return val


def read_bounded_stdin():
    """Read UTF-8 prompt from stdin with monotonic timeout and 16384-byte cap (F28)."""
    deadline_sec = _parse_bounded_float_env(
        "FLEET_CLI_STDIN_TIMEOUT_SEC", DEFAULT_STDIN_TIMEOUT_SEC, 0.1, 30.0
    )
    buf = bytearray()
    start = time.monotonic()
    try:
        fd = sys.stdin.fileno()
        os.fstat(fd)
    except (OSError, ValueError):
        return None, "io"

    while len(buf) <= MAX_PROMPT_BYTES:
        remaining = deadline_sec - (time.monotonic() - start)
        if remaining <= 0:
            return None, "io"
        try:
            ready, _, _ = select.select([fd], [], [], remaining)
        except InterruptedError:
            continue
        except (OSError, ValueError):
            return None, "io"
        if not ready:
            return None, "io"
        try:
            chunk = os.read(fd, (MAX_PROMPT_BYTES + 1) - len(buf))
        except BlockingIOError:
            continue
        except InterruptedError:
            continue
        except OSError:
            return None, "io"
        if not chunk:
            break
        buf.extend(chunk)

    if len(buf) > MAX_PROMPT_BYTES:
        return None, "too-long"
    if b"\x00" in buf:
        return None, "io"
    try:
        text = buf.decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        return None, "io"
    text = text.rstrip("\r\n")
    if not text.strip():
        return None, "empty"
    return text, None


def validate_prompt(prompt):
    """Validate prompt UTF-8 byte cap and disallow option/slash/blank shapes (F28)."""
    try:
        encoded = prompt.encode("utf-8", errors="strict")
    except UnicodeEncodeError:
        _write_stderr("agent-cli: prompt is not valid UTF-8\n")
        return False
    if len(encoded) > MAX_PROMPT_BYTES:
        _write_stderr(f"agent-cli: prompt exceeds {MAX_PROMPT_BYTES} bytes\n")
        return False
    if not prompt.strip():
        _write_stderr("agent-cli: empty prompt\n")
        return False
    trimmed = prompt.lstrip()
    if trimmed.startswith("-") or trimmed.startswith("/"):
        _write_stderr("agent-cli: option, slash-command, or blank prompt refused\n")
        return False
    return True


def build_backend_cmd(backend, cli_bin, model, access_mode, prompt):
    """Single source of truth for role/access_mode-scoped CLI flags (F06, F18)."""
    if backend == "agy":
        settings_obj = {}
        if model in MODEL_SETTINGS:
            settings_obj = json.loads(json.dumps(MODEL_SETTINGS[model]))
        if access_mode == "readonly":
            settings_obj["permissions"] = {"deny": list(READONLY_DENY_RULES)}
            return [
                cli_bin,
                "--sandbox",
                "--disable-slash-commands",
                "--model",
                model,
                "--settings",
                json.dumps(settings_obj, separators=(",", ":")),
                f"--print={prompt}",
            ]
        elif access_mode == "full":
            cmd = [
                cli_bin,
                "--dangerously-skip-permissions",
                "--disable-slash-commands",
                "--model",
                model,
            ]
            if settings_obj:
                cmd.extend(["--settings", json.dumps(settings_obj, separators=(",", ":"))])
            cmd.append(f"--print={prompt}")
            return cmd
        return None

    if backend == "codex":
        if access_mode == "readonly":
            sandbox_args = ["-s", "read-only"]
        elif access_mode == "full":
            sandbox_args = ["--dangerously-bypass-approvals-and-sandbox"]
        else:
            return None
        return [
            cli_bin,
            "exec",
            "--ignore-user-config",
            *sandbox_args,
            "-m",
            model,
            "-c",
            "model_reasoning_effort=xhigh",
            "-",
        ]

    if backend == "grok":
        if access_mode == "readonly":
            return [
                cli_bin,
                "--sandbox",
                "read-only",
                "--tools",
                GROK_READONLY_TOOLS,
                "--model",
                model,
                "-p",
                prompt,
            ]
        elif access_mode == "full":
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

    return None


def _clean_git_env():
    env = {}
    for k in GIT_ALLOWED_ENV_KEYS:
        if k in os.environ:
            env[k] = os.environ[k]
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = os.devnull
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_OPTIONAL_LOCKS"] = "0"
    return env


def _trusted_git_bin():
    uid = os.getuid()
    for cand in ("/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"):
        if not os.path.isfile(cand) or not os.access(cand, os.X_OK):
            continue
        try:
            real = os.path.realpath(cand)
            st = os.stat(real)
        except OSError:
            continue
        if stat.S_ISREG(st.st_mode) and chain_trusted(real, uid, allow_macos_admin_dir=False):
            return real
    return None


def _git_cmd_prefix(git_bin):
    return [
        git_bin,
        "-c", "core.fsmonitor=false",
        "-c", "core.untrackedCache=false",
        "-c", "core.hooksPath=/dev/null",
        "-c", "core.sshCommand=false",
        "-c", "core.autocrlf=false",
        "-c", "diff.external=",
        "-c", "diff.textconv=",
        "-c", "core.pager=cat",
    ]


def _run_git_bytes(git_bin, args, cwd, env, timeout=GIT_SNAPSHOT_TIMEOUT_SEC):
    try:
        r = subprocess.run(
            _git_cmd_prefix(git_bin) + args,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=timeout,
        )
        return r.returncode, r.stdout
    except (OSError, subprocess.TimeoutExpired):
        return None, b""


def _hash_git_stream(git_bin, args, cwd, env, timeout=GIT_SNAPSHOT_TIMEOUT_SEC):
    """Stream git command stdout directly into SHA-256 without buffering full diffs."""
    try:
        proc = subprocess.Popen(
            _git_cmd_prefix(git_bin) + args,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
    except OSError:
        return None

    digest = hashlib.sha256()
    timed_out = [False]

    def _on_timeout():
        timed_out[0] = True
        try:
            proc.kill()
        except OSError:
            pass

    timer = threading.Timer(timeout, _on_timeout)
    timer.start()
    try:
        assert proc.stdout is not None
        while True:
            chunk = proc.stdout.read(65536)
            if not chunk:
                break
            digest.update(chunk)
        rc = proc.wait()
    except OSError:
        try:
            proc.kill()
            proc.wait()
        except OSError:
            pass
        return None
    finally:
        timer.cancel()
        if proc.stdout is not None:
            proc.stdout.close()

    if timed_out[0] or rc != 0:
        return None
    return digest.hexdigest()


def _snapshot_workspace(cwd):
    """Capture hardened workspace fingerprint before/after mutating attempt (F07)."""
    git_bin = _trusted_git_bin()
    if not git_bin:
        return ("nongit", "git-unavailable")
    env = _clean_git_env()

    rc, top_out = _run_git_bytes(git_bin, ["rev-parse", "--show-toplevel"], cwd, env)
    if rc is None or rc != 0 or not top_out:
        return ("nongit", "not-git")
    toplevel = os.fsdecode(top_out[:-1] if top_out.endswith(b"\n") else top_out)
    if not toplevel:
        return ("nongit", "empty-toplevel")

    # Distinguish true unborn HEAD, detached HEAD, symbolic branch, and repo errors.
    hrc, head_out = _run_git_bytes(git_bin, ["rev-parse", "--verify", "-q", "HEAD"], toplevel, env)
    sym_rc, sym_out = _run_git_bytes(git_bin, ["symbolic-ref", "-q", "HEAD"], toplevel, env)
    if hrc == 0:
        head = os.fsdecode(head_out[:-1] if head_out.endswith(b"\n") else head_out)
        if sym_rc == 0:
            head_ref = os.fsdecode(sym_out[:-1] if sym_out.endswith(b"\n") else sym_out)
        elif sym_rc == 1:
            head_ref = "DETACHED"
        else:
            return ("unsafe", "head-error")
    elif hrc == 1:
        if sym_rc != 0:
            return ("unsafe", "head-error")
        head = "UNBORN"
        head_ref = os.fsdecode(sym_out[:-1] if sym_out.endswith(b"\n") else sym_out)
    else:
        return ("unsafe", "head-error")

    # Reject submodules/gitlinks, malformed records, conflict stages (R2-B2-F09),
    # and index flags (assume-unchanged / skip-worktree) that can hide mutations.
    src, ls_stage = _run_git_bytes(git_bin, ["ls-files", "-s", "-z"], toplevel, env)
    if src is None or src != 0:
        return ("unsafe", "index-error")
    index_stage_hash = hashlib.sha256(ls_stage).hexdigest()
    tracked_paths = set()
    for entry in ls_stage.split(b"\x00"):
        if not entry:
            continue
        meta, tab, raw_rel = entry.partition(b"\t")
        if not tab or not raw_rel:
            return ("unsafe", "index-record-malformed")
        meta_parts = meta.split(b" ")
        if len(meta_parts) != 3:
            return ("unsafe", "index-record-malformed")
        mode_b, _oid_b, stage_b = meta_parts
        if mode_b == b"160000":
            return ("unsafe", "submodule-present")
        if stage_b != b"0":
            return ("unsafe", "unmerged-index")
        tracked_paths.add(raw_rel)

    tracked_modes_h = hashlib.sha256()
    for raw_rel in sorted(tracked_paths):
        rel = os.fsdecode(raw_rel)
        full = os.path.join(toplevel, rel)
        try:
            lst = os.lstat(full)
        except FileNotFoundError:
            tracked_modes_h.update(raw_rel + b"\x00missing\n")
            continue
        except OSError:
            return ("unsafe", "tracked-lstat-error")
        if stat.S_ISLNK(lst.st_mode):
            tag = b"symlink"
        elif stat.S_ISREG(lst.st_mode):
            tag = b"reg"
        else:
            tag = b"other"
        tracked_modes_h.update(
            raw_rel + b"\x00" + tag + b"\x00" + oct(stat.S_IMODE(lst.st_mode)).encode("ascii") + b"\n"
        )

    vrc, ls_flags = _run_git_bytes(git_bin, ["ls-files", "-v", "-z"], toplevel, env)
    if vrc is None or vrc != 0:
        return ("unsafe", "index-flag-error")
    for entry in ls_flags.split(b"\x00"):
        if not entry:
            continue
        flag_char = entry[:1]
        if flag_char in b"abcdefghijklmnopqrstuvwxyzS":
            return ("unsafe", "hidden-index-flag")

    status_hash = _hash_git_stream(git_bin, ["status", "--porcelain=v1", "--ignored=matching", "-z"], toplevel, env)
    diff_wt = _hash_git_stream(git_bin, ["diff", "--no-ext-diff", "--no-textconv", "--binary"], toplevel, env)
    diff_idx = _hash_git_stream(git_bin, ["diff", "--cached", "--no-ext-diff", "--no-textconv", "--binary"], toplevel, env)
    urc, untracked_out = _run_git_bytes(git_bin, ["ls-files", "--others", "-z"], toplevel, env)
    if status_hash is None or diff_wt is None or diff_idx is None or urc is None or urc != 0:
        return ("unsafe", "git-command-error")

    untracked_sigs = []
    hashed_bytes = 0
    for raw_rel in sorted(p for p in untracked_out.split(b"\x00") if p):
        rel = os.fsdecode(raw_rel)
        if rel == ".git" or rel.endswith("/.git") or "/.git/" in rel:
            return ("unsafe", "nested-git-repo")
        full = os.path.join(toplevel, rel)
        try:
            lst = os.lstat(full)
        except OSError:
            return ("unsafe", "untracked-lstat-error")
        mode = stat.S_IMODE(lst.st_mode)
        if stat.S_ISLNK(lst.st_mode):
            try:
                lnk = os.readlink(full)
            except OSError:
                return ("unsafe", "untracked-readlink-error")
            untracked_sigs.append((rel, "symlink", mode, lst.st_mtime_ns, lnk))
        elif stat.S_ISREG(lst.st_mode):
            if hashed_bytes + lst.st_size > MAX_UNTRACKED_HASH_BYTES:
                return ("unsafe", "untracked-budget-exceeded")
            try:
                fd = os.open(full, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
            except OSError:
                return ("unsafe", "untracked-open-error")
            try:
                st1 = os.fstat(fd)
                if not stat.S_ISREG(st1.st_mode):
                    return ("unsafe", "untracked-type-changed")
                if st1.st_dev != lst.st_dev or st1.st_ino != lst.st_ino:
                    return ("unsafe", "untracked-raced")
                if hashed_bytes + st1.st_size > MAX_UNTRACKED_HASH_BYTES:
                    return ("unsafe", "untracked-budget-exceeded")
                h = hashlib.sha256()
                file_bytes = 0
                while True:
                    chunk = os.read(fd, 65536)
                    if not chunk:
                        break
                    file_bytes += len(chunk)
                    if hashed_bytes + file_bytes > MAX_UNTRACKED_HASH_BYTES:
                        return ("unsafe", "untracked-budget-exceeded")
                    h.update(chunk)
                st2 = os.fstat(fd)
                if (
                    st1.st_dev != st2.st_dev
                    or st1.st_ino != st2.st_ino
                    or st1.st_size != st2.st_size
                    or st1.st_mtime_ns != st2.st_mtime_ns
                    or st1.st_mode != st2.st_mode
                ):
                    return ("unsafe", "untracked-raced")
                digest_val = h.hexdigest()
                hashed_bytes += file_bytes
                untracked_sigs.append((rel, "reg", stat.S_IMODE(st2.st_mode), st2.st_size, st2.st_mtime_ns, digest_val))
            except OSError:
                return ("unsafe", "untracked-read-error")
            finally:
                os.close(fd)
        else:
            return ("unsafe", "untracked-special-file")

    return (
        "git",
        {
            "toplevel": toplevel,
            "head": head,
            "head_ref": head_ref,
            "status": status_hash,
            "diff": diff_wt,
            "staged": diff_idx,
            "index_stage": index_stage_hash,
            "tracked_modes": tracked_modes_h.hexdigest(),
            "untracked": tuple(untracked_sigs),
        },
    )


def _snapshot_changes(before, after):
    if before[0] != "git" or after[0] != "git":
        return ["repo-state"]
    b, a = before[1], after[1]
    return [
        k for k in (
            "toplevel", "head", "head_ref", "status", "diff", "staged",
            "index_stage", "tracked_modes", "untracked",
        )
        if b[k] != a[k]
    ]


def _drain_pipe(fd):
    while True:
        try:
            chunk = os.read(fd, 1024)
            if not chunk:
                break
        except (BlockingIOError, OSError):
            break


def _killpg_safe(pgid, sig):
    try:
        os.killpg(pgid, sig)
        return True
    except (ProcessLookupError, PermissionError, OSError):
        return False


def _decode_wait_status(child, status):
    if os.WIFSIGNALED(status):
        child.returncode = -os.WTERMSIG(status)
        return True
    if os.WIFEXITED(status):
        child.returncode = os.WEXITSTATUS(status)
        return True
    return False


def _poll_child_nowait(child):
    """Pure non-blocking waitpid poll with zero signal side effects (R2-B2-F06/F08)."""
    if child.returncode is not None:
        return "exited"
    while True:
        try:
            pid, status = os.waitpid(child.pid, os.WNOHANG)
        except InterruptedError:
            continue
        except (ChildProcessError, OSError):
            return "lost"
        if pid == 0:
            return "running"
        if pid == child.pid:
            return "exited" if _decode_wait_status(child, status) else "lost"
        return "lost"


def _child_exited_nowait(pid):
    while True:
        try:
            res = os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT | os.WNOHANG)
            return "exited" if (res is not None and res.si_pid == pid) else "running"
        except InterruptedError:
            continue
        except (ChildProcessError, OSError):
            return "lost"


def _waitpid_reap(child, timeout=1.0, final_timeout=2.0):
    """Bounded reap via os.waitpid; never sends SIGKILL while timeout remains (R2-B2-F06/F08)."""
    if child.returncode is not None:
        return True
    deadline = time.monotonic() + max(0.0, timeout)
    while True:
        state = _poll_child_nowait(child)
        if state == "exited":
            return True
        if state == "lost":
            return False
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(0.01, remaining))
    _killpg_safe(child.pid, signal.SIGKILL)
    final_deadline = time.monotonic() + max(0.05, final_timeout)
    while True:
        state = _poll_child_nowait(child)
        if state == "exited":
            return True
        if state == "lost":
            return False
        remaining = final_deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(0.01, remaining))


def _reap_process_group(child, wake_r, grace_sec=1.0, force_term=True):
    """Terminate the child's process group safely and reap leader (F13/B2-M4/R2-B2-F06..F08).

    Returns True only when a genuine child exit status was observed.
    Never signals a numeric PGID after losing child ownership.
    """
    if child is None:
        return False
    if child.returncode is not None:
        return True
    pgid = child.pid
    if force_term:
        _killpg_safe(pgid, signal.SIGTERM)

    has_waitid = hasattr(os, "waitid") and hasattr(os, "WEXITED") and hasattr(os, "WNOWAIT")
    deadline = time.monotonic() + grace_sec

    if has_waitid:
        state = "running"
        try:
            while True:
                state = _child_exited_nowait(child.pid)
                if state in ("exited", "lost"):
                    break
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
                try:
                    ready, _, _ = select.select([wake_r], [], [], min(remaining, 0.05))
                    if ready:
                        _drain_pipe(wake_r)
                except InterruptedError:
                    pass
        except OSError:
            state = "lost"
        if state == "lost":
            return False
        if state != "exited":
            _killpg_safe(pgid, signal.SIGKILL)
        elif _killpg_safe(pgid, 0):
            _killpg_safe(pgid, signal.SIGTERM)
            settle_deadline = time.monotonic() + 0.1
            while time.monotonic() < settle_deadline:
                if not _killpg_safe(pgid, 0):
                    break
                time.sleep(0.01)
            _killpg_safe(pgid, signal.SIGKILL)
        return _waitpid_reap(child, timeout=1.0)

    # Non-waitid fallback: observe via non-blocking poll without premature signals.
    try:
        while True:
            state = _poll_child_nowait(child)
            if state == "exited":
                _killpg_safe(pgid, signal.SIGTERM)
                time.sleep(0.05)
                _killpg_safe(pgid, signal.SIGKILL)
                return True
            if state == "lost":
                return False
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            try:
                ready, _, _ = select.select([wake_r], [], [], min(max(0.01, remaining), 0.05))
                if ready:
                    _drain_pipe(wake_r)
            except InterruptedError:
                pass
    except OSError:
        return False
    _killpg_safe(pgid, signal.SIGKILL)
    return _waitpid_reap(child, timeout=1.0)


def _copy_fd_to_stdout(out_f):
    """Copy anonymous buffered output fd to stdout. Returns False on failure (F13)."""
    if out_f is None or out_f.closed:
        _write_stderr("agent-cli: missing attempt output descriptor\n", nonblocking=True)
        return False
    try:
        out_f.seek(0)
        while True:
            chunk = out_f.read(65536)
            if not chunk:
                break
            sys.stdout.buffer.write(chunk)
        sys.stdout.buffer.flush()
        return True
    except BrokenPipeError:
        return True
    except OSError as exc:
        _write_stderr(f"agent-cli: failed to write response to stdout ({exc})\n", nonblocking=True)
        return False


def _is_quoted_value_boundary(cleaned, j, n):
    if j >= n or cleaned[j] in " \t,;":
        return True
    if cleaned[j] == "}":
        k = j
        while k < n and cleaned[k] == "}":
            k += 1
        return k >= n or cleaned[k] in " \t,;"
    return False


def _next_field_is_secret_assign(cleaned, j, n):
    while j < n and cleaned[j] in " \t":
        j += 1
    if j >= n:
        return True
    return SECRET_KEY_PREFIX_RE.match(cleaned, j) is not None


def _is_bare_value_boundary(cleaned, j, n, brace_depth=0, in_quote=None):
    if j >= n:
        return True
    if cleaned[j] in " \t":
        # Unquoted values may contain spaces. Treat space as the end of a bare
        # token only when the next field is another secret assignment or EOL.
        return _next_field_is_secret_assign(cleaned, j, n)
    if brace_depth > 0 and in_quote is None:
        if cleaned[j] == ",":
            k = j + 1
            while k < n and cleaned[k] in " \t":
                k += 1
            return _JSON_NEXT_KEY_RE.match(cleaned, k) is not None
        if cleaned[j] == "}":
            k = j
            remaining = brace_depth
            while k < n and remaining > 0 and cleaned[k] == "}":
                k += 1
                remaining -= 1
            while k < n and cleaned[k] in " \t":
                k += 1
            if k >= n or cleaned[k] in ",]}[{":
                return True
            return _next_field_is_secret_assign(cleaned, k, n)
    return False


def _redact_url_userinfo(text):
    """Linear-time URL userinfo redaction (RFC 3986 sub-delims, token-only, IPv6, R2-B2-F01)."""
    if "://" not in text:
        return text
    out = []
    emit = 0
    search_pos = 0
    n = len(text)
    while True:
        sep = text.find("://", search_pos)
        if sep == -1:
            break
        s = sep
        limit = max(0, sep - 64)
        while s > limit and text[s - 1] in _URL_SCHEME_CHAR_SET:
            s -= 1
        scheme_ok = s < sep and text[s].isalpha() and (s == 0 or text[s - 1] not in _URL_SCHEME_CHAR_SET)
        if not scheme_ok:
            search_pos = sep + 3
            continue
        auth_start = sep + 3
        auth_end = auth_start
        while auth_end < n and text[auth_end] not in _URL_AUTH_DELIMS:
            auth_end += 1
        authority = text[auth_start:auth_end]
        at_rel = authority.rfind("@")
        has_host = at_rel >= 0 and (
            at_rel + 1 < len(authority) or (auth_end < n and text[auth_end] == "[")
        )
        if has_host:
            userinfo = authority[:at_rel]
            colon_rel = userinfo.find(":")
            if colon_rel >= 0:
                user_part = userinfo[:colon_rel]
                out.append(text[emit:auth_start])
                out.append(user_part)
                out.append(":[REDACTED]")
                emit = auth_start + at_rel
            elif userinfo:
                out.append(text[emit:auth_start])
                out.append("[REDACTED]")
                emit = auth_start + at_rel
        search_pos = max(auth_end, sep + 3)
    if emit == 0:
        return text
    out.append(text[emit:])
    return "".join(out)


def _is_plausible_basic_token(raw_tok):
    tok = raw_tok.rstrip("}")
    if not tok:
        return False
    if ":" in tok and not tok.endswith(":"):
        return True
    head_m = CLEAN_BARE_TOKEN_RE.match(tok)
    head = head_m.group(0) if head_m else tok
    if len(head) >= 24:
        return True
    if (
        any(ch in "0123456789+/=_-" for ch in head)
        or sum(1 for ch in head if "A" <= ch <= "Z") >= 2
        or any("A" <= ch <= "Z" for ch in head[1:])
    ):
        return True
    if len(head) >= 3 and len(head) % 4 in (0, 2, 3):
        padded = head + ("=" * (-len(head) % 4))
        try:
            dec = base64.b64decode(padded, validate=True)
        except Exception:
            return False
        return b":" in dec and all(0x20 <= b <= 0x7E for b in dec)
    return False


def _scan_clean_dquote(cleaned, vstart, n):
    j = vstart + 1
    while j < n:
        ch = cleaned[j]
        if ch == "\\":
            if j + 1 >= n:
                return n, False
            j += 2
            continue
        if ch == '"':
            end = j + 1
            if _is_quoted_value_boundary(cleaned, end, n):
                return end, True
            return n, False
        j += 1
    return n, False


def _scan_clean_squote(cleaned, vstart, n):
    if cleaned[vstart : vstart + 2] == "''":
        end = vstart + 2
        if _is_quoted_value_boundary(cleaned, end, n):
            return end, True
        return n, False
    j = vstart + 1
    while j < n:
        ch = cleaned[j]
        if ch == "\\":
            return n, False
        if ch == "'":
            if j + 1 < n and cleaned[j + 1] == "'":
                return n, False
            end = j + 1
            if _is_quoted_value_boundary(cleaned, end, n):
                return end, True
            return n, False
        j += 1
    return n, False


def _scan_clean_escaped_quote(cleaned, vstart, n):
    q = cleaned[vstart + 1]
    j = vstart + 2
    while j < n:
        ch = cleaned[j]
        if ch == "\\":
            bs = 0
            while j + bs < n and cleaned[j + bs] == "\\":
                bs += 1
            if j + bs == n:
                return n, False
            if cleaned[j + bs] == q:
                if bs == 1 and _is_quoted_value_boundary(cleaned, j + 2, n):
                    return j + 2, True
                return n, False
            j += bs + 1
            continue
        if ch == q:
            return n, False
        j += 1
    return n, False


def _cookie_tail_needs_latch(tail, check_inner=True):
    """Return True if a Cookie/Set-Cookie line may continue onto the next line (R2-B2-F02)."""
    stripped = tail.strip()
    if not stripped or PENDING_COMMENT_RE.match(stripped) or YAML_BLOCK_SCALAR_RE.match(stripped):
        return True
    trimmed_end = tail.rstrip(" \t")
    if trimmed_end.endswith(("\\", ";", ",", "=", ":")):
        return True
    # Check quote balance (including escaped \" and \' forms).
    in_q = None
    esc = False
    i = 0
    tn = len(tail)
    while i < tn:
        ch = tail[i]
        if in_q is None:
            if ch == "\\" and i + 1 < tn and tail[i + 1] in ('"', "'"):
                in_q = "\\" + tail[i + 1]
                i += 2
                continue
            if ch == "\\":
                if i + 1 >= tn:
                    return True
                i += 2
                continue
            if ch in ('"', "'"):
                in_q = ch
            i += 1
        elif len(in_q) == 2:
            if ch == "\\" and i + 1 < tn and tail[i + 1] == in_q[1]:
                in_q = None
                i += 2
                continue
            if ch == "\\":
                if i + 1 >= tn:
                    return True
                i += 2
                continue
            i += 1
        else:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == in_q:
                in_q = None
            i += 1
    if in_q is not None or esc:
        return True
    if check_inner and SECRET_TRIGGER_RE.search(tail) is not None:
        return _redact_line_with_state(tail, _allow_cookie_recurse=False)[1]
    return False


def _redact_line_with_state(text, _allow_cookie_recurse=True):
    cleaned = _redact_url_userinfo(ANSI_ESCAPE_RE.sub("", text))
    out = []
    pos = 0
    n = len(cleaned)
    latch = False
    brace_depth = 0
    in_quote = None
    q_esc = False
    scan_idx = 0

    def _advance_braces(target_idx):
        nonlocal brace_depth, in_quote, q_esc, scan_idx
        while scan_idx < target_idx:
            ch = cleaned[scan_idx]
            scan_idx += 1
            if in_quote is not None:
                if len(in_quote) == 2:
                    if q_esc:
                        q_esc = False
                    elif ch == "\\" and scan_idx < n and cleaned[scan_idx] == in_quote[1]:
                        in_quote = None
                        scan_idx += 1
                    elif ch == "\\":
                        q_esc = True
                else:
                    if q_esc:
                        q_esc = False
                    elif ch == "\\":
                        q_esc = True
                    elif ch == in_quote:
                        in_quote = None
            else:
                if ch == "\\" and scan_idx < n and cleaned[scan_idx] in ('"', "'"):
                    in_quote = "\\" + cleaned[scan_idx]
                    scan_idx += 1
                elif ch in ('"', "'"):
                    in_quote = ch
                elif ch == "{":
                    brace_depth += 1
                elif ch == "}" and brace_depth > 0:
                    brace_depth -= 1

    while pos < n:
        m = SECRET_TRIGGER_RE.search(cleaned, pos)
        if m is None:
            break
        _advance_braces(m.start())
        is_assign = m.group("assign") is not None
        if is_assign and in_quote is None:
            raw_assign = m.group("assign")
            # If a quote opens the match without a closing quote before ':'/'='
            # (e.g. {"msg":"password=abc}, secret_tail"}), it opened a surrounding
            # string rather than quoting a JSON key (R2-B2-F04).
            key_body = re.split(r"[ \t]*[:=]", raw_assign, maxsplit=1)[0]
            for q_open in ('\\"', "\\'", '"', "'"):
                if key_body.startswith(q_open) and (
                    len(key_body) == len(q_open) or not key_body.endswith(q_open)
                ):
                    _advance_braces(m.start() + len(q_open))
                    break
        vstart = m.end()

        if is_assign and _COOKIE_ASSIGN_RE.match(m.group("assign")):
            # Cookie / Set-Cookie headers/assignments carry multiple pairs; redact full line
            # and keep continuation state for multiline/pending values (B2-H2, R2-B2-F02).
            out.append(cleaned[pos : m.end()])
            out.append("[REDACTED]")
            latch = _cookie_tail_needs_latch(cleaned[vstart:], check_inner=_allow_cookie_recurse)
            pos = n
            break

        if m.group("basic") is not None:
            if (
                vstart < n
                and not PENDING_COMMENT_RE.match(cleaned, vstart)
                and cleaned[vstart] not in ('"', "'")
                and cleaned[vstart : vstart + 2] not in ('\\"', "\\'")
                and SECRET_KEY_PREFIX_RE.match(cleaned, vstart) is None
                and AUTH_SCHEME_RE.match(cleaned, vstart) is None
            ):
                tok_end = vstart
                while tok_end < n and cleaned[tok_end] not in " \t":
                    tok_end += 1
                if not _is_plausible_basic_token(cleaned[vstart:tok_end]):
                    out.append(cleaned[pos : m.end()])
                    pos = m.end()
                    continue

        out.append(cleaned[pos : m.end()])

        pending_abort = False
        while vstart < n:
            km2 = SECRET_KEY_PREFIX_RE.match(cleaned, vstart)
            if km2 is not None:
                if not is_assign:
                    out.append(cleaned[vstart : km2.end()])
                    is_assign = True
                vstart = km2.end()
                continue
            sm = AUTH_SCHEME_RE.match(cleaned, vstart)
            if sm is not None:
                after_scheme = sm.end()
                while after_scheme < n and cleaned[after_scheme] in " \t":
                    after_scheme += 1
                if after_scheme >= n or PENDING_COMMENT_RE.match(cleaned, after_scheme):
                    out.append("[REDACTED]")
                    latch = True
                    pos = n
                    pending_abort = True
                    break
                vstart = after_scheme
                continue
            if is_assign:
                tm = YAML_TAG_ANCHOR_RE.match(cleaned, vstart)
                if tm is not None:
                    vstart = tm.end()
                    continue
            break
        if pending_abort:
            break

        if (
            vstart >= n
            or PENDING_COMMENT_RE.match(cleaned, vstart)
            or YAML_BLOCK_SCALAR_RE.match(cleaned, vstart)
        ):
            out.append("[REDACTED]")
            latch = True
            pos = n
            break

        if cleaned[vstart] == '"':
            end, ok = _scan_clean_dquote(cleaned, vstart, n)
            out.append("[REDACTED]")
            if not ok:
                latch = True
                pos = n
                break
            pos = end
            continue

        if cleaned[vstart] == "'":
            end, ok = _scan_clean_squote(cleaned, vstart, n)
            out.append("[REDACTED]")
            if not ok:
                latch = True
                pos = n
                break
            pos = end
            continue

        if cleaned[vstart : vstart + 2] in ('\\"', "\\'"):
            end, ok = _scan_clean_escaped_quote(cleaned, vstart, n)
            out.append("[REDACTED]")
            if not ok:
                latch = True
                pos = n
                break
            pos = end
            continue

        if cleaned[vstart] == "}" and _is_bare_value_boundary(
            cleaned, vstart, n, brace_depth=brace_depth, in_quote=in_quote
        ):
            out.append("[REDACTED]")
            pos = vstart
            continue

        bm = CLEAN_BARE_TOKEN_RE.match(cleaned, vstart)
        if bm is not None and _is_bare_value_boundary(
            cleaned, bm.end(), n, brace_depth=brace_depth, in_quote=in_quote
        ):
            out.append("[REDACTED]")
            pos = bm.end()
            continue

        out.append("[REDACTED]")
        latch = True
        pos = n
        break

    if pos < n:
        out.append(cleaned[pos:])
    result = "".join(out)
    for pat in SECRET_PATTERNS:
        if pat.groups >= 1:
            result = pat.sub(r"\1[REDACTED]", result)
        else:
            result = pat.sub("[REDACTED]", result)
    return result, latch


def _redact_secrets(text):
    return _redact_line_with_state(text)[0]


def _tail_summary_fd(out_f):
    """Extract redacted, sanitized last non-empty line (max 200 chars) from buffered stdout.

    Note: backend stderr is inherited directly for live progress/heartbeats and is not
    passed through this redactor (B2-M6).
    """
    if out_f is None or out_f.closed:
        return "<empty>"
    try:
        out_f.seek(0, os.SEEK_END)
        size = out_f.tell()
        if size <= 0:
            return "<empty>"
        if size > MAX_TAIL_SCAN_BYTES:
            return "<redacted-oversized-output>"
        out_f.seek(0)
        data = out_f.read(MAX_TAIL_SCAN_BYTES + 1)
    except OSError:
        return "<unreadable>"
    if len(data) > MAX_TAIL_SCAN_BYTES:
        return "<redacted-oversized-output>"
    raw_lines = re.split(rb"\r\n|\r|\n|\x0b|\x0c", data)
    redact_rest = False
    last_non_empty = ""
    for raw_line in raw_lines:
        if len(raw_line) > 65536:
            # Fail closed immediately on any oversized line so NUL/NBSP/ZWSP/malformed UTF-8
            # or split markers can never expose subsequent lines (B2-H3, R2-B2-F03).
            return "<redacted-oversized-line>"
        line = ANSI_ESCAPE_RE.sub("", raw_line.decode("utf-8", errors="replace"))
        if not line.strip():
            continue
        if redact_rest:
            # Monotonic fail-closed latch: never clear redaction state or emit unredacted suffixes.
            fm = SECRET_FULL_LINE_RE.match(line)
            last_non_empty = (fm.group(1) + "[REDACTED]") if fm else "[REDACTED]"
            continue
        cleaned, opened_unclosed = _redact_line_with_state(line)
        if opened_unclosed:
            redact_rest = True
        if cleaned.strip():
            last_non_empty = cleaned
    if not last_non_empty:
        return "<empty>"
    last = "".join(ch if ord(ch) >= 32 and ord(ch) != 127 else " " for ch in last_non_empty).strip()
    if len(last) > 200:
        last = last[:197] + "..."
    return last or "<empty>"


def _exit_status(rc):
    return rc if rc >= 0 else 128 + (-rc)


def _supervise_attempt(
    cmd,
    out_f,
    attempt,
    total,
    model,
    in_f,
    heartbeat_sec,
    attempt_timeout_sec,
    wake_r,
    get_cancel_sig,
    exec_fd=None,
):
    if get_cancel_sig() is not None:
        if exec_fd is not None:
            os.close(exec_fd)
        return None
    if total == 1:
        _write_stderr(f"agent-cli: model={model} started\n", nonblocking=True)
    else:
        _write_stderr(f"agent-cli: attempt {attempt}/{total} model={model} started\n", nonblocking=True)
    if get_cancel_sig() is not None:
        if exec_fd is not None:
            os.close(exec_fd)
        return None

    started = time.monotonic()
    next_hb = started + heartbeat_sec
    timeout_at = (started + attempt_timeout_sec) if attempt_timeout_sec > 0 else None

    popen_kwargs = {
        "stdin": in_f if in_f is not None else subprocess.DEVNULL,
        "stdout": out_f,
        # Backend stderr is inherited directly so live progress/heartbeats stay visible (B2-M6).
        "stderr": None,
        "close_fds": True,
        "start_new_session": True,
    }
    try:
        if exec_fd is not None and sys.platform.startswith("linux"):
            proc_fd = f"/proc/self/fd/{exec_fd}"
            if not os.path.exists(proc_fd):
                _write_stderr(
                    f"agent-cli: refusing pathname fallback on Linux; missing verified descriptor path {proc_fd}\n",
                    nonblocking=True,
                )
                return SPAWN_ERROR_SENTINEL
            popen_kwargs["executable"] = proc_fd
            popen_kwargs["pass_fds"] = (exec_fd,)
        child = subprocess.Popen(cmd, **popen_kwargs)
    except OSError as exc:
        _write_stderr(f"agent-cli: failed to execute backend ({exc})\n", nonblocking=True)
        return SPAWN_ERROR_SENTINEL
    finally:
        if exec_fd is not None:
            try:
                os.close(exec_fd)
            except OSError:
                pass

    has_waitid = hasattr(os, "waitid") and hasattr(os, "WEXITED") and hasattr(os, "WNOWAIT")
    reaped = False
    try:
        while True:
            if get_cancel_sig() is not None:
                _reap_process_group(child, wake_r, force_term=True)
                reaped = True
                return None

            now = time.monotonic()
            if has_waitid:
                state = _child_exited_nowait(child.pid)
                if state == "lost":
                    reaped = True
                    return SUPERVISION_ERROR_SENTINEL
                if state == "exited":
                    reaped_ok = _reap_process_group(child, wake_r, force_term=True)
                    reaped = True
                    if not reaped_ok or child.returncode is None:
                        return SUPERVISION_ERROR_SENTINEL
                    return _exit_status(child.returncode)
            else:
                state = _poll_child_nowait(child)
                if state == "lost":
                    reaped = True
                    return SUPERVISION_ERROR_SENTINEL
                if state == "exited":
                    _killpg_safe(child.pid, signal.SIGTERM)
                    time.sleep(0.05)
                    _killpg_safe(child.pid, signal.SIGKILL)
                    reaped = True
                    if child.returncode is None:
                        return SUPERVISION_ERROR_SENTINEL
                    return _exit_status(child.returncode)

            if timeout_at is not None and now >= timeout_at:
                _write_stderr(
                    f"agent-cli: attempt {attempt}/{total} model={model} timed out after {attempt_timeout_sec}s\n",
                    nonblocking=True,
                )
                reaped_ok = _reap_process_group(child, wake_r, force_term=True)
                reaped = True
                if not reaped_ok or child.returncode is None:
                    return SUPERVISION_ERROR_SENTINEL
                return TIMEOUT_RC

            if now >= next_hb:
                elapsed = int(now - started)
                _write_stderr(
                    f"agent-cli: still running: attempt {attempt}/{total} model={model} elapsed={elapsed}s\n",
                    nonblocking=True,
                )
                next_hb = now + heartbeat_sec

            wait_slice = min(1.0, max(0.01, next_hb - now))
            if timeout_at is not None:
                wait_slice = min(wait_slice, max(0.01, timeout_at - now))
            try:
                ready, _, _ = select.select([wake_r], [], [], wait_slice)
            except InterruptedError:
                ready = []
            if ready:
                _drain_pipe(wake_r)
    finally:
        if not reaped:
            _reap_process_group(child, wake_r, force_term=True)


def _run_chain(fleet_root, access_mode, chain, prompt):
    prev_handlers = {
        s: signal.getsignal(s)
        for s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGCHLD)
    }
    wake_r, wake_w = os.pipe()
    prev_wakeup_fd = -1
    wakeup_installed = False

    tmpdir = None
    in_f = None
    out_f = None
    try:
        os.set_blocking(wake_r, False)
        os.set_blocking(wake_w, False)
        prev_wakeup_fd = signal.set_wakeup_fd(wake_w, warn_on_full_buffer=False)
        wakeup_installed = True

        cancel_sig = [None]

        def on_cancel(signum, _frame):
            if cancel_sig[0] is None:
                cancel_sig[0] = signum

        signal.signal(signal.SIGINT, on_cancel)
        signal.signal(signal.SIGTERM, on_cancel)
        signal.signal(signal.SIGHUP, on_cancel)
        signal.signal(signal.SIGCHLD, lambda _s, _f: None)

        try:
            tmpdir = tempfile.mkdtemp(prefix="agent-cli.")
            os.chmod(tmpdir, 0o700)
        except OSError as exc:
            _write_stderr(f"agent-cli: cannot create attempt directory ({exc})\n", nonblocking=True)
            return 2

        if any(b == "codex" for b, _ in chain):
            try:
                in_f = tempfile.TemporaryFile(dir=tmpdir)
                in_f.write((prompt + "\n").encode("utf-8"))
                in_f.flush()
            except OSError as exc:
                _write_stderr(f"agent-cli: cannot write prompt stdin descriptor ({exc})\n", nonblocking=True)
                return 2

        try:
            heartbeat_sec = _parse_strict_float_env(
                "FLEET_CLI_HEARTBEAT_SEC", DEFAULT_HEARTBEAT_SEC, 0.05, 3600.0
            )
            attempt_timeout_sec = _parse_strict_float_env(
                "FLEET_CLI_ATTEMPT_TIMEOUT_SEC", DEFAULT_ATTEMPT_TIMEOUT_SEC, 0.05, 86400.0
            )
        except ValueError as exc:
            _write_stderr(f"agent-cli: invalid timeout setting: {exc}\n", nonblocking=True)
            return 2
        if access_mode not in ("readonly", "full"):
            _write_stderr(f"agent-cli: invalid access_mode {access_mode}\n", nonblocking=True)
            return 2

        total = len(chain)
        cwd = os.getcwd()
        prev_post_snap = None
        bind_exec_fd = sys.platform.startswith("linux")

        for attempt, (backend, model) in enumerate(chain, start=1):
            if cancel_sig[0] is not None:
                return 128 + cancel_sig[0]

            # Prepare snapshot, output fd, and stdin cursor BEFORE final pin
            # verification so verification sits immediately before Popen (#5, F14).
            before_snap = _snapshot_workspace(cwd) if (access_mode != "readonly" and total > 1) else None
            if prev_post_snap is not None and before_snap is not None:
                delayed = _snapshot_changes(prev_post_snap, before_snap)
                if before_snap[0] != "git" or delayed:
                    detail = ",".join(delayed) if delayed else "repo-state"
                    _write_stderr(
                        f"agent-cli: aborting fallback before {model}: "
                        f"workspace changed after previous attempt ({detail})\n",
                        nonblocking=True,
                    )
                    return 1

            try:
                out_f = tempfile.TemporaryFile(dir=tmpdir)
            except OSError as exc:
                _write_stderr(f"agent-cli: cannot create attempt output descriptor ({exc})\n", nonblocking=True)
                return 2

            if backend == "codex" and in_f is not None:
                try:
                    in_f.seek(0)
                except OSError as exc:
                    _write_stderr(f"agent-cli: cannot rewind prompt stdin descriptor ({exc})\n", nonblocking=True)
                    return 2

            # Share one lazy admin GID resolver and skip duplicate pre-open ancestry walk (#24).
            gid_resolver = _make_admin_gid_resolver()
            cli_bin, rrc = resolve_cli_bin(fleet_root, backend, admin_gid=gid_resolver, verify_chain=False)
            if rrc == 127:
                _write_stderr(f"agent-cli: {backend} not found\n", nonblocking=True)
                return 127
            if rrc != 0 or not cli_bin:
                return 2
            cmd = build_backend_cmd(backend, cli_bin, model, access_mode, prompt)
            if cmd is None:
                _write_stderr(f"agent-cli: unknown backend {backend}\n", nonblocking=True)
                return 2

            exec_fd = None
            if verify_pin is _DEFAULT_VERIFY_PIN:
                pin_ok, exec_fd = _verify_pin_for_exec(
                    fleet_root, backend, cli_bin, admin_gid=gid_resolver, keep_fd=bind_exec_fd
                )
            else:
                pin_ok = verify_pin(fleet_root, backend, cli_bin)
            if not pin_ok:
                return 2

            sup_args = (
                cmd,
                out_f,
                attempt,
                total,
                model,
                in_f if backend == "codex" else None,
                heartbeat_sec,
                attempt_timeout_sec,
                wake_r,
                lambda: cancel_sig[0],
            )
            if exec_fd is not None:
                rc = _supervise_attempt(*sup_args, exec_fd=exec_fd)
            else:
                rc = _supervise_attempt(*sup_args)
            if rc is None or cancel_sig[0] is not None:
                sig = cancel_sig[0] if cancel_sig[0] is not None else signal.SIGTERM
                return 128 + sig

            if rc == SPAWN_ERROR_SENTINEL:
                return 2

            if rc == SUPERVISION_ERROR_SENTINEL:
                _write_stderr(
                    f"agent-cli: aborting after supervision failure for {model} "
                    "(child exit status unavailable)\n",
                    nonblocking=True,
                )
                return 1

            if rc == 0:
                return 0 if _copy_fd_to_stdout(out_f) else 1

            if rc >= 128:
                ok = _copy_fd_to_stdout(out_f)
                return rc if ok else 1

            if attempt < total:
                if rc in PERMANENT_EXIT_CODES:
                    ok = _copy_fd_to_stdout(out_f)
                    _write_stderr(
                        f"agent-cli: aborting fallback after {model} (permanent exit {rc})\n",
                        nonblocking=True,
                    )
                    return rc if ok else 1

                if access_mode != "readonly":
                    if before_snap is None or before_snap[0] != "git":
                        reason = before_snap[1] if before_snap else "snapshot-missing"
                        _write_stderr(
                            f"agent-cli: aborting fallback after {model} (exit {rc}): "
                            f"non-git workspace cannot verify clean state ({reason})\n",
                            nonblocking=True,
                        )
                        _copy_fd_to_stdout(out_f)
                        return rc
                    after_snap = _snapshot_workspace(cwd)
                    changes = _snapshot_changes(before_snap, after_snap)
                    if after_snap[0] != "git" or changes:
                        detail = ",".join(changes) if changes else str(after_snap[1])
                        _write_stderr(
                            f"agent-cli: aborting fallback after {model} (exit {rc}): "
                            f"workspace was modified during attempt ({detail})\n",
                            nonblocking=True,
                        )
                        _copy_fd_to_stdout(out_f)
                        return rc
                    prev_post_snap = after_snap

                tail = _tail_summary_fd(out_f)
                out_f.close()
                out_f = None
                _write_stderr(
                    f"agent-cli: {model} exited {rc} (tail: {tail}); trying {chain[attempt][1]}\n",
                    nonblocking=True,
                )
                continue

            ok = _copy_fd_to_stdout(out_f)
            _write_stderr(f"agent-cli: all models failed; last exit {rc}\n", nonblocking=True)
            return rc if ok else 1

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
        if wakeup_installed:
            try:
                signal.set_wakeup_fd(prev_wakeup_fd)
            except (OSError, ValueError):
                try:
                    signal.set_wakeup_fd(-1)
                except (OSError, ValueError):
                    pass
        for sig, handler in prev_handlers.items():
            try:
                signal.signal(sig, handler)
            except (OSError, ValueError):
                pass
        for fd in (wake_r, wake_w):
            try:
                os.close(fd)
            except OSError:
                pass
        if tmpdir is not None:
            shutil.rmtree(tmpdir, ignore_errors=True)


def _handle_list_backends(args):
    if len(args) != 1:
        _write_stderr("usage: cli_dispatch.py --list-backends\n")
        return 2
    sys.stdout.write("\n".join(sorted(VALID_BACKENDS)) + "\n")
    sys.stdout.flush()
    return 0


def _handle_dump_manifest(args):
    if len(args) != 2:
        _write_stderr("usage: cli_dispatch.py --dump-manifest <pin_path>\n")
        return 2
    pins = _read_pin_manifest(args[1], require_complete=True)
    if pins is None:
        _write_stderr(f"pin-clis: invalid or untrusted pin manifest: {args[1]}\n")
        return 2
    for backend in sorted(pins):
        sys.stdout.write(f"{backend} {pins[backend]}\n")
    sys.stdout.flush()
    return 0


def _emit_pin_diff(pin_path, old_pins, new_pins):
    cur_lines = [f"{b} {old_pins[b]}\n" for b in sorted(VALID_BACKENDS)]
    exp_lines = [f"{b} {new_pins[b]}\n" for b in sorted(VALID_BACKENDS)]
    _write_stderr(
        "".join(difflib.unified_diff(cur_lines, exp_lines, fromfile=pin_path, tofile="installed"))
    )


def _handle_check_pin(args):
    if len(args) != 3:
        _write_stderr("usage: cli_dispatch.py --check-pin <pin_path> <expected_path>\n")
        return 2
    pin_path, expected_path = args[1], args[2]
    try:
        os.lstat(pin_path)
    except FileNotFoundError:
        _write_stderr(f"pin-clis: pin file missing: {pin_path}\n")
        return 1
    except OSError as exc:
        _write_stderr(f"pin-clis: cannot inspect pin manifest {pin_path}: {exc}\n")
        return 2
    current = _read_pin_manifest(pin_path, require_complete=True)
    if current is None:
        _write_stderr(f"pin-clis: invalid or untrusted pin manifest: {pin_path}\n")
        return 2
    expected = _read_pin_manifest(expected_path, require_complete=True)
    if expected is None:
        _write_stderr(f"pin-clis: invalid generated pin manifest: {expected_path}\n")
        return 2
    if current == expected:
        sys.stdout.write(f"pin-clis: {pin_path} matches the installed CLIs\n")
        sys.stdout.flush()
        return 0
    _write_stderr(f"pin-clis: pin is stale — installed CLIs no longer match {pin_path}\n")
    _emit_pin_diff(pin_path, current, expected)
    return 1


def _handle_resolve_or_hash_pin(mode, args):
    if len(args) != 3:
        _write_stderr(f"usage: cli_dispatch.py {mode} <fleet_root> <backend>\n")
        return 2
    fleet_root, backend = os.path.realpath(args[1]), args[2]
    gid_resolver = _make_admin_gid_resolver()
    if mode == "--resolve":
        bin_path, rrc = resolve_cli_bin(fleet_root, backend, admin_gid=gid_resolver)
        if rrc != 0 or not bin_path:
            return rrc
        sys.stdout.write(bin_path + "\n")
        sys.stdout.flush()
        return 0
    bin_path, rrc = resolve_cli_bin(fleet_root, backend, admin_gid=gid_resolver, verify_chain=False)
    if rrc != 0 or not bin_path:
        return rrc
    _real, digest, _fd, err_rc = _open_and_hash_trusted_ex(fleet_root, backend, bin_path, admin_gid=gid_resolver)
    if err_rc != 0:
        return err_rc
    sys.stdout.write(f"{backend} {digest}\n")
    sys.stdout.flush()
    return 0


def _pin_clis_usage():
    _write_stderr("usage: pin-clis.sh [--check | --force-replace | --backend NAME [--backend NAME]...]\n")


def _parse_pin_clis_args(opts):
    mode = "write"
    selected = []
    force_replace = False
    idx = 0
    while idx < len(opts):
        tok = opts[idx]
        if tok == "--check":
            if mode != "write" or selected or force_replace:
                _pin_clis_usage()
                return None
            mode = "check"
            idx += 1
        elif tok == "--force-replace":
            if mode != "write" or selected or force_replace:
                _pin_clis_usage()
                return None
            force_replace = True
            idx += 1
        elif tok == "--backend":
            if mode == "check" or force_replace or idx + 1 >= len(opts):
                _pin_clis_usage()
                return None
            bname = opts[idx + 1]
            if not bname or bname.startswith("-"):
                _pin_clis_usage()
                return None
            if bname in selected:
                _write_stderr(f"pin-clis: duplicate --backend: {bname}\n")
                return None
            if bname not in VALID_BACKENDS:
                _write_stderr(f"pin-clis: unknown backend: {bname}\n")
                return None
            mode = "selective"
            selected.append(bname)
            idx += 2
        else:
            _pin_clis_usage()
            return None
    return mode, selected, force_replace


def _acquire_tools_dir_lock(tools_dir):
    flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
    fd = os.open(tools_dir, flags)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
    except OSError:
        os.close(fd)
        raise
    return fd


def _hash_selected_backends(fleet_root, backends):
    gid_resolver = _make_admin_gid_resolver()
    hashed = {}
    for backend in backends:
        bin_path, rrc = resolve_cli_bin(fleet_root, backend, admin_gid=gid_resolver, verify_chain=False)
        if rrc == 127:
            _write_stderr(f"pin-clis: {backend} not found on PATH\n")
            return None, 127
        if rrc != 0 or not bin_path:
            _write_stderr(f"pin-clis: refusing untrusted or unhashable executable for {backend}\n")
            return None, 2
        _real, digest, _fd, err_rc = _open_and_hash_trusted_ex(
            fleet_root, backend, bin_path, admin_gid=gid_resolver
        )
        if err_rc != 0:
            _write_stderr(f"pin-clis: refusing untrusted or unhashable executable for {backend}\n")
            return None, 2
        hashed[backend] = digest
    return hashed, 0


def _write_pin_manifest_atomic(tools_dir, pin_path, new_pins):
    content = "".join(f"{b} {new_pins[b]}\n" for b in sorted(VALID_BACKENDS)).encode("utf-8")
    tmp_path = None
    try:
        fd, tmp_path = tempfile.mkstemp(prefix=".cli-sha256.", dir=tools_dir)
        try:
            os.fchmod(fd, 0o644)
            view = memoryview(content)
            written = 0
            while written < len(view):
                n = os.write(fd, view[written:])
                if n <= 0:
                    raise OSError("short write")
                written += n
            os.fsync(fd)
        finally:
            os.close(fd)
        if _read_pin_manifest(tmp_path, require_complete=True) != new_pins:
            raise ValueError("generated pin manifest failed validation")
        os.replace(tmp_path, pin_path)
        tmp_path = None
        if _read_pin_manifest(pin_path, require_complete=True) != new_pins:
            raise ValueError("published pin manifest failed verification")
    except (OSError, ValueError) as exc:
        _write_stderr(f"pin-clis: failed to publish manifest {pin_path}: {exc}\n")
        return False
    finally:
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
    return True


def _load_existing_for_write(pin_path, mode, force_replace):
    try:
        st = os.lstat(pin_path)
    except FileNotFoundError:
        if mode == "selective":
            _write_stderr(f"pin-clis: --backend requires an existing complete, trusted manifest at {pin_path}\n")
            return None, 2
        return None, 0
    except OSError as exc:
        _write_stderr(f"pin-clis: cannot inspect pin manifest {pin_path}: {exc}\n")
        return None, 2
    if stat.S_ISDIR(st.st_mode):
        _write_stderr(f"pin-clis: refusing directory destination: {pin_path}\n")
        return None, 2
    existing = _read_pin_manifest(pin_path, require_complete=True)
    if existing is None:
        if mode == "selective":
            _write_stderr(
                f"pin-clis: --backend requires an existing complete, trusted manifest at {pin_path} "
                "(inspect it or pass --force-replace for full recovery)\n"
            )
            return None, 2
        if force_replace:
            _write_stderr(f"pin-clis: replacing invalid or untrusted manifest (--force-replace): {pin_path}\n")
            return None, 0
        _write_stderr(
            f"pin-clis: existing manifest is invalid or untrusted: {pin_path} "
            "(inspect it or pass --force-replace to recover)\n"
        )
        return None, 2
    return existing, 0


def _handle_pin_clis(args):
    if len(args) < 2:
        _pin_clis_usage()
        return 2
    fleet_root = os.path.realpath(args[1])
    parsed = _parse_pin_clis_args(args[2:])
    if parsed is None:
        return 2
    mode, selected, force_replace = parsed
    tools_dir = os.path.join(fleet_root, "tools")
    pin_path = os.path.join(tools_dir, "cli-sha256")
    all_backends = sorted(VALID_BACKENDS)

    if mode == "check":
        try:
            os.lstat(pin_path)
        except FileNotFoundError:
            _write_stderr(f"pin-clis: pin file missing: {pin_path}\n")
            return 1
        except OSError as exc:
            _write_stderr(f"pin-clis: cannot inspect pin manifest {pin_path}: {exc}\n")
            return 2
        current = _read_pin_manifest(pin_path, require_complete=True)
        if current is None:
            _write_stderr(f"pin-clis: invalid or untrusted pin manifest: {pin_path}\n")
            return 2
        expected, hrc = _hash_selected_backends(fleet_root, all_backends)
        if hrc != 0 or expected is None:
            return hrc
        if current == expected:
            sys.stdout.write(f"pin-clis: {pin_path} matches the installed CLIs\n")
            sys.stdout.flush()
            return 0
        _write_stderr(f"pin-clis: pin is stale — installed CLIs no longer match {pin_path}\n")
        _emit_pin_diff(pin_path, current, expected)
        return 1

    try:
        lock_fd = _acquire_tools_dir_lock(tools_dir)
    except OSError as exc:
        _write_stderr(f"pin-clis: cannot lock tools directory {tools_dir}: {exc}\n")
        return 2
    try:
        existing, lrc = _load_existing_for_write(pin_path, mode, force_replace)
        if lrc != 0:
            return lrc
        target_backends = sorted(selected) if mode == "selective" else all_backends
        refreshed, hrc = _hash_selected_backends(fleet_root, target_backends)
        if hrc != 0 or refreshed is None:
            return hrc
        new_pins = dict(existing) if mode == "selective" else {}
        new_pins.update(refreshed)
        if existing is not None and existing != new_pins:
            try:
                _emit_pin_diff(pin_path, existing, new_pins)
            except OSError as exc:
                _write_stderr(f"pin-clis: failed to emit pin diff for {pin_path}: {exc}\n")
                return 2
        if not _write_pin_manifest_atomic(tools_dir, pin_path, new_pins):
            return 2
    finally:
        os.close(lock_fd)

    sys.stdout.write(f"pin-clis: wrote {pin_path}\n")
    for backend in all_backends:
        sys.stdout.write(f"{backend} {new_pins[backend]}\n")
    sys.stdout.flush()
    return 0


def _handle_role_dispatch(args):
    if len(args) < 1:
        _write_stderr("usage: agent-cli.sh <role> <prompt words...>\n")
        return 2
    fleet_root = os.path.realpath(args[0])
    canonical_root = os.path.dirname(
        os.path.dirname(os.path.dirname(os.path.dirname(os.path.realpath(__file__))))
    )
    if not os.path.samefile(fleet_root, canonical_root):
        _write_stderr("agent-cli: fleet root does not match dispatcher location\n")
        return 2
    try:
        _contract, routes = load_fleet_policy(fleet_root)
    except PolicyError as exc:
        _write_stderr(f"agent-cli: policy error ({exc.rule}): {exc.message}\n")
        return 2
    rest = args[1:]
    require_readonly = False
    if rest and rest[0] == "--require-readonly":
        require_readonly = True
        rest = rest[1:]
    role = rest[0] if len(rest) >= 1 else ""
    if role in ("", "-h", "--help"):
        _write_stderr(f"usage: agent-cli.sh <role> <prompt words...>\nroles: {' '.join(routes.keys())}\n")
        return 2
    prompt_args = rest[1:]
    if any(a.startswith("-") for a in prompt_args):
        _write_stderr("agent-cli: option-looking argument refused\n")
        return 2
    if prompt_args:
        prompt = " ".join(prompt_args)
    else:
        if sys.stdin.isatty():
            _write_stderr("agent-cli: no prompt given (arguments or stdin)\n")
            return 2
        prompt, err = read_bounded_stdin()
        if err == "too-long":
            _write_stderr(f"agent-cli: prompt exceeds {MAX_PROMPT_BYTES} bytes\n")
            return 2
        if err == "empty":
            _write_stderr("agent-cli: empty prompt\n")
            return 2
        if err is not None or prompt is None:
            _write_stderr("agent-cli: failed to read prompt from stdin\n")
            return 2
    if not validate_prompt(prompt):
        return 2
    if role not in routes:
        _write_stderr("agent-cli: role has no external CLI mapping\n")
        return 2
    access_mode, chain = routes[role]
    if require_readonly and access_mode != "readonly":
        _write_stderr(
            f"agent-cli: refusing non-readonly role {role!r} (access_mode={access_mode}) under --require-readonly\n"
        )
        return 2
    return _run_chain(fleet_root, access_mode, chain, prompt)


def main(argv=None):
    args = sys.argv[1:] if argv is None else list(argv)
    if args:
        head = args[0]
        if head == "--list-backends":
            return _handle_list_backends(args)
        if head == "--dump-manifest":
            return _handle_dump_manifest(args)
        if head == "--check-pin":
            return _handle_check_pin(args)
        if head == "--pin-clis":
            return _handle_pin_clis(args)
        if head in ("--resolve", "--hash-pin"):
            return _handle_resolve_or_hash_pin(head, args)
    return _handle_role_dispatch(args)


if __name__ == "__main__":
    sys.exit(main())
