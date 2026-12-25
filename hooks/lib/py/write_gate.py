"""Single-process PreToolUse Write|Edit self-protection gate (C01, C04, F02, F10, F12, F24, F25).

argv: <fleet_root>
Exit contract:
  10  verified allow (CLEAN_ALLOW_RC)
  2   denied (stderr + JSON already emitted)
  any other code must be treated as fail-closed deny (exit 2) by the shell wrapper.
"""
import errno
import os
import pwd
import stat
import sys
import time
import unicodedata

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
HARDLINK_SCAN_TIMEOUT_SEC = 3.5
HARDLINK_TOTAL_BUDGET_SEC = 4.0
_DEADLINE_CHECK_STRIDE = 128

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
    "CLAUDE.md",
    "plugins",
    "commands",
    "shell-snapshots",
    "skills",
})

CLAUDE_FILE_ENTRIES = frozenset({
    "settings.json",
    "settings.local.json",
    "CLAUDE.md",
})

# Symlink entry whose link itself must stay protected without turning its target
# (e.g. ~/.agents/skills) into a protected directory inode.
CLAUDE_SYMLINK_NOFOLLOW_ENTRIES = frozenset({"skills"})

_PRIORITY_WALK_NAMES = frozenset({"agents", "hooks", "commands", "rules", "config"})

