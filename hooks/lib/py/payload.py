"""Shared strict JSON payload parsing, deny output, and protected audit logging.

Runs inside isolated `python3 -I` PreToolUse gates (C01, C03, F01, F02, F08, F12, F24, F25).
"""
import errno
import fcntl
import hashlib
import hmac
import json
import math
import os
import select
import stat
import sys
import time

CLEAN_ALLOW_RC = 10
DENY_RC = 2
AUDIT_MAX_BYTES = 5 * 1024 * 1024
MAX_PAYLOAD_BYTES = 2 * 1024 * 1024
STDIN_READ_TIMEOUT_SEC = 2.0
HEX_DIGITS = frozenset("0123456789abcdefABCDEF")


class PayloadError(Exception):
    def __init__(self, rule, message):
        super().__init__(message)
        self.rule = rule
        self.message = message


def read_stdin_bytes(max_bytes=MAX_PAYLOAD_BYTES, timeout_sec=STDIN_READ_TIMEOUT_SEC):
    """Read raw stdin bytes with bounded size and monotonic timeout (C01).

    Never returns None on nonblocking EAGAIN/EWOULDBLOCK; raises PayloadError on
    timeout, size overflow, or I/O error.
    """
    try:
        fd = sys.stdin.fileno()
        st = os.fstat(fd)
        is_regular = stat.S_ISREG(st.st_mode)
    except (OSError, ValueError) as exc:
        raise PayloadError("parse-io", f"failed to access hook stdin ({exc})")

    buf = bytearray()
    deadline = time.monotonic() + timeout_sec
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise PayloadError("parse-io", "timed out reading hook payload from stdin")
        if not is_regular:
            try:
                ready, _, _ = select.select([fd], [], [], remaining)
            except InterruptedError:
                continue
            except (OSError, ValueError) as exc:
                raise PayloadError("parse-io", f"failed waiting for hook payload ({exc})")
            if not ready:
                raise PayloadError("parse-io", "timed out reading hook payload from stdin")
        try:
            chunk = os.read(fd, 65536)
        except InterruptedError:
            continue
        except OSError as exc:
            if exc.errno in (errno.EAGAIN, errno.EWOULDBLOCK):
                continue
            raise PayloadError("parse-io", f"failed to read hook payload from stdin ({exc})")
        if not chunk:
            break
        if len(buf) + len(chunk) > max_bytes:
            raise PayloadError("schema", f"hook payload exceeds {max_bytes} bytes")
        buf.extend(chunk)

    return bytes(buf)


def _reject_dup_keys(pairs):
    obj = {}
    for k, v in pairs:
        if k in obj:
            raise PayloadError("schema", "duplicate key in JSON payload")
        obj[k] = v
    return obj


def _reject_constant(token):
    raise PayloadError("schema", f"non-standard JSON constant: {token}")


def _reject_nonfinite_float(token):
    val = float(token)
    if not math.isfinite(val):
        raise PayloadError("schema", f"non-finite JSON float: {token}")
    return val


def _check_no_nul(value):
    if isinstance(value, str):
        if "\x00" in value:
            raise PayloadError("schema", "NUL character in JSON payload")
        if any(0xD800 <= ord(ch) <= 0xDFFF for ch in value):
            raise PayloadError("schema", "unpaired Unicode surrogate in JSON payload")
    elif isinstance(value, dict):
        for k, v in value.items():
            if "\x00" in k:
                raise PayloadError("schema", "NUL character in JSON key")
            if any(0xD800 <= ord(ch) <= 0xDFFF for ch in k):
                raise PayloadError("schema", "unpaired Unicode surrogate in JSON key")
            _check_no_nul(v)
    elif isinstance(value, list):
        for item in value:
            _check_no_nul(item)


def _unique_nonempty_strings(values):
    seen = []
    for val in values:
        if isinstance(val, str) and len(val) > 0 and val not in seen:
            seen.append(val)
    return seen


