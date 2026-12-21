"""Single-process PreToolUse Write|Edit self-protection gate (C01, C04, F02, F10, F12, F24, F25).

argv: <fleet_root>
Exit contract:
  10  verified allow (CLEAN_ALLOW_RC)
  2   denied (stderr + JSON already emitted)
  any other code must be treated as fail-closed deny (exit 2) by the shell wrapper.
"""
import errno
import os
import stat
import sys
import time

_PY_DIR = os.path.dirname(os.path.realpath(__file__))
if _PY_DIR not in sys.path:
    sys.path.insert(0, _PY_DIR)

from payload import (  # noqa: E402
    CLEAN_ALLOW_RC,
    DENY_RC,
    PayloadError,
    emit_deny,
    parse_hook_payload,
    read_stdin_bytes,
    sanitize_token,
    write_audit_log,
)
from policy import PolicyError, load_contract  # noqa: E402

MAX_PATH_BYTES = 8192
MAX_PATH_DEPTH = 128
MAX_SYMLINKS = 40
HARDLINK_SCAN_TIMEOUT_SEC = 1.5

FLEET_PROTECTED_DIRS = frozenset({
    "config",
    "hooks",
    "tests",
    "scripts",
    "tools",
    ".git",
    ".claude",
    ".codex",
    ".github",
})

CLAUDE_PROTECTED_ENTRIES = frozenset({
    "hooks",
    "scripts",
    "tools",
    "rules",
    "settings.json",
    "settings.local.json",
})

HOME_PROTECTED_ENTRIES = frozenset({
    ".grok",
    ".codex",
    ".gitconfig",
    ".zshrc",
    ".zshenv",
    ".zprofile",
    ".zlogin",
    ".zlogout",
    ".bashrc",
    ".bash_profile",
    ".bash_login",
    ".bash_logout",
    ".profile",
})

ZDOT_PROTECTED_FILES = frozenset({
    ".zshrc",
    ".zshenv",
    ".zprofile",
    ".zlogin",
    ".zlogout",
})

PRUNED_MD_DIRS = frozenset({".git"})


class ResolutionError(Exception):
    pass


def _cf(value):
    return value.casefold() if sys.platform == "darwin" else value


def _dev_ino_strict(path, follow=True):
    try:
        st = os.stat(path) if follow else os.lstat(path)
    except (FileNotFoundError, NotADirectoryError):
        return None
    except OSError as exc:
        raise ResolutionError(f"cannot stat {path}: {exc}")
    return (st.st_dev, st.st_ino)


def _matches_prefix(target, prefix):
    tc = _cf(target)
    pc = _cf(prefix).rstrip(os.sep)
    if not pc:
        return tc.startswith(os.sep)
    return tc == pc or tc.startswith(pc + os.sep)


def _raise_walk_error(err):
    raise ResolutionError(f"directory walk failed: {err}")


def _lex_normalize_no_collapse(path):
    """Collapse only redundant '/' and '.' segments without erasing '..' across symlinks."""
    if not path.startswith(os.sep):
        return path
    parts = [p for p in path.split(os.sep) if p and p != "."]
    if not parts:
        return os.sep
    return os.sep + os.sep.join(parts)