HOME_PROTECTED_ENTRIES = frozenset({
    ".grok",
    ".codex",
    ".gitconfig",
    ".claude.json",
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

# Multi-segment protected directories relative to each home root.
HOME_MULTI_SEG_PROTECTED = (
    ("Library", "Python"),
    (".local", "bin"),
    (".local", "lib"),
)

ZDOT_PROTECTED_FILES = frozenset({
    ".zshrc",
    ".zshenv",
    ".zprofile",
    ".zlogin",
    ".zlogout",
})

class ResolutionError(Exception):
    pass


class HardlinkTimeoutError(ResolutionError):
    pass


def _cf(value):
    if sys.platform == "darwin":
        return unicodedata.normalize("NFD", unicodedata.normalize("NFD", value).casefold())
    return value


_FLEET_PROTECTED_DIRS_CF = frozenset(_cf(x) for x in FLEET_PROTECTED_DIRS)
_CLAUDE_PROTECTED_ENTRIES_CF = frozenset(_cf(x) for x in CLAUDE_PROTECTED_ENTRIES)
_HOME_PROTECTED_ENTRIES_CF = frozenset(_cf(x) for x in HOME_PROTECTED_ENTRIES)
_PRIORITY_WALK_NAMES_CF = frozenset(_cf(x) for x in _PRIORITY_WALK_NAMES)


def _is_devnull_sentinel(raw_value):
    if not raw_value or raw_value[-1].isspace() or not os.path.isabs(raw_value):
        return False
    norm = _lex_normalize_no_collapse(raw_value)
    if norm == os.devnull:
        return True
    try:
        return _strict_realpath(norm) == os.devnull
    except ResolutionError:
        return False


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
    if not raw_value or _is_devnull_sentinel(raw_value):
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


def _extra_protected_paths(home_roots, base_cwd):
    """Return additional protected dirs and files (XDG git config, GIT_CONFIG_GLOBAL, ZDOTDIR)."""
    extra_dirs = []
    extra_files = []

    xdg_env = os.environ.get("XDG_CONFIG_HOME", "")
    for xdg_real in _resolve_env_dir_candidates(xdg_env, base_cwd):
        xdg_git = os.path.join(xdg_real, "git")
        if xdg_git not in extra_dirs:
            extra_dirs.append(xdg_git)
    for hr in home_roots:
        default_xdg = os.path.join(hr, ".config", "git")
        if default_xdg not in extra_dirs:
            extra_dirs.append(default_xdg)

    git_global = os.environ.get("GIT_CONFIG_GLOBAL", "")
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


def _anchor_path_rule(path):
    """Anchor a possibly non-existent path at its deepest existing ancestor inode."""
    tail_parts = []
    cur = path
    while True:
        try:
            st = os.lstat(cur)
            ident = (st.st_dev, st.st_ino)
            break
        except FileNotFoundError:
            parent = os.path.dirname(cur)
            if parent == cur:
                return None
            tail_parts.append(os.path.basename(cur))
            cur = parent
        except NotADirectoryError as exc:
            raise ResolutionError(f"not a directory ancestor {cur}: {exc}")
        except OSError as exc:
            raise ResolutionError(f"cannot lstat ancestor {cur}: {exc}")
    tail_parts.reverse()
    return ident, tuple(_cf(p) for p in tail_parts)


def _add_anchored_rule(anchored_rules, path, follow=True):
    rule = _anchor_path_rule(path)
    if rule is not None:
        ident, tail = rule
        anchored_rules.setdefault(ident, set()).add(tail)
    if follow:
        # Also anchor the resolved destination (including dangling symlink targets)
        # while callers opt out for no-follow entries such as ~/.claude/skills (B1-H3).
        resolved = _strict_realpath(path)
        if resolved != path:
            res_rule = _anchor_path_rule(resolved)
            if res_rule is not None:
                res_ident, res_tail = res_rule
                anchored_rules.setdefault(res_ident, set()).add(res_tail)


def _collect_protected_ids(fleet_real, claude_roots, home_roots, extra_dirs, extra_files):
    fleet_id = _dev_ino_strict(fleet_real)
    claude_ids = set()
    home_ids = set()
    protected_dir_ids = set()
    protected_file_ids = set()
    anchored_rules = {}

    for name in FLEET_PROTECTED_DIRS:
        full = os.path.join(fleet_real, name)
        _add_anchored_rule(anchored_rules, full, follow=True)
        ident = _dev_ino_strict(full)
        if ident is not None:
            protected_dir_ids.add(ident)

    for p in (
        os.path.join(fleet_real, ".git", "config"),
        os.path.join(fleet_real, ".claude", "settings.json"),
        os.path.join(fleet_real, ".claude", "settings.local.json"),
        os.path.join(fleet_real, ".codex", "config.toml"),
    ):
        _add_anchored_rule(anchored_rules, p, follow=True)
        ident = _dev_ino_strict(p)
        if ident is not None:
            protected_file_ids.add(ident)

    for cr in claude_roots:
        cid = _dev_ino_strict(cr)
        if cid is not None:
            claude_ids.add(cid)
        for entry in CLAUDE_PROTECTED_ENTRIES:
            full = os.path.join(cr, entry)
            follow = entry not in CLAUDE_SYMLINK_NOFOLLOW_ENTRIES
            _add_anchored_rule(anchored_rules, full, follow=follow)
            ident = _dev_ino_strict(full, follow=follow)
            if ident is None:
                continue
            if entry in CLAUDE_FILE_ENTRIES:
                protected_file_ids.add(ident)
            else:
                protected_dir_ids.add(ident)

    for hr in home_roots:
        hid = _dev_ino_strict(hr)
        if hid is not None:
            home_ids.add(hid)
        for entry in HOME_PROTECTED_ENTRIES:
            full = os.path.join(hr, entry)
            _add_anchored_rule(anchored_rules, full)
            ident = _dev_ino_strict(full)
            if ident is None:
                continue
            if entry in (".grok", ".codex"):
                protected_dir_ids.add(ident)
            else:
                protected_file_ids.add(ident)
        for segs in HOME_MULTI_SEG_PROTECTED:
            full = os.path.join(hr, *segs)
            _add_anchored_rule(anchored_rules, full)
            ident = _dev_ino_strict(full)
            if ident is not None:
                protected_dir_ids.add(ident)
        for cfg_rel in (
            (".grok", "config.toml"),
            (".grok", "hooks", "agent-gates.json"),
            (".codex", "config.toml"),
            (".config", "git", "config"),
        ):
            full = os.path.join(hr, *cfg_rel)
            _add_anchored_rule(anchored_rules, full, follow=True)
            ident = _dev_ino_strict(full)
            if ident is not None:
                protected_file_ids.add(ident)

    for d in extra_dirs:
        _add_anchored_rule(anchored_rules, d)
        ident = _dev_ino_strict(d)
        if ident is not None:
            protected_dir_ids.add(ident)
    for f in extra_files:
        _add_anchored_rule(anchored_rules, f)
        ident = _dev_ino_strict(f)
        if ident is not None:
            protected_file_ids.add(ident)

    return fleet_id, claude_ids, home_ids, protected_dir_ids, protected_file_ids, anchored_rules


def _scan_dir_tree(
    roots,
    target_id,
    deadline,
    seen_root_ids,
    md_only=False,
    skip_dir_ids=None,
    completed_root_ids=None,
):
    """Unpruned, lstat-free os.scandir walker checking target_id by inode first (B1-H2/L2/L3, R2-B1-F04/F06)."""
    _, target_ino = target_id
    for root in roots:
        if time.monotonic() >= deadline:
            raise HardlinkTimeoutError("hard-link scan timed out")
        try:
            rst = os.stat(root)
        except (FileNotFoundError, NotADirectoryError):
            continue
        except OSError as exc:
            raise ResolutionError(f"cannot stat protected root {root}: {exc}")
        root_id = (rst.st_dev, rst.st_ino)
        if not stat.S_ISDIR(rst.st_mode):
            if root_id == target_id:
                return True
            if completed_root_ids is not None:
                completed_root_ids.add(root_id)
            continue
        if root_id in seen_root_ids:
            continue
        seen_root_ids.add(root_id)

        stack = [(root, True)]
        while stack:
            if time.monotonic() >= deadline:
                raise HardlinkTimeoutError("hard-link scan timed out")
            cur_dir, is_top = stack.pop()
            priority_dirs = []
            other_dirs = []
            try:
                with os.scandir(cur_dir) as it:
                    entry_count = 0
                    for entry in it:
                        entry_count += 1
                        if entry_count % _DEADLINE_CHECK_STRIDE == 0 and time.monotonic() >= deadline:
                            raise HardlinkTimeoutError("hard-link scan timed out")
                        if entry.is_symlink():
                            continue
                        if entry.is_dir(follow_symlinks=False):
                            if is_top and skip_dir_ids:
                                est = entry.stat(follow_symlinks=False)
                                if (est.st_dev, est.st_ino) in skip_dir_ids:
                                    continue
                            if _cf(entry.name) in _PRIORITY_WALK_NAMES_CF:
                                priority_dirs.append((entry.path, False))
                            else:
                                other_dirs.append((entry.path, False))
                            continue
                        if md_only and not _cf(entry.name).endswith(".md"):
                            continue
                        if entry.inode() == target_ino:
                            est = entry.stat(follow_symlinks=False)
                            if (est.st_dev, est.st_ino) == target_id:
                                return True
            except OSError as exc:
                raise ResolutionError(f"directory walk failed at {cur_dir}: {exc}")
            if other_dirs:
                stack.extend(other_dirs)
            if priority_dirs:
                stack.extend(priority_dirs)
        if completed_root_ids is not None:
            completed_root_ids.add(root_id)
    return False


def _hardlink_hits_protected(
    target_id, fleet_real, claude_roots, home_roots, extra_dirs, protected_file_ids, run_start=None
):
    if target_id in protected_file_ids:
        return True
    now = time.monotonic()
    deadline = now + HARDLINK_SCAN_TIMEOUT_SEC
    if run_start is not None:
        deadline = min(deadline, run_start + HARDLINK_TOTAL_BUDGET_SEC)
    seen_root_ids = set()

    # 1. Walk fleet protected directories first; record exact completed (st_dev, st_ino) set.
    step1_completed_ids = set()
    fleet_dirs = [os.path.join(fleet_real, name) for name in FLEET_PROTECTED_DIRS]
    if _scan_dir_tree(
        fleet_dirs, target_id, deadline, seen_root_ids, completed_root_ids=step1_completed_ids
    ):
        return True

    # 2. Match hard links to any *.md under fleet_real at any depth, skipping only Step 1 scanned inodes (R2-B1-F04).
    if _scan_dir_tree(
        [fleet_real], target_id, deadline, set(), md_only=True, skip_dir_ids=step1_completed_ids
    ):
        return True

    # 3. Walk all claude_roots protected subdirs; skip CLAUDE_SYMLINK_NOFOLLOW_ENTRIES only when symlink (R2-B1-F03).
    claude_dirs = []
    for cr in claude_roots:
        for entry in CLAUDE_PROTECTED_ENTRIES:
            if entry in CLAUDE_FILE_ENTRIES:
                continue
            full = os.path.join(cr, entry)
            if entry in CLAUDE_SYMLINK_NOFOLLOW_ENTRIES:
                try:
                    est = os.lstat(full)
                except (FileNotFoundError, NotADirectoryError):
                    continue
                except OSError as exc:
                    raise ResolutionError(f"cannot lstat {full}: {exc}")
                if stat.S_ISLNK(est.st_mode):
                    continue
            claude_dirs.append(full)
    if _scan_dir_tree(claude_dirs, target_id, deadline, seen_root_ids):
        return True

    # 4. Walk all home_roots (.grok, .codex, Library/Python, .local/bin, .local/lib) unpruned.
    home_dirs = []
    for hr in home_roots:
        home_dirs.append(os.path.join(hr, ".grok"))
        home_dirs.append(os.path.join(hr, ".codex"))
        for segs in HOME_MULTI_SEG_PROTECTED:
            home_dirs.append(os.path.join(hr, *segs))
    if _scan_dir_tree(home_dirs, target_id, deadline, seen_root_ids):
        return True

    # 5. Walk extra_dirs (XDG git config dirs, $HOME before pw_dir).
    return _scan_dir_tree(extra_dirs, target_id, deadline, seen_root_ids)


def _lexical_hits_protected(path, fleet_real, claude_roots, home_roots, extra_dirs, extra_files):
    if _matches_prefix(path, fleet_real) and _cf(os.path.basename(path)).endswith(".md"):
        return True
    for name in FLEET_PROTECTED_DIRS:
        if _matches_prefix(path, os.path.join(fleet_real, name)):
            return True
    for cr in claude_roots:
        for entry in CLAUDE_PROTECTED_ENTRIES:
            if _matches_prefix(path, os.path.join(cr, entry)):
                return True
    for hr in home_roots:
        for entry in HOME_PROTECTED_ENTRIES:
            if _matches_prefix(path, os.path.join(hr, entry)):
                return True
        for segs in HOME_MULTI_SEG_PROTECTED:
            if _matches_prefix(path, os.path.join(hr, *segs)):
                return True
    for d in extra_dirs:
        if _matches_prefix(path, d):
            return True
    for f in extra_files:
        if _matches_prefix(path, f):
            return True
    return False


def _ancestor_inode_hits_protected(
    candidate, fleet_id, claude_ids, home_ids, protected_dir_ids, protected_file_ids, anchored_rules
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
            rel_cf = tuple(_cf(p) for p in rel_parts)
            rules = anchored_rules.get(ident)
            if rules:
                for rule_tail in rules:
                    if not rule_tail or (
                        len(rel_cf) >= len(rule_tail) and rel_cf[: len(rule_tail)] == rule_tail
                    ):
                        return True
            if fleet_id is not None and ident == fleet_id and rel_parts:
                if _cf(rel_parts[0]) in _FLEET_PROTECTED_DIRS_CF:
                    return True
                if _cf(rel_parts[-1]).endswith(".md"):
                    return True
            if ident in claude_ids and rel_parts:
                if _cf(rel_parts[0]) in _CLAUDE_PROTECTED_ENTRIES_CF:
                    return True
            if ident in home_ids and rel_parts:
                first = _cf(rel_parts[0])
                if first in _HOME_PROTECTED_ENTRIES_CF:
                    return True
                if (
                    len(rel_parts) >= 2
                    and first == ".claude"
                    and _cf(rel_parts[1]) in _CLAUDE_PROTECTED_ENTRIES_CF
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


def _is_protected(
    visited_paths,
    target,
    fleet_real,
    claude_roots,
    home_roots,
    extra_dirs,
    extra_files,
    run_start=None,
):
    # Step 7a: evaluate EVERY visited path (catches intermediate protected
    # namespaces and outward symlinks sitting inside protected trees, H03).
    for cand in visited_paths:
        if _lexical_hits_protected(cand, fleet_real, claude_roots, home_roots, extra_dirs, extra_files):
            return True

    # Step 7b: APFS firmlink & ancestor (st_dev, st_ino) + relative tail check
    # on EVERY visited path (checking symlink inodes, intermediate namespaces,
    # and non-existent env-configured control-plane targets, B2/B1-H3/H4).
    fleet_id, claude_ids, home_ids, protected_dir_ids, protected_file_ids, anchored_rules = (
        _collect_protected_ids(fleet_real, claude_roots, home_roots, extra_dirs, extra_files)
    )
    for cand in visited_paths:
        if _ancestor_inode_hits_protected(
            cand,
            fleet_id,
            claude_ids,
            home_ids,
            protected_dir_ids,
            protected_file_ids,
            anchored_rules,
        ):
            return True

    # Step 7c: complete unpruned hard-link scan over all protected trees when
    # target exists with st_nlink > 1 (fails closed on timeout/unreadable dir).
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
            home_roots,
            extra_dirs,
            protected_file_ids,
            run_start=run_start,
        ):
            return True

    return False


def _run(argv):
    run_start = time.monotonic()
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

    home_is_devnull = _is_devnull_sentinel(home)
    default_claude_home = "" if home_is_devnull else os.path.join(home, ".claude")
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
        home_roots = []
        if not home_is_devnull:
            home_roots.append(_strict_realpath(home))
        try:
            pw_dir = pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            pw_dir = ""
        if pw_dir and os.path.isabs(pw_dir) and not _is_devnull_sentinel(pw_dir):
            pw_real = _strict_realpath(pw_dir)
            if pw_real not in home_roots:
                home_roots.append(pw_real)
        if not home_roots:
            write_audit_log(claude_home, "write", agent, session_id, "env-home", "deny")
            return emit_deny(
                "[write-hook] BLOCKED: HOME and passwd directory resolve to /dev/null — cannot evaluate Write/Edit protection (rule:env-home)."
            )
        claude_roots = []
        raw_claude_env = os.environ.get("CLAUDE_CONFIG_DIR", "")
        for rc_path in _resolve_env_dir_candidates(raw_claude_env, base_cwd):
            if rc_path not in claude_roots:
                claude_roots.append(rc_path)
        for hr in home_roots:
            rc_path = _strict_realpath(os.path.join(hr, ".claude"))
            if rc_path not in claude_roots:
                claude_roots.append(rc_path)
        extra_dirs, extra_files = _extra_protected_paths(home_roots, base_cwd)
        protected = _is_protected(
            visited_paths,
            target,
            fleet_real,
            claude_roots,
            home_roots,
            extra_dirs,
            extra_files,
            run_start=run_start,
        )
    except HardlinkTimeoutError:
        write_audit_log(claude_home, "write", agent, session_id, "hardlink-timeout", "deny")
        return emit_deny(
            "[write-hook] BLOCKED: hard-link verification timed out before completing protected-tree scan (rule:hardlink-timeout)."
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