def parse_hook_payload(raw, mode):
    """Parse and strictly validate one PreToolUse JSON object (C01, F08).

    Raises PayloadError on empty stdin, malformed JSON, non-object root,
    concatenated documents, duplicate keys, non-finite floats, raw/escaped NUL
    bytes, invalid field/container types, framing defects in agent identity, or
    conflicting snake_case/camelCase values.
    """
    if not raw:
        raise PayloadError("schema", "empty hook payload is not a JSON object")
    if b"\x00" in raw:
        raise PayloadError("schema", "NUL byte in hook payload")
    try:
        text = raw.decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        raise PayloadError("schema", "payload is not valid UTF-8")

    decoder = json.JSONDecoder(
        object_pairs_hook=_reject_dup_keys,
        parse_constant=_reject_constant,
        parse_float=_reject_nonfinite_float,
    )
    idx = 0
    length = len(text)
    while idx < length and text[idx] in " \t\r\n":
        idx += 1
    if idx >= length:
        raise PayloadError("schema", "whitespace-only payload is not a JSON object")
    try:
        obj, end = decoder.raw_decode(text, idx)
    except (json.JSONDecodeError, ValueError):
        raise PayloadError("schema", "payload must be one valid JSON object")
    if any(ch not in " \t\r\n" for ch in text[end:]):
        raise PayloadError("schema", "payload must contain exactly one JSON document")
    if not isinstance(obj, dict):
        raise PayloadError("schema", "payload must be a JSON object")

    _check_no_nul(obj)

    for key in ("agent_type", "subagentType", "session_id", "sessionId", "cwd"):
        val = obj.get(key)
        if val is not None and not isinstance(val, str):
            raise PayloadError("schema", f"field {key} must be a string or null")

    agents = _unique_nonempty_strings([obj.get("agent_type"), obj.get("subagentType")])
    if len(agents) > 1:
        raise PayloadError("field-conflict", "conflicting agent_type and subagentType fields")
    agent = agents[0] if agents else ""
    if agent and (agent != agent.strip() or any(ord(c) < 32 or ord(c) == 127 for c in agent)):
        raise PayloadError("schema", "invalid whitespace or control character in agent identity")

    sids = _unique_nonempty_strings([obj.get("session_id"), obj.get("sessionId")])
    if len(sids) > 1:
        raise PayloadError("field-conflict", "conflicting session_id and sessionId fields")

    ti_objs = []
    for key in ("tool_input", "toolInput"):
        if key in obj:
            val = obj[key]
            if val is not None and not isinstance(val, dict):
                raise PayloadError("schema", f"field {key} must be an object or null")
            if isinstance(val, dict):
                ti_objs.append(val)

    result = {
        "agent": agent,
        "session_id": sids[0] if sids else "",
        "cwd": obj.get("cwd") or "",
    }
    if mode == "bash":
        candidates = []
        for t in ti_objs:
            for inner_key in ("command", "cmd"):
                if inner_key in t:
                    val = t[inner_key]
                    if val is not None and not isinstance(val, str):
                        raise PayloadError("schema", f"field {inner_key} must be a string or null")
                    candidates.append(val)
        cmds = _unique_nonempty_strings(candidates)
        if len(cmds) > 1:
            raise PayloadError("field-conflict", "conflicting command fields in tool_input/toolInput")
        result["command"] = cmds[0] if cmds else ""
    elif mode == "write":
        candidates = []
        for t in ti_objs:
            for inner_key in ("file_path", "path"):
                if inner_key in t:
                    val = t[inner_key]
                    if val is not None and not isinstance(val, str):
                        raise PayloadError("schema", f"field {inner_key} must be a string or null")
                    candidates.append(val)
        paths = _unique_nonempty_strings(candidates)
        if len(paths) > 1:
            raise PayloadError("field-conflict", "conflicting path fields in tool_input/toolInput")
        result["file_path"] = paths[0] if paths else ""
    else:
        raise ValueError(f"unknown payload mode: {mode}")

    return result


def emit_deny(reason):
    """Emit PreToolUse deny response on stderr + JSON stdout and return DENY_RC (2)."""
    try:
        sys.stderr.write(reason + "\n")
        sys.stderr.flush()
    except OSError:
        pass
    try:
        msg = json.dumps(
            {
                "hookSpecificOutput": {
                    "hookEventName": "PreToolUse",
                    "permissionDecision": "deny",
                    "permissionDecisionReason": reason,
                }
            },
            separators=(",", ":"),
        )
        sys.stdout.write(msg + "\n")
        sys.stdout.flush()
    except OSError:
        pass
    return DENY_RC