def _resolve_strict_trace(path):
    """Resolve existing prefix and dangling symlink targets recursively with trace.

    Returns (final_path, visited_paths) where visited_paths includes the original
    path, every intermediate directory/symlink encountered, and the final target.
    Propagates NotADirectoryError, EACCES, ELOOP, and other structural OS errors.
    """
    if not os.path.isabs(path):
        raise ResolutionError("path must be absolute")
    pending = [p for p in path.split(os.sep) if p]
    if len(pending) > MAX_PATH_DEPTH:
        raise ResolutionError("path exceeds maximum depth")

    cur = os.sep
    tail = []
    visited = [path]
    seen = {path}
    symlinks_seen = 0
    max_queue = MAX_PATH_DEPTH * 2

    def _record(p):
        if p and p not in seen:
            seen.add(p)
            visited.append(p)

    while pending:
        part = pending.pop(0)
        if part == ".":
            continue
        if part == "..":
            if tail:
                tail.pop()
                if tail:
                    _record(os.path.join(cur, *tail))
                continue
            cur = os.path.dirname(cur)
            _record(cur)
            continue
        if tail:
            tail.append(part)
            _record(os.path.join(cur, *tail))
            continue
        candidate = os.path.join(cur, part)
        _record(candidate)
        try:
            st = os.lstat(candidate)
        except FileNotFoundError:
            tail.append(part)
            _record(candidate)
            continue
        except NotADirectoryError as exc:
            raise ResolutionError(f"not a directory: {candidate} ({exc})")
        except OSError as exc:
            raise ResolutionError(f"cannot lstat {candidate}: {exc}")
        if stat.S_ISLNK(st.st_mode):
            if pending:
                _record(os.path.join(candidate, *pending))
            symlinks_seen += 1
            if symlinks_seen > MAX_SYMLINKS:
                raise ResolutionError("too many levels of symbolic links")
            try:
                link_target = os.readlink(candidate)
            except OSError as exc:
                raise ResolutionError(f"cannot readlink {candidate}: {exc}")
            link_parts = [p for p in link_target.split(os.sep) if p]
            if len(link_parts) + len(pending) > max_queue:
                raise ResolutionError("path exceeds maximum depth")
            if os.path.isabs(link_target):
                cur = os.sep
            pending = link_parts + pending
        else:
            cur = candidate

    target = os.path.join(cur, *tail) if tail else cur
    _record(target)
    return target, visited


def _strict_realpath(path):
    """Resolve existing prefix and symlink targets strictly; fail closed on errors (H02)."""
    target, _ = _resolve_strict_trace(path)
    return target


def _resolve_env_dir_candidates(raw_value, base_cwd):
    if not raw_value:
        return []
    if os.path.isabs(raw_value):
        return [_strict_realpath(raw_value)]
    out = []
    for anchor in (base_cwd, os.getcwd()):
        if not anchor or not os.path.isabs(anchor):
            continue
        cand = _strict_realpath(os.path.join(anchor, raw_value))
        if cand not in out:
            out.append(cand)
    return out


def _extra_protected_paths(home_real, base_cwd):
    """Return additional protected dirs and files (XDG git config, GIT_CONFIG_GLOBAL, ZDOTDIR)."""
    extra_dirs = []
    extra_files = []

    default_xdg = os.path.join(home_real, ".config", "git")
    extra_dirs.append(default_xdg)
    xdg_env = os.environ.get("XDG_CONFIG_HOME", "")
    for xdg_real in _resolve_env_dir_candidates(xdg_env, base_cwd):
        xdg_git = os.path.join(xdg_real, "git")
        if xdg_git not in extra_dirs:
            extra_dirs.append(xdg_git)

    git_global = os.environ.get("GIT_CONFIG_GLOBAL", "")
    if git_global and git_global != os.devnull:
        for gg_real in _resolve_env_dir_candidates(git_global, base_cwd):
            if gg_real not in extra_files:
                extra_files.append(gg_real)

    zdot = os.environ.get("ZDOTDIR", "")
    for zdot_real in _resolve_env_dir_candidates(zdot, base_cwd):
        for fname in ZDOT_PROTECTED_FILES:
            zf = os.path.join(zdot_real, fname)
            if zf not in extra_files:
                extra_files.append(zf)

    return extra_dirs, extra_files


def _collect_protected_ids(fleet_real, claude_roots, home_real, extra_dirs, extra_files):
    fleet_id = _dev_ino_strict(fleet_real)
    claude_ids = set()
    home_id = _dev_ino_strict(home_real)
    protected_dir_ids = set()
    protected_file_ids = set()

    for name in FLEET_PROTECTED_DIRS:
        ident = _dev_ino_strict(os.path.join(fleet_real, name))
        if ident is not None:
            protected_dir_ids.add(ident)

    for p in (
        os.path.join(fleet_real, ".git", "config"),
        os.path.join(fleet_real, ".claude", "settings.json"),
        os.path.join(fleet_real, ".claude", "settings.local.json"),
        os.path.join(fleet_real, ".codex", "config.toml"),
    ):
        ident = _dev_ino_strict(p)
        if ident is not None:
            protected_file_ids.add(ident)

    for cr in claude_roots:
        cid = _dev_ino_strict(cr)
        if cid is not None:
            claude_ids.add(cid)
        for entry in CLAUDE_PROTECTED_ENTRIES:
            ident = _dev_ino_strict(os.path.join(cr, entry))
            if ident is None:
                continue
            if entry in ("settings.json", "settings.local.json"):
                protected_file_ids.add(ident)
            else:
                protected_dir_ids.add(ident)

    for entry in HOME_PROTECTED_ENTRIES:
        ident = _dev_ino_strict(os.path.join(home_real, entry))
        if ident is None:
            continue
        if entry in (".grok", ".codex"):
            protected_dir_ids.add(ident)
        else:
            protected_file_ids.add(ident)

    for d in extra_dirs:
        ident = _dev_ino_strict(d)
        if ident is not None:
            protected_dir_ids.add(ident)
    for f in extra_files:
        ident = _dev_ino_strict(f)
        if ident is not None:
            protected_file_ids.add(ident)

    return fleet_id, claude_ids, home_id, protected_dir_ids, protected_file_ids


def _hardlink_hits_protected(
    target_id, fleet_real, claude_roots, home_real, extra_dirs, protected_file_ids
):
    """Walk ALL protected trees and fleet *.md with strict onerror and deadline (C04, F10)."""
    if target_id in protected_file_ids:
        return True

    deadline = time.monotonic() + HARDLINK_SCAN_TIMEOUT_SEC
    seen_dirs = set()

    scan_dirs = [os.path.join(fleet_real, name) for name in FLEET_PROTECTED_DIRS]
    for cr in claude_roots:
        for entry in CLAUDE_PROTECTED_ENTRIES:
            if entry not in ("settings.json", "settings.local.json"):
                scan_dirs.append(os.path.join(cr, entry))
    scan_dirs.append(os.path.join(home_real, ".grok"))
    scan_dirs.append(os.path.join(home_real, ".codex"))
    scan_dirs.extend(extra_dirs)

    for root in scan_dirs:
        if time.monotonic() >= deadline:
            raise ResolutionError("hard-link scan timed out")
        root_id = _dev_ino_strict(root, follow=True)
        if root_id is None or root_id in seen_dirs:
            continue
        try:
            rst = os.stat(root)
        except OSError as exc:
            raise ResolutionError(f"cannot stat protected root {root}: {exc}")
        if not stat.S_ISDIR(rst.st_mode):
            if root_id == target_id:
                return True
            continue
        seen_dirs.add(root_id)
        for dirpath, dirnames, filenames in os.walk(
            root, followlinks=False, onerror=_raise_walk_error
        ):
            if time.monotonic() >= deadline:
                raise ResolutionError("hard-link scan timed out")
            kept = []
            for d in dirnames:
                if time.monotonic() >= deadline:
                    raise ResolutionError("hard-link scan timed out")
                dp = os.path.join(dirpath, d)
                if os.path.islink(dp):
                    continue
                did = _dev_ino_strict(dp, follow=False)
                if did is not None and did not in seen_dirs:
                    seen_dirs.add(did)
                    kept.append(d)
            dirnames[:] = kept
            for name in filenames:
                if time.monotonic() >= deadline:
                    raise ResolutionError("hard-link scan timed out")
                path = os.path.join(dirpath, name)
                if os.path.islink(path):
                    continue
                ident = _dev_ino_strict(path, follow=False)
                if ident == target_id:
                    return True

    # Match hard links to any *.md under fleet_real at any depth.
    fleet_id = _dev_ino_strict(fleet_real, follow=True)
    if fleet_id is not None:
        for dirpath, dirnames, filenames in os.walk(
            fleet_real, followlinks=False, onerror=_raise_walk_error
        ):
            if time.monotonic() >= deadline:
                raise ResolutionError("hard-link scan timed out")
            kept_md = []
            for d in dirnames:
                if time.monotonic() >= deadline:
                    raise ResolutionError("hard-link scan timed out")
                if d not in PRUNED_MD_DIRS and not os.path.islink(os.path.join(dirpath, d)):
                    kept_md.append(d)
            dirnames[:] = kept_md
            for name in filenames:
                if time.monotonic() >= deadline:
                    raise ResolutionError("hard-link scan timed out")
                if not _cf(name).endswith(".md"):
                    continue
                path = os.path.join(dirpath, name)
                if os.path.islink(path):
                    continue
                ident = _dev_ino_strict(path, follow=False)
                if ident == target_id:
                    return True

    return False