def sanitize_token(value):
    cleaned = "".join(
        "_" if (not (33 <= ord(ch) <= 126) or ch == "=") else ch
        for ch in value
    )
    return cleaned[:128]


def _write_all(fd, data):
    view = memoryview(data)
    written = 0
    while written < len(view):
        try:
            n = os.write(fd, view[written:])
        except BlockingIOError:
            return False
        except OSError:
            return False
        if n <= 0:
            return False
        written += n
    return True


def _open_or_create_dir_fd(parent_fd, name, uid, enforce_private=False):
    dir_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    try:
        fd = os.open(name, dir_flags, dir_fd=parent_fd)
    except FileNotFoundError:
        try:
            os.mkdir(name, 0o700, dir_fd=parent_fd)
        except FileExistsError:
            pass
        except OSError:
            return None
        try:
            fd = os.open(name, dir_flags, dir_fd=parent_fd)
        except OSError:
            return None
    except OSError:
        return None

    try:
        st = os.fstat(fd)
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != uid:
            os.close(fd)
            return None
        if enforce_private:
            os.fchmod(fd, 0o700)
            st2 = os.fstat(fd)
            if (stat.S_IMODE(st2.st_mode) & 0o077) != 0:
                os.close(fd)
                return None
        return fd
    except OSError:
        os.close(fd)
        return None


def _parse_salt_hex(raw_bytes):
    if raw_bytes.endswith(b"\r\n"):
        body = raw_bytes[:-2]
    elif raw_bytes.endswith(b"\n"):
        body = raw_bytes[:-1]
    else:
        body = raw_bytes
    if len(body) != 32:
        return None
    try:
        text = body.decode("ascii", errors="strict")
    except UnicodeDecodeError:
        return None
    if any(ch not in HEX_DIGITS for ch in text):
        return None
    return bytes.fromhex(text)


def _read_existing_salt(audit_fd, uid):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        fd = os.open(".salt", flags, dir_fd=audit_fd)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid or st.st_nlink != 1:
            return None
        if (stat.S_IMODE(st.st_mode) & 0o177) != 0:
            return None
        if st.st_size > 34:
            return None
        chunks = []
        total = 0
        while total < 65:
            try:
                chunk = os.read(fd, 65 - total)
            except BlockingIOError:
                return None
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if total > 34:
            return None
        return _parse_salt_hex(b"".join(chunks))
    except OSError:
        return None
    finally:
        os.close(fd)


def _read_or_create_salt(audit_fd, uid):
    salt = _read_existing_salt(audit_fd, uid)
    if salt is not None:
        return salt
    # If .salt already exists and failed validation, refuse to replace or trust it.
    try:
        os.lstat(".salt", dir_fd=audit_fd)
        return None
    except FileNotFoundError:
        pass
    except OSError:
        return None

    new_salt = os.urandom(16)
    tmp_name = f".salt.tmp.{os.getpid()}.{os.urandom(4).hex()}"
    try:
        fd = os.open(
            tmp_name,
            os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
            0o600,
            dir_fd=audit_fd,
        )
    except OSError:
        return _read_existing_salt(audit_fd, uid)
    try:
        ok = _write_all(fd, new_salt.hex().encode("ascii"))
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            ok = False
        os.close(fd)
        fd = -1
        if not ok:
            return None
        try:
            os.link(tmp_name, ".salt", src_dir_fd=audit_fd, dst_dir_fd=audit_fd)
            return new_salt
        except FileExistsError:
            return _read_existing_salt(audit_fd, uid)
        except OSError:
            return None
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp_name, dir_fd=audit_fd)
        except OSError:
            pass


def redact_session_id_fd(audit_fd, uid, session_id):
    if not session_id:
        return "<absent>"
    salt = _read_or_create_salt(audit_fd, uid)
    if salt is None:
        return "<redacted>"
    return hmac.new(salt, session_id.encode("utf-8"), hashlib.sha256).hexdigest()[:12]