def _lexical_hits_protected(path, fleet_real, claude_roots, home_real, extra_dirs, extra_files):
    if _matches_prefix(path, fleet_real) and _cf(os.path.basename(path)).endswith(".md"):
        return True
    for name in FLEET_PROTECTED_DIRS:
        if _matches_prefix(path, os.path.join(fleet_real, name)):
            return True
    for cr in claude_roots:
        for entry in CLAUDE_PROTECTED_ENTRIES:
            if _matches_prefix(path, os.path.join(cr, entry)):
                return True
    for entry in HOME_PROTECTED_ENTRIES:
        if _matches_prefix(path, os.path.join(home_real, entry)):
            return True
    for d in extra_dirs:
        if _matches_prefix(path, d):
            return True
    for f in extra_files:
        if _matches_prefix(path, f):
            return True
    return False


def _ancestor_inode_hits_protected(
    candidate, fleet_id, claude_ids, home_id, protected_dir_ids, protected_file_ids
):
    tail_parts = []
    cur = candidate
    found = None
    while True:
        try:
            os.lstat(cur)
            found = cur
            break
        except FileNotFoundError:
            parent = os.path.dirname(cur)
            if parent == cur:
                break
            tail_parts.append(os.path.basename(cur))
            cur = parent
        except NotADirectoryError as exc:
            raise ResolutionError(f"not a directory ancestor {cur}: {exc}")
        except OSError as exc:
            raise ResolutionError(f"cannot lstat ancestor {cur}: {exc}")
    tail_parts.reverse()

    if found is None:
        return False

    cur = found
    rel_parts = list(tail_parts)
    while True:
        ident = _dev_ino_strict(cur, follow=False)
        if ident is not None:
            if ident in protected_dir_ids or ident in protected_file_ids:
                return True
            if fleet_id is not None and ident == fleet_id and rel_parts:
                if _cf(rel_parts[0]) in FLEET_PROTECTED_DIRS:
                    return True
                if _cf(rel_parts[-1]).endswith(".md"):
                    return True
            if ident in claude_ids and rel_parts:
                if _cf(rel_parts[0]) in CLAUDE_PROTECTED_ENTRIES:
                    return True
            if home_id is not None and ident == home_id and rel_parts:
                first = _cf(rel_parts[0])
                if first in HOME_PROTECTED_ENTRIES:
                    return True
                if (
                    len(rel_parts) >= 2
                    and first == ".claude"
                    and _cf(rel_parts[1]) in CLAUDE_PROTECTED_ENTRIES
                ):
                    return True
                if (
                    len(rel_parts) >= 2
                    and first == ".config"
                    and _cf(rel_parts[1]) == "git"
                ):
                    return True
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        rel_parts.insert(0, os.path.basename(cur))
        cur = parent
    return False


def _is_protected(visited_paths, target, fleet_real, claude_roots, home_real, extra_dirs, extra_files):
    # Step 7a: evaluate EVERY visited path (catches intermediate protected
    # namespaces and outward symlinks sitting inside protected trees, H03).
    for cand in visited_paths:
        if _lexical_hits_protected(cand, fleet_real, claude_roots, home_real, extra_dirs, extra_files):
            return True

    # Step 7b: APFS firmlink & ancestor (st_dev, st_ino) + relative tail check
    # on EVERY visited path (checking symlink inodes and intermediate namespaces).
    fleet_id, claude_ids, home_id, protected_dir_ids, protected_file_ids = (
        _collect_protected_ids(fleet_real, claude_roots, home_real, extra_dirs, extra_files)
    )
    for cand in visited_paths:
        if _ancestor_inode_hits_protected(
            cand, fleet_id, claude_ids, home_id, protected_dir_ids, protected_file_ids
        ):
            return True

    # Step 7c: complete hard-link scan when target exists with st_nlink > 1 (C04).
    try:
        tst = os.stat(target)
    except (FileNotFoundError, NotADirectoryError):
        tst = None
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            raise ResolutionError(f"symlink loop at {target}")
        raise ResolutionError(f"cannot stat target {target}: {exc}")

    if tst is not None and stat.S_ISREG(tst.st_mode) and tst.st_nlink > 1:
        if _hardlink_hits_protected(
            (tst.st_dev, tst.st_ino),
            fleet_real,
            claude_roots,
            home_real,
            extra_dirs,
            protected_file_ids,
        ):
            return True

    return False


def _run(argv):
    if len(argv) != 1 or not argv[0]:
        return emit_deny("[write-hook] BLOCKED: invalid write gate invocation (rule:internal-error).")
    fleet_root = argv[0]

    try:
        raw = read_stdin_bytes()
    except PayloadError as exc:
        return emit_deny(f"[write-hook] BLOCKED: {exc.message} (rule:{exc.rule}).")

    home = os.environ.get("HOME", "")
    if not home or not os.path.isabs(home):
        return emit_deny(
            "[write-hook] BLOCKED: HOME unset or non-absolute — cannot evaluate Write/Edit protection (rule:env-home)."
        )

    default_claude_home = os.path.join(home, ".claude")
    claude_home = os.environ.get("CLAUDE_CONFIG_DIR") or default_claude_home

    try:
        data = parse_hook_payload(raw, mode="write")
    except PayloadError as exc:
        write_audit_log(claude_home, "write", "", "", exc.rule, "deny")
        if exc.rule == "field-conflict":
            return emit_deny(
                "[write-hook] BLOCKED: conflicting snake_case and camelCase fields (rule:field-conflict)."
            )
        return emit_deny(f"[write-hook] BLOCKED: {exc.message} (rule:{exc.rule}).")

    agent = data["agent"]
    session_id = data["session_id"]
    file_path = data["file_path"]
    cwd = data["cwd"]

    if agent == "":
        write_audit_log(claude_home, "write", "", session_id, "main-session", "allow")
        return CLEAN_ALLOW_RC

    if not file_path:
        write_audit_log(claude_home, "write", agent, session_id, "missing-path", "deny")
        return emit_deny(
            "[write-hook] BLOCKED: attributed Write/Edit payload is missing a path (rule:missing-path)."
        )

    if len(file_path.encode("utf-8")) > MAX_PATH_BYTES or len(cwd.encode("utf-8")) > MAX_PATH_BYTES:
        write_audit_log(claude_home, "write", agent, session_id, "realpath", "deny")
        return emit_deny(
            "[write-hook] BLOCKED: path exceeds maximum allowed length (rule:realpath)."
        )

    if "\n" in file_path or "\r" in file_path or "\n" in cwd or "\r" in cwd:
        write_audit_log(claude_home, "write", agent, session_id, "path-framing", "deny")
        return emit_deny(
            "[write-hook] BLOCKED: path contains a newline or carriage return (rule:path-framing)."
        )

    # Fix H01: strip redundant slashes after '~/' so '~//...' never drops home.
    if file_path == "~":
        resolved = home
    elif file_path.startswith("~/"):
        rel_after = file_path[1:].lstrip("/")
        resolved = os.path.join(home, rel_after) if rel_after else home
    elif file_path.startswith("~"):
        expanded = os.path.expanduser(file_path)
        if expanded.startswith("~"):
            write_audit_log(claude_home, "write", agent, session_id, "realpath", "deny")
            return emit_deny(
                "[write-hook] BLOCKED: cannot expand user home prefix in Write/Edit path (rule:realpath)."
            )
        resolved = expanded
    else:
        resolved = file_path

    if not os.path.isabs(resolved):
        base_cwd = cwd or os.getcwd()
        if not base_cwd or not os.path.isabs(base_cwd):
            write_audit_log(claude_home, "write", agent, session_id, "realpath", "deny")
            return emit_deny(
                "[write-hook] BLOCKED: cannot resolve relative Write/Edit path physically (rule:realpath)."
            )
        resolved = os.path.join(base_cwd, resolved)

    raw_abs = _lex_normalize_no_collapse(resolved)
    base_cwd = cwd or os.getcwd()

    try:
        fleet_real = _strict_realpath(fleet_root)
    except (OSError, ResolutionError):
        write_audit_log(claude_home, "write", agent, session_id, "realpath", "deny")
        return emit_deny(
            "[write-hook] BLOCKED: cannot resolve fleet root physically (rule:realpath)."
        )

    try:
        contract = load_contract(os.path.join(fleet_real, "config", "agent-contract.tsv"))
    except PolicyError as exc:
        write_audit_log(claude_home, "write", agent, session_id, exc.rule, "deny")
        return emit_deny(
            f"[write-hook] BLOCKED: {exc.message} (rule:contract)."
        )

    if agent in contract:
        entry = contract[agent]
        if entry["flag"] in ("review_only", "review_cli") or (
            "Write" not in entry["tools"] and "Edit" not in entry["tools"]
        ):
            write_audit_log(claude_home, "write", agent, session_id, "read-only-role", "deny")
            safe_agent = sanitize_token(agent)
            return emit_deny(
                f"[write-hook] BLOCKED: agent_type={safe_agent} has no Write/Edit permission in fleet contract (rule:read-only-role)."
            )

    try:
        target, visited_paths = _resolve_strict_trace(raw_abs)
        home_real = _strict_realpath(home)
        claude_roots = []
        for candidate in (claude_home, default_claude_home):
            if candidate and os.path.isabs(candidate):
                rc_path = _strict_realpath(candidate)
                if rc_path not in claude_roots:
                    claude_roots.append(rc_path)
        extra_dirs, extra_files = _extra_protected_paths(home_real, base_cwd)
        protected = _is_protected(
            visited_paths, target, fleet_real, claude_roots, home_real, extra_dirs, extra_files
        )
    except (OSError, ResolutionError):
        write_audit_log(claude_home, "write", agent, session_id, "realpath", "deny")
        return emit_deny(
            "[write-hook] BLOCKED: cannot resolve Write/Edit path physically (rule:realpath)."
        )

    if protected:
        write_audit_log(claude_home, "write", agent, session_id, "self-protect", "deny")
        safe_agent = sanitize_token(agent)
        return emit_deny(
            f"[write-hook] BLOCKED: agent_type={safe_agent} must not Write/Edit fleet config, "
            "hooks, tests, scripts, tools, *.md, or live settings (rule:self-protect)."
        )

    write_audit_log(claude_home, "write", agent, session_id, "allow", "allow")
    return CLEAN_ALLOW_RC


def main(argv=None):
    try:
        return _run(sys.argv[1:] if argv is None else argv)
    except BaseException as exc:
        if isinstance(exc, SystemExit):
            code = exc.code if isinstance(exc.code, int) else DENY_RC
            return DENY_RC if code == CLEAN_ALLOW_RC else code
        return emit_deny(
            f"[write-hook] BLOCKED: unexpected write gate error ({type(exc).__name__}) (rule:internal-error)."
        )


if __name__ == "__main__":
    sys.exit(main())