def _open_regular_append(audit_fd, name, uid):
    flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        fd = os.open(name, flags, 0o600, dir_fd=audit_fd)
    except OSError:
        return None, None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != uid or st.st_nlink != 1:
            os.close(fd)
            return None, None
        os.fchmod(fd, 0o600)
        st2 = os.fstat(fd)
        if (stat.S_IMODE(st2.st_mode) & 0o077) != 0:
            os.close(fd)
            return None, None
        return fd, st2
    except OSError:
        os.close(fd)
        return None, None


def _try_rotate_log(audit_fd, uid):
    lock_flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        lock_fd = os.open(".audit.lock", lock_flags, 0o600, dir_fd=audit_fd)
    except OSError:
        return False
    try:
        lst = os.fstat(lock_fd)
        if (
            not stat.S_ISREG(lst.st_mode)
            or lst.st_uid != uid
            or lst.st_nlink != 1
            or (stat.S_IMODE(lst.st_mode) & 0o177) != 0
        ):
            return False
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
        try:
            cur_st = os.lstat("gate.log", dir_fd=audit_fd)
        except OSError:
            return False
        if not stat.S_ISREG(cur_st.st_mode) or cur_st.st_uid != uid or cur_st.st_nlink != 1:
            return False
        if cur_st.st_size < AUDIT_MAX_BYTES:
            return True
        try:
            rot_st = os.lstat("gate.log.1", dir_fd=audit_fd)
            if not stat.S_ISREG(rot_st.st_mode) or rot_st.st_uid != uid or rot_st.st_nlink != 1:
                return False
        except FileNotFoundError:
            pass
        except OSError:
            return False
        os.replace("gate.log", "gate.log.1", src_dir_fd=audit_fd, dst_dir_fd=audit_fd)
        return True
    except OSError:
        return False
    finally:
        os.close(lock_fd)


def write_audit_log(claude_home, hook_name, agent, session_id, rule, decision):
    """Best-effort, descriptor-anchored, non-blocking audit write (C03, F12, F25).

    Uses dir_fd + O_NOFOLLOW | O_NONBLOCK for claude_home/hooks/audit, .salt, and
    gate.log. Never blocks on FIFOs, never follows symlinks, validates owner UID
    and link count == 1, locks rotation via flock(LOCK_NB), and never alters the
    gate's allow/deny decision.
    """
    home_fd = hooks_fd = audit_fd = log_fd = None
    try:
        if not claude_home or not os.path.isabs(claude_home):
            return
        uid = os.getuid()
        try:
            home_fd = os.open(claude_home, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            hst = os.fstat(home_fd)
            if not stat.S_ISDIR(hst.st_mode) or hst.st_uid != uid:
                return
        except OSError:
            return

        hooks_fd = _open_or_create_dir_fd(home_fd, "hooks", uid, enforce_private=False)
        if hooks_fd is None:
            return
        audit_fd = _open_or_create_dir_fd(hooks_fd, "audit", uid, enforce_private=True)
        if audit_fd is None:
            return

        redacted_sid = redact_session_id_fd(audit_fd, uid, session_id)
        log_fd, st = _open_regular_append(audit_fd, "gate.log", uid)
        if log_fd is None:
            return

        if st.st_size >= AUDIT_MAX_BYTES:
            os.close(log_fd)
            log_fd = None
            if not _try_rotate_log(audit_fd, uid):
                return
            log_fd, st = _open_regular_append(audit_fd, "gate.log", uid)
            if log_fd is None or st.st_size >= AUDIT_MAX_BYTES:
                return

        safe_agent = "<absent>" if not agent else sanitize_token(agent)
        safe_rule = sanitize_token(rule)
        safe_hook = sanitize_token(hook_name)
        safe_decision = sanitize_token(decision)
        line = (
            f"{int(time.time())} hook={safe_hook} session_id={redacted_sid} "
            f"agent_type={safe_agent} rule={safe_rule} decision={safe_decision}\n"
        ).encode("utf-8")
        _write_all(log_fd, line)
    except Exception:
        pass
    finally:
        for fd in (log_fd, audit_fd, hooks_fd, home_fd):
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass
