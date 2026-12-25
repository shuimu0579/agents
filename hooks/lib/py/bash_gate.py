"""Single-process PreToolUse Bash gate (C01, C05, C09, F01-F03, F05, F08, F11, F12, F24-F26, F33).

Reads runtime policy from `config/agent-contract.tsv` and `config/cli-routes.tsv`
via shared strict validator `hooks/lib/py/policy.py`.
argv: <fleet_root>
Exit contract:
  10  verified allow or out-of-scope abstain (CLEAN_ALLOW_RC)
  2   denied (stderr + JSON already emitted)
  any other code must be treated as fail-closed deny (exit 2) by the shell wrapper.
"""
import os
import re
import stat
import sys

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
from policy import PolicyError, load_contract, load_routes  # noqa: E402

MAX_COMMAND_BYTES = 16384
PORTABLE_WRAPPER = "~/.claude/agents/tools/agent-cli.sh"
PROHIBITED_CHARS = frozenset("\n\r;&|<>`$(){}")
GLOB_CHARS = frozenset("*?[")
PRUNED_SCAN_DIRS = frozenset({".git", ".tokenize", ".cc-suite", ".claude"})
ROOT_EXEMPT_MD = frozenset({"agents.md", "claude.md"})

PYTEST_BUNDLED_RE = re.compile(r"^-[qvxsl]*[co]")
_CARGO_SHORT_VAL_OPTS = frozenset({"p", "F", "j"})
GIT_BUILTIN_STRATEGIES = frozenset({"ort", "recursive", "resolve", "octopus", "ours", "subtree"})
GIT_PULL_ALLOWED_REBASE_VALS = frozenset({"false", "true", "merges"})
GIT_UNTRACKED_MODES = frozenset({"no", "normal", "all"})
# Subcommand-specific Git short/long option arity (R2-B1-F01, R2-B1-F02, R2-B1-F10).
_GIT_SHORT_VAL_OPTS = {
    "commit": frozenset({"m", "F", "t"}),
    "merge": frozenset({"m", "F", "s", "X"}),
    "rebase": frozenset({"s", "X", "x"}),
    "pull": frozenset({"s", "X", "o"}),
    "clone": frozenset({"o", "b", "u", "j"}),
    "push": frozenset({"o"}),
    "cherry-pick": frozenset({"m", "X"}),
    "revert": frozenset({"m", "X"}),
    "checkout": frozenset({"b", "B"}),
    "switch": frozenset(),
    "branch": frozenset({"u"}),
    "tag": frozenset({"m", "F", "u"}),
    "stash": frozenset({"m"}),
    "fetch": frozenset({"o", "j"}),
    "restore": frozenset({"s"}),
    "clean": frozenset({"e"}),
    "init": frozenset({"b"}),
    "log": frozenset({"n", "L", "S", "G", "I", "l", "O"}),
    "diff": frozenset({"S", "G", "L", "I", "l", "O"}),
    "show": frozenset({"S", "G", "L", "I", "l", "O"}),
}
_GIT_SHORT_OPTARG_OPTS = {
    "commit": frozenset({"u", "S", "U"}),
    "status": frozenset({"u", "M"}),
    "diff": frozenset({"U", "M", "B", "X"}),
    "log": frozenset({"U", "M", "B", "X"}),
    "show": frozenset({"U", "M", "B", "X"}),
    "pull": frozenset({"r", "S", "j"}),
    "rebase": frozenset({"r", "S"}),
    "merge": frozenset({"S"}),
    "cherry-pick": frozenset({"S"}),
    "revert": frozenset({"S"}),
    "tag": frozenset({"n"}),
    "checkout": frozenset({"U", "t"}),
    "restore": frozenset({"U"}),
    "switch": frozenset({"t"}),
    "branch": frozenset({"t"}),
}
_GIT_SHORT_DENIED_GLOBAL = frozenset({"c", "C"})
_GIT_SHORT_DENIED_OPTS = {
    "rebase": frozenset({"i", "x"}),
    "clone": frozenset({"u", "c"}),
    "push": frozenset({"f", "d"}),
    "commit": frozenset({"n"}),
}


def _git_long_specs(none=(), opt_eq=(), eq_only=(), req=(), include_common=True):
    spec = {}
    if include_common:
        spec["--quiet"] = "none"
        spec["--verbose"] = "none"
    for opt in none:
        spec[opt] = "none"
    for opt in opt_eq:
        spec[opt] = "opt_eq"
    for opt in eq_only:
        spec[opt] = "eq_only"
    for opt in req:
        spec[opt] = "req"
    return spec
_FILE_ALLOWED_OPTS = frozenset({
    "-b", "--brief", "-i", "--mime", "--mime-type", "--mime-encoding",
    "-L", "--dereference", "-h", "--no-dereference", "-z", "--uncompress",
    "-k", "--keep-going", "-N", "--no-pad", "-p", "--preserve-date",
    "-s", "--special-files", "-0", "--print0", "--extension",
})
_FILE_BUNDLED_ALLOWED_RE = re.compile(r"^-[biLhzknNp0s]+$")
_MAKE_NOARG_OPTS = frozenset({
    "-n", "--just-print", "--dry-run", "--recon",
    "-s", "--silent", "--quiet",
    "-k", "--keep-going",
    "-B", "--always-make",
    "-i", "--ignore-errors",
    "-w", "--print-directory", "--no-print-directory",
    "--warn-undefined-variables",
    "-r", "--no-builtin-rules",
    "-R", "--no-builtin-variables",
})
_MAKE_JOBS_INLINE_RE = re.compile(r"^(?:-j|--jobs=)[1-9][0-9]*$")
_MAKE_POS_INT_RE = re.compile(r"^[1-9][0-9]*$")
# Split build flags (no `test.` prefix in Go) from test flags (optional `test.` prefix) (B1-H6, B1-M3).
_GO_BUILD_NOARG_OPTS = frozenset({"a", "n", "x", "race", "json", "cover"})
_GO_BUILD_VAL_OPTS = frozenset({"tags", "p", "covermode", "coverpkg", "vet", "mod"})
_GO_TEST_NOARG_OPTS = frozenset({"v", "short", "failfast", "benchmem", "fullpath"})
_GO_TEST_VAL_OPTS = frozenset({
    "run", "skip", "count", "timeout", "bench", "benchtime",
    "parallel", "cpu", "list",
})
_GO_SHUFFLE_INT_RE = re.compile(r"^[+-]?[0-9]+$")
_INT64_MIN = -(1 << 63)
_INT64_MAX = (1 << 63) - 1
_PYTEST_COV_REPORT_TYPES = frozenset({"term", "term-missing", "annotate", "html", "xml", "json", "lcov"})
_PYTEST_TERM_MODS = frozenset({"skip-covered", "skip-empty"})
MAX_FRONTMATTER_BYTES = 256 * 1024
UNITTEST_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_.]*$")

READ_CMDS = frozenset({"ls", "cat", "head", "tail", "wc", "grep", "stat", "pwd", "which"})
GIT_READONLY_SUBS = frozenset({"status", "diff", "log", "show", "rev-parse"})
GIT_WRITE_SUBS = frozenset({
    "status", "diff", "log", "show", "rev-parse",
    "add", "commit", "branch", "checkout", "switch", "merge", "rebase",
    "stash", "pull", "fetch", "push", "tag", "restore", "reset", "clean",
    "rm", "mv", "cherry-pick", "revert", "remote", "reflog", "gc", "prune",
    "init", "clone",
})

# Single source of truth for per-subcommand Git long options and arities (H07, R2-B1-F01/F02).
# Prevents git's unique-prefix long-option abbreviation and wrong option arity from bypassing deny lists.
# Arity kinds:
#   "none"    switch/action; rejects '=val' and never consumes the next token.
#   "opt_eq"  optional attached '=val'; never consumes the next token.
#   "eq_only" requires '=val'; never consumes the next token.
#   "req"     requires '=val' or the next token.
GIT_LONG_OPT_SPECS = {
    "status": _git_long_specs(
        none=(
            "--short", "--branch", "--long", "--ahead-behind", "--no-ahead-behind",
            "--renames", "--no-renames", "--no-column",
        ),
        opt_eq=("--porcelain", "--ignored", "--untracked-files", "--find-renames", "--column"),
    ),
    "diff": _git_long_specs(
        none=(
            "--cached", "--staged", "--shortstat", "--numstat", "--summary",
            "--name-only", "--name-status", "--no-color", "--patch", "--no-patch",
            "--ignore-all-space", "--ignore-space-change", "--ignore-blank-lines",
            "--check", "--binary", "--exit-code", "--compact-summary",
            "--no-ext-diff", "--no-textconv",
        ),
        opt_eq=(
            "--stat", "--color", "--unified", "--abbrev", "--relative",
            "--find-renames", "--find-copies", "--word-diff",
        ),
        req=("--diff-filter",),
    ),
    "log": _git_long_specs(
        none=(
            "--oneline", "--shortstat", "--numstat", "--name-only", "--name-status",
            "--graph", "--no-decorate", "--all", "--branches", "--tags", "--remotes",
            "--invert-grep", "--regexp-ignore-case", "--fixed-strings",
            "--abbrev-commit", "--no-abbrev-commit", "--first-parent", "--merges",
            "--no-merges", "--reverse", "--patch", "--no-patch", "--follow",
            "--no-color", "--no-ext-diff", "--no-textconv",
        ),
        opt_eq=("--stat", "--decorate", "--pretty", "--color"),
        eq_only=("--format",),
        req=(
            "--max-count", "--skip", "--since", "--after", "--until", "--before",
            "--author", "--committer", "--grep", "--date", "--decorate-refs",
        ),
    ),
    "show": _git_long_specs(
        none=(
            "--shortstat", "--numstat", "--name-only", "--name-status", "--oneline",
            "--no-color", "--patch", "--no-patch", "--abbrev-commit",
            "--no-abbrev-commit", "--summary", "--no-ext-diff", "--no-textconv",
        ),
        opt_eq=("--stat", "--pretty", "--color", "--unified"),
        eq_only=("--format",),
    ),
    "rev-parse": _git_long_specs(
        none=(
            "--symbolic", "--symbolic-full-name", "--show-toplevel", "--show-prefix",
            "--show-cdup", "--is-inside-work-tree", "--is-inside-git-dir",
            "--is-bare-repository", "--verify", "--quiet", "--git-common-dir",
            "--absolute-git-dir",
        ),
        opt_eq=("--short", "--abbrev-ref"),
        include_common=False,
    ),
    "add": _git_long_specs(
        none=(
            "--all", "--update", "--dry-run", "--patch", "--force",
            "--intent-to-add", "--ignore-errors", "--ignore-missing",
            "--renormalize", "--no-all",
        ),
    ),
    "commit": _git_long_specs(
        none=(
            "--all", "--amend", "--no-edit", "--allow-empty", "--allow-empty-message",
            "--dry-run", "--short", "--branch", "--porcelain", "--long", "--signoff",
            "--reset-author", "--status", "--no-status", "--only", "--include",
        ),
        req=(
            "--message", "--reuse-message", "--reedit-message", "--fixup",
            "--squash", "--author", "--date",
        ),
    ),
    "branch": _git_long_specs(
        none=(
            "--all", "--remotes", "--list", "--show-current", "--create-reflog",
            "--no-track", "--unset-upstream", "--no-color", "--copy", "--move",
            "--delete", "--force",
        ),
        opt_eq=("--track", "--color", "--merged", "--no-merged", "--contains", "--no-contains"),
        req=("--set-upstream-to", "--sort", "--format", "--points-at"),
    ),
    "checkout": _git_long_specs(
        none=(
            "--no-track", "--detach", "--force", "--ours", "--theirs", "--merge",
            "--patch", "--guess", "--no-guess", "--ignore-other-worktrees",
        ),
        opt_eq=("--track",),
        req=("--conflict", "--orphan"),
    ),
    "switch": _git_long_specs(
        none=(
            "--detach", "--guess", "--no-guess", "--force", "--discard-changes",
            "--merge", "--no-track", "--ignore-other-worktrees",
        ),
        opt_eq=("--track",),
        req=("--create", "--force-create", "--conflict", "--orphan"),
    ),
    "merge": _git_long_specs(
        none=(
            "--no-ff", "--ff", "--ff-only", "--squash", "--commit", "--no-commit",
            "--edit", "--no-edit", "--abort", "--continue", "--quit",
            "--allow-unrelated-histories", "--no-log", "--stat", "--no-stat", "--verify",
        ),
        opt_eq=("--log",),
        req=("--message", "--strategy", "--strategy-option"),
    ),
    "rebase": _git_long_specs(
        none=(
            "--abort", "--continue", "--skip", "--quit", "--autostash",
            "--no-autostash", "--autosquash", "--no-autosquash",
            "--committer-date-is-author-date", "--ignore-date", "--keep-empty",
            "--no-keep-empty", "--reapply-cherry-picks", "--stat", "--no-stat",
            "--update-refs",
        ),
        opt_eq=("--rebase-merges",),
        req=("--onto", "--strategy", "--strategy-option"),
    ),
    "stash": _git_long_specs(
        none=(
            "--include-untracked", "--all", "--keep-index", "--no-keep-index",
            "--staged", "--patch", "--index",
        ),
        req=("--message",),
    ),
    "pull": _git_long_specs(
        none=(
            "--no-rebase", "--ff", "--ff-only", "--no-ff", "--squash", "--commit",
            "--no-commit", "--edit", "--no-edit", "--autostash", "--no-autostash",
            "--tags", "--no-tags", "--prune", "--all", "--stat", "--no-stat",
            "--verify", "--allow-unrelated-histories",
        ),
        opt_eq=("--rebase",),
        req=("--depth", "--strategy", "--strategy-option"),
    ),
    "fetch": _git_long_specs(
        none=(
            "--all", "--append", "--dry-run", "--tags", "--no-tags", "--prune",
            "--prune-tags", "--unshallow", "--prefetch", "--force", "--keep",
            "--multiple", "--set-upstream", "--refetch",
        ),
        req=("--depth", "--deepen", "--jobs"),
    ),
    "push": _git_long_specs(
        none=(
            "--all", "--tags", "--follow-tags", "--no-tags", "--set-upstream",
            "--dry-run", "--porcelain", "--atomic", "--force-if-includes", "--no-signed",
        ),
        opt_eq=("--force-with-lease", "--signed"),
    ),
    "tag": _git_long_specs(
        none=(
            "--annotate", "--sign", "--list", "--verify", "--no-color",
            "--force", "--delete",
        ),
        opt_eq=("--color", "--merged", "--no-merged", "--contains", "--no-contains", "--points-at"),
        req=("--message", "--sort", "--format"),
    ),
    "restore": _git_long_specs(
        none=(
            "--staged", "--worktree", "--ours", "--theirs", "--merge", "--patch",
            "--overlay", "--no-overlay",
        ),
        req=("--source", "--conflict"),
    ),
    "reset": _git_long_specs(none=("--soft", "--mixed", "--hard", "--merge", "--keep", "--patch")),
    "clean": _git_long_specs(none=("--dry-run", "--force", "--interactive"), req=("--exclude",)),
    "rm": _git_long_specs(none=("--cached", "--dry-run", "--force", "--ignore-unmatch")),
    "mv": _git_long_specs(none=("--dry-run", "--force")),
    "cherry-pick": _git_long_specs(
        none=(
            "--abort", "--continue", "--skip", "--quit", "--no-commit", "--edit",
            "--signoff", "--ff", "--allow-empty", "--record-origin",
        ),
        req=("--mainline", "--strategy", "--strategy-option"),
    ),
    "revert": _git_long_specs(
        none=(
            "--abort", "--continue", "--skip", "--quit", "--no-commit", "--edit",
            "--no-edit", "--signoff",
        ),
        req=("--mainline", "--strategy", "--strategy-option"),
    ),
    "remote": _git_long_specs(none=("--tags", "--no-tags", "--prune", "--dry-run")),
    "reflog": _git_long_specs(none=("--all", "--stale-fix", "--dry-run"), req=("--expire",)),
    "gc": _git_long_specs(none=("--aggressive", "--auto", "--keep-largest-pack"), opt_eq=("--prune",)),
    "prune": _git_long_specs(none=("--dry-run",), req=("--expire",)),
    "init": _git_long_specs(none=("--bare",), opt_eq=("--shared",), req=("--initial-branch",)),
    "clone": _git_long_specs(
        none=(
            "--bare", "--mirror", "--single-branch", "--no-single-branch",
            "--shallow-submodules", "--no-tags", "--dissociate", "--sparse",
        ),
        opt_eq=("--recursive", "--recurse-submodules"),
        req=("--branch", "--depth", "--origin", "--filter"),
    ),
}
GIT_ALLOWED_LONG_OPTS = {sub: frozenset(specs.keys()) for sub, specs in GIT_LONG_OPT_SPECS.items()}

MAKE_TARGETS = frozenset({"test", "tests", "check", "lint", "build"})
PKG_RUNNERS = frozenset({"npm", "pnpm", "yarn", "bun"})
PKG_RUN_SCRIPTS = frozenset({"test", "tests", "lint", "typecheck", "check", "build"})
ESCAPE_TOKENS = frozenset({"curl", "wget", "nc", "ncat", "fetch", "eval"})
WRAPPER_LAUNCHERS = frozenset({"env", "sudo", "xargs", "nohup", "command", "exec", "time"})
INDIRECT_ESCAPE_TOKENS = frozenset({"curl", "wget", "nc", "ncat", "eval"})


def _cf(value):
    return value.casefold() if sys.platform == "darwin" else value


def _dev_ino(path):
    try:
        st = os.stat(path)
    except OSError:
        return None
    return (st.st_dev, st.st_ino)


def _observe_attribution(agent):
    shown = "<absent>" if not agent else sanitize_token(agent)
    try:
        sys.stderr.write(f"[bash-hook] attribution agent_type={shown}\n")
        sys.stderr.flush()
    except OSError:
        pass


def _tokenize(text):
    """O(N) simple-command tokenizer; rejects metacharacters and unquoted globs (F01)."""
    if any(ch in PROHIBITED_CHARS for ch in text):
        return None
    argv = []
    state = "plain"
    word = []
    started = False
    tilde_word = False
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if state == "single":
            if c == "'":
                state = "plain"
            else:
                word.append(c)
        elif state == "double":
            if c == '"':
                state = "plain"
            elif c == "\\":
                if i + 1 >= n:
                    return None
                nxt = text[i + 1]
                if nxt in ('"', "\\"):
                    word.append(nxt)
                    i += 1
                else:
                    word.append("\\")
            else:
                word.append(c)
        else:
            if c in (" ", "\t"):
                if started:
                    tok = "".join(word)
                    if tilde_word and tok != PORTABLE_WRAPPER:
                        return None
                    if len(argv) == 1 and argv[0] == "bash" and not tilde_word and tok.startswith("~/"):
                        return None
                    argv.append(tok)
                    word = []
                    tilde_word = False
                    started = False
            elif c == "'":
                if tilde_word:
                    return None
                state = "single"
                started = True
            elif c == '"':
                if tilde_word:
                    return None
                state = "double"
                started = True
            elif c == "\\":
                if tilde_word or i + 1 >= n:
                    return None
                nxt = text[i + 1]
                if nxt in PROHIBITED_CHARS:
                    return None
                word.append(nxt)
                started = True
                i += 1
            elif c == "~":
                if not started:
                    if len(argv) == 1 and argv[0] == "bash":
                        tilde_word = True
                        word.append("~")
                        started = True
                    else:
                        return None
                else:
                    word.append("~")
            elif c == "#":
                if not started:
                    return None
                word.append("#")
            elif c in GLOB_CHARS:
                return None
            else:
                word.append(c)
                started = True
        i += 1

    if state != "plain":
        return None
    if started:
        tok = "".join(word)
        if tilde_word and tok != PORTABLE_WRAPPER:
            return None
        if len(argv) == 1 and argv[0] == "bash" and not tilde_word and tok.startswith("~/"):
            return None
        argv.append(tok)
    if not argv or not argv[0]:
        return None
    return argv


def _has_parent_segment(path):
    return ".." in path.split("/")


def _is_relative_path(path):
    return bool(path) and not path.startswith("/") and not path.startswith("-") and not _has_parent_segment(path)


def _raise_walk_error(err):
    raise err


def _has_agent_frontmatter(path):
    """Return True iff file starts with YAML frontmatter containing top-level name and description."""
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(path, flags)
    except OSError:
        return True
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return False
        chunks = []
        total = 0
        hit_cap = False
        while total < MAX_FRONTMATTER_BYTES:
            try:
                chunk = os.read(fd, min(65536, MAX_FRONTMATTER_BYTES - total))
            except BlockingIOError:
                return True
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        else:
            hit_cap = True
    except OSError:
        return True
    finally:
        os.close(fd)
    raw = b"".join(chunks)
    text = raw.decode("utf-8", errors="replace")
    lines = text.splitlines()
    if not lines or lines[0].rstrip() != "---":
        return False
    has_name = False
    has_desc = False
    closed = False
    for line in lines[1:]:
        s = line.rstrip()
        if s == "---":
            closed = True
            break
        if s.startswith(" ") or s.startswith("\t") or s.lstrip().startswith("#") or not s.strip():
            continue
        if ":" in s:
            key = s.split(":", 1)[0].strip().strip("'\"")
            if key == "name":
                has_name = True
            elif key == "description":
                has_desc = True
    if not closed and hit_cap:
        return True
    return closed and has_name and has_desc


def _recursive_agent_md_exists(fleet_root, agent):
    """Check whether <agent>.md exists as a fleet definition under fleet_root (F02, F33, H11).

    Returns True (found), False (confirmed absent), or "error" (walk failed -> fail closed).
    Root AGENTS.md/CLAUDE.md are excluded; subdirectory files require agent frontmatter.
    """
    if not agent or "/" in agent or "\\" in agent or ".." in agent or "\x00" in agent:
        return False
    fleet_real = os.path.realpath(fleet_root)
    target = _cf(f"{agent}.md")
    try:
        for dirpath, dirnames, filenames in os.walk(
            fleet_real, followlinks=False, onerror=_raise_walk_error
        ):
            dirnames[:] = [d for d in dirnames if d not in PRUNED_SCAN_DIRS]
            is_root = dirpath == fleet_real
            for name in filenames:
                name_cf = _cf(name)
                if name_cf != target:
                    continue
                if is_root:
                    if name.casefold() in ROOT_EXEMPT_MD:
                        continue
                    return True
                if _has_agent_frontmatter(os.path.join(dirpath, name)):
                    return True
    except OSError:
        return "error"
    return False


def _prompt_valid(prompt):
    trimmed = prompt.lstrip()
    if not trimmed:
        return False
    return not trimmed.startswith("-") and not trimmed.startswith("/")


def _verify_cli_wrapper_path(fleet_root, path_arg):
    """Verify wrapper path has no symlink ancestors, nlink==1, and exact tools/ parent (C05)."""
    root_real = os.path.realpath(fleet_root)
    tools_dir = os.path.join(root_real, "tools")
    expected = os.path.join(tools_dir, "agent-cli.sh")

    if path_arg == PORTABLE_WRAPPER:
        home = os.environ.get("HOME", "")
        if not home or not os.path.isabs(home):
            return False
        path_arg = os.path.join(home, ".claude", "agents", "tools", "agent-cli.sh")

    if not os.path.isabs(path_arg):
        return False
    if os.path.islink(root_real) or os.path.islink(tools_dir) or os.path.islink(expected):
        return False
    try:
        est = os.lstat(expected)
        pst = os.lstat(path_arg)
    except OSError:
        return False
    if not stat.S_ISREG(est.st_mode) or not stat.S_ISREG(pst.st_mode):
        return False
    if est.st_nlink != 1 or pst.st_nlink != 1:
        return False
    if os.path.realpath(expected) != expected:
        return False

    current = path_arg
    while True:
        if os.path.islink(current):
            return False
        parent = os.path.dirname(current)
        if parent == current:
            break
        current = parent

    parent_dir = os.path.dirname(path_arg)
    grandparent_dir = os.path.dirname(parent_dir)
    try:
        return (
            os.path.samefile(path_arg, expected)
            and os.path.samefile(parent_dir, tools_dir)
            and os.path.samefile(grandparent_dir, root_real)
        )
    except OSError:
        return False


def _is_agent_cli(fleet_root, routes, argv, caller):
    """Single wrapper validation entry with explicit caller and pre-validated routes (F05, F26)."""
    if len(argv) < 4 or argv[0] != "bash":
        return False
    path, role = argv[1], argv[2]
    if not fleet_root or not path or not role or not caller:
        return False
    if path != PORTABLE_WRAPPER and not (path.startswith("/") and path.endswith("/tools/agent-cli.sh")):
        return False
    if _has_parent_segment(path):
        return False
    if role != caller or role not in routes:
        return False
    prompt_args = argv[3:]
    for arg in prompt_args:
        if arg.startswith("-"):
            return False
    if not _prompt_valid(" ".join(prompt_args)):
        return False
    return _verify_cli_wrapper_path(fleet_root, path)


def _is_destructive(argv):
    if not argv:
        return False
    head = argv[0]
    if head in ("rm", "dd", "mkfs") or head.startswith("mkfs."):
        return True
    if head == "git" and len(argv) >= 2 and argv[1] in ("push", "reset", "clean"):
        return True
    if head == "chmod" and len(argv) >= 2 and argv[1] == "777":
        return True
    return False


def _is_network_or_escape(argv):
    if not argv:
        return False
    head = argv[0]
    # Check escape tokens at executable position (allows `git fetch` per H15).
    if head in ESCAPE_TOKENS:
        return True
    if head in WRAPPER_LAUNCHERS:
        for arg in argv[1:]:
            if arg in INDIRECT_ESCAPE_TOKENS:
                return True
    for arg in argv:
        if arg.startswith("/dev/tcp"):
            return True
    for i in range(len(argv) - 1):
        cur, nxt = argv[i], argv[i + 1]
        if cur in ("bash", "sh") and nxt.startswith("-c"):
            return True
        if cur in ("python", "python3", "perl", "ruby", "node") and nxt.startswith("-e"):
            return True
    return False


def _is_package_install(argv):
    for i in range(len(argv) - 1):
        if argv[i] in PKG_RUNNERS and argv[i + 1] in ("install", "add", "i"):
            return True
    return False


def _file_cmd_allowed(args):
    """Allow `file` only with explicitly safe inspection options (blocks abbreviated long opts)."""
    for arg in args:
        if arg == "--":
            break
        if not arg.startswith("-") or arg == "-":
            continue
        if arg in _FILE_ALLOWED_OPTS or _FILE_BUNDLED_ALLOWED_RE.match(arg):
            continue
        return False
    return True


def _is_read_cmd(argv):
    head = argv[0]
    if head in READ_CMDS:
        return True
    if head == "file":
        return _file_cmd_allowed(argv[1:])
    if head == "rg":
        for arg in argv[1:]:
            if arg in ("--pre", "--hostname-bin") or arg.startswith("--pre=") or arg.startswith("--hostname-bin="):
                return False
        return True
    if head == "command" and len(argv) >= 2 and argv[1] == "-v":
        return True
    return False


def _git_option_denied(arg):
    if arg in (
        "-c", "-C", "--config-env", "--config", "--template",
        "--separate-git-dir", "--exec-path", "--git-dir", "--work-tree",
        "--paginate", "--output", "--ext-diff", "--textconv", "--no-index",
    ):
        return True
    if arg.startswith(("-c", "-C")):
        return True
    for pref in (
        "--config-env=", "--config=", "--template=", "--separate-git-dir=",
        "--exec-path=", "--git-dir=", "--work-tree=", "--output=",
    ):
        if arg.startswith(pref):
            return True
    return False


def _git_write_arg_denied(sub, arg):
    for exact in ("--exec", "--upload-pack", "--receive-pack", "--tree-filter", "--index-filter"):
        if arg == exact or arg.startswith(exact + "="):
            return True
    if sub == "push":
        if arg in ("--force", "--mirror", "--delete", "--prune") or arg.startswith("--delete="):
            return True
    return False


def _git_consume_short(sub, arg, argv, i, n, check_write_rules=False):
    """Parse a bundled short-option token with subcommand-specific arity.

    Returns (allowed, next_i). Stops scanning once a value-taking or optional-
    attached-value option is hit so attached values (e.g. -Xours, -mnice,
    -btopic, -uno, -U3) are not misread as subsequent flags, and never consumes
    argv[i] for optional-attached options (R2-B1-F01, R2-B1-F10).
    """
    val_opts = _GIT_SHORT_VAL_OPTS.get(sub, frozenset())
    optarg_opts = _GIT_SHORT_OPTARG_OPTS.get(sub, frozenset())
    denied_opts = _GIT_SHORT_DENIED_GLOBAL | (
        _GIT_SHORT_DENIED_OPTS.get(sub, frozenset()) if check_write_rules else frozenset()
    )
    k = 1
    length = len(arg)
    while k < length:
        ch = arg[k]
        if ch in denied_opts:
            return False, i
        if check_write_rules and sub in ("merge", "rebase", "pull") and ch == "s":
            tail = arg[k + 1 :]
            if tail:
                # Git short-option grammar keeps a leading '=' as part of the value (-s=ort != ort).
                val = tail
            else:
                if i >= n:
                    return False, i
                val = argv[i]
                i += 1
            if val not in GIT_BUILTIN_STRATEGIES:
                return False, i
            return True, i
        if ch in optarg_opts:
            tail = arg[k + 1 :]
            if tail:
                if sub == "pull" and ch == "r":
                    # Git rejects -r=merges; keep leading '=' intact.
                    if tail not in GIT_PULL_ALLOWED_REBASE_VALS:
                        return False, i
                elif sub in ("commit", "status") and ch == "u":
                    if tail not in GIT_UNTRACKED_MODES:
                        return False, i
            return True, i
        if ch in val_opts:
            if k + 1 < length:
                return True, i
            if i >= n:
                return False, i
            return True, i + 1
        k += 1
    return True, i


def _is_git_cmd(argv, write_allowed=False):
    if len(argv) < 2:
        return False
    sub = argv[1]
    allowed_subs = GIT_WRITE_SUBS if write_allowed else GIT_READONLY_SUBS
    if sub not in allowed_subs:
        return False
    specs = GIT_LONG_OPT_SPECS.get(sub, {})
    opts_done = False
    i = 2
    n = len(argv)
    while i < n:
        arg = argv[i]
        i += 1
        if not opts_done and arg == "--":
            opts_done = True
            continue
        if opts_done:
            if write_allowed and sub == "push" and arg.startswith(("+", ":")):
                return False
            continue
        if _git_option_denied(arg) or (write_allowed and _git_write_arg_denied(sub, arg)):
            return False
        if arg.startswith("--"):
            opt, has_eq, val = arg.partition("=")
            arity = specs.get(opt)
            if arity is None:
                return False
            if arity == "none" and has_eq:
                return False
            if arity == "eq_only" and not has_eq:
                return False
            if write_allowed and sub in ("merge", "rebase", "pull", "cherry-pick", "revert") and opt == "--strategy":
                if has_eq:
                    strat = val
                else:
                    if i >= n:
                        return False
                    strat = argv[i]
                    i += 1
                if strat not in GIT_BUILTIN_STRATEGIES:
                    return False
                continue
            if write_allowed and sub == "pull" and opt == "--rebase":
                if has_eq and val not in GIT_PULL_ALLOWED_REBASE_VALS:
                    return False
                continue
            if arity == "req" and not has_eq:
                if i >= n:
                    return False
                i += 1
            continue
        if arg.startswith("-") and arg != "-":
            ok, i = _git_consume_short(sub, arg, argv, i, n, check_write_rules=write_allowed)
            if not ok:
                return False
            continue
        if write_allowed and sub == "push" and arg.startswith(("+", ":")):
            return False
    return True


def _is_git_readonly(argv):
    return _is_git_cmd(argv, write_allowed=False)


def _is_git_write(argv):
    return _is_git_cmd(argv, write_allowed=True)


def _go_shuffle_val_allowed(sval):
    if sval in ("on", "off"):
        return True
    if not _GO_SHUFFLE_INT_RE.match(sval):
        return False
    try:
        parsed = int(sval, 10)
    except ValueError:
        return False
    return _INT64_MIN <= parsed <= _INT64_MAX


def _go_options_allowed(args):
    """Positive allowlist for `go test` options (blocks -ldflags/-gcflags/-exec/-o/etc., B6/B1-H6/B1-M3)."""
    i = 0
    n = len(args)
    while i < n:
        arg = args[i]
        i += 1
        if arg == "--":
            break
        if not arg.startswith("-") or arg == "-":
            continue
        stripped = arg[2:] if arg.startswith("--") else arg[1:]
        name, has_eq, val = stripped.partition("=")
        is_test_prefixed = name.startswith("test.")
        base = name[5:] if is_test_prefixed else name
        if is_test_prefixed:
            noarg_opts = _GO_TEST_NOARG_OPTS
            val_opts = _GO_TEST_VAL_OPTS
        else:
            noarg_opts = _GO_BUILD_NOARG_OPTS | _GO_TEST_NOARG_OPTS
            val_opts = _GO_BUILD_VAL_OPTS | _GO_TEST_VAL_OPTS
        if base == "shuffle":
            if has_eq:
                sval = val
            else:
                if i >= n:
                    return False
                sval = args[i]
                i += 1
            if not _go_shuffle_val_allowed(sval):
                return False
            continue
        if has_eq:
            if base in noarg_opts:
                if val not in ("true", "false"):
                    return False
                continue
            if base not in val_opts:
                return False
            if base == "vet" and val != "off":
                return False
            if base == "mod" and val != "readonly":
                return False
            if val.startswith("/") or _has_parent_segment(val):
                return False
            continue
        if base in noarg_opts:
            continue
        if base in val_opts:
            if i >= n:
                return False
            val = args[i]
            i += 1
            if not val:
                return False
            if base == "vet" and val != "off":
                return False
            if base == "mod" and val != "readonly":
                return False
            if val.startswith("/") or _has_parent_segment(val):
                return False
            continue
        return False
    return True


def _pytest_cov_report_allowed(spec, allow_empty=False):
    if not spec:
        return allow_empty
    if spec.startswith("-"):
        return False
    rtype, has_colon, rest = spec.partition(":")
    if rtype not in _PYTEST_COV_REPORT_TYPES:
        return False
    if not has_colon:
        return True
    if rtype in ("term", "term-missing"):
        return all(mod in _PYTEST_TERM_MODS for mod in rest.split(":"))
    if not rest or rest.startswith("/") or _has_parent_segment(rest):
        return False
    if re.search(r"[=:\s]", rest):
        return False
    return _is_relative_path(rest)


def _reject_pytest_options(args):
    # Check ALL raw arguments for response files before advancing past option values (R2-B1-F11).
    if any(a.startswith("@") for a in args):
        return False
    i = 0
    n = len(args)
    while i < n:
        arg = args[i]
        i += 1
        if arg == "--cov-report":
            if i >= n or not _pytest_cov_report_allowed(args[i], allow_empty=False):
                return False
            i += 1
            continue
        if arg.startswith("--cov-report="):
            if not _pytest_cov_report_allowed(arg.split("=", 1)[1], allow_empty=True):
                return False
            continue
        if arg in (
            "-c", "-o", "--config-file", "--override-ini", "--log-file",
            "--junitxml", "--junit-xml", "--resultlog", "--basetemp",
            "--rootdir", "--confcutdir", "--debug", "--html", "--cov-config",
        ):
            return False
        if arg.startswith((
            "-c", "-o", "--config-file=", "--override-ini=", "--log-file=",
            "--junitxml=", "--junit-xml=", "--resultlog=", "--basetemp=",
            "--rootdir=", "--confcutdir=", "--debug=", "--html=", "--cov-config=",
        )):
            return False
        if PYTEST_BUNDLED_RE.match(arg):
            return False
    return True


def _reject_cargo_options(args):
    for arg in args:
        if arg == "--":
            break
        if arg in ("--config", "-Z", "--target-dir", "--out-dir", "--artifact-dir"):
            return False
        if arg.startswith(("--config=", "-Z", "--target-dir=", "--out-dir=", "--artifact-dir=")):
            return False
        if arg.startswith("-") and not arg.startswith("--") and arg != "-":
            for ch in arg[1:]:
                if ch == "Z":
                    return False
                if ch in _CARGO_SHORT_VAL_OPTS:
                    break
    return True


def _make_options_allowed(args):
    """Positive exact allowlist of safe make options (blocks GNU abbreviated long opts)."""
    i = 0
    n = len(args)
    while i < n:
        arg = args[i]
        i += 1
        if arg in _MAKE_NOARG_OPTS or _MAKE_JOBS_INLINE_RE.match(arg):
            continue
        if arg in ("-j", "--jobs"):
            if i < n and _MAKE_POS_INT_RE.match(args[i]):
                i += 1
            continue
        return False
    return True


def _check_relative_positionals(args):
    for arg in args:
        if arg.startswith("-") and "=" in arg:
            val = arg.split("=", 1)[1]
            if val.startswith("/") or _has_parent_segment(val):
                return False
            if re.search(r"(?:^|[=:\s])(?:/|\.\.(?:/|$))", val):
                return False
            continue
        if arg.startswith("-"):
            if "/" in arg or _has_parent_segment(arg):
                return False
            continue
        if not _is_relative_path(arg):
            return False
    return True


def _is_test_runner(argv):
    head = argv[0]
    if head == "pytest":
        return _reject_pytest_options(argv[1:]) and _check_relative_positionals(argv[1:])
    if head == "go":
        return len(argv) >= 2 and argv[1] == "test" and _go_options_allowed(argv[2:]) and _check_relative_positionals(argv[2:])
    if head == "cargo":
        return len(argv) >= 2 and argv[1] == "test" and _reject_cargo_options(argv[2:]) and _check_relative_positionals(argv[2:])
    if head == "make":
        if len(argv) < 2 or argv[1] not in MAKE_TARGETS:
            return False
        return _make_options_allowed(argv[2:])
    if head in PKG_RUNNERS:
        if len(argv) == 2 and argv[1] == "test":
            return True
        if len(argv) == 3 and argv[1] == "run" and argv[2] in PKG_RUN_SCRIPTS:
            return True
        return False
    return False


def _unittest_args(args):
    i = 0
    while i < len(args):
        arg = args[i]
        i += 1
        if arg in ("-v", "discover"):
            continue
        if arg in ("-s", "-p", "-t"):
            if i >= len(args):
                return False
            val = args[i]
            i += 1
            if not val or val.startswith("-"):
                return False
            if arg in ("-s", "-t") and not _is_relative_path(val):
                return False
        elif not UNITTEST_NAME_RE.match(arg):
            return False
    return True


def _single_optional_file(args):
    count = 0
    for arg in args:
        if arg.startswith("-"):
            return False
        count += 1
        if count > 1:
            return False
    return True


def _py_module_allowed(argv):
    idx = 1
    has_isolated = False
    while idx < len(argv) and argv[idx] in ("-I", "-B"):
        if argv[idx] == "-I":
            has_isolated = True
        idx += 1
    if idx + 1 >= len(argv) or argv[idx] != "-m":
        return False
    module = argv[idx + 1]
    rest = argv[idx + 2 :]
    if module == "pytest":
        return _reject_pytest_options(rest) and _check_relative_positionals(rest)
    if module == "unittest":
        return _unittest_args(rest)
    if module == "json.tool":
        return has_isolated and _single_optional_file(rest)
    return False


def _is_script_path(fleet_root, path_arg, cwd_arg):
    """Authorize scripts strictly by real tests/ ancestor inode, not casefold prefix (H06)."""
    if not fleet_root or not path_arg or path_arg.startswith("-") or _has_parent_segment(path_arg):
        return False
    root_real = os.path.realpath(fleet_root)
    tests_dir = os.path.join(root_real, "tests")
    try:
        tst = os.lstat(tests_dir)
    except OSError:
        return False
    if stat.S_ISLNK(tst.st_mode) or not stat.S_ISDIR(tst.st_mode):
        return False
    tests_id = (tst.st_dev, tst.st_ino)
    hooks_id = _dev_ino(os.path.join(root_real, "hooks"))
    scripts_id = _dev_ino(os.path.join(root_real, "scripts"))
    root_cmp = _cf(root_real)
    tests_cmp = _cf(tests_dir)
    eff_cwd = cwd_arg if cwd_arg else os.getcwd()

    if os.path.isabs(path_arg):
        if os.path.islink(path_arg):
            return False
        cur = path_arg
        while True:
            if os.path.islink(cur):
                try:
                    lst = os.lstat(cur)
                    cur_real = os.path.realpath(cur)
                except OSError:
                    return False
                cur_cmp = _cf(cur_real)
                if (
                    cur == path_arg
                    or lst.st_uid != 0
                    or cur_cmp == root_cmp
                    or cur_cmp.startswith(root_cmp + os.sep)
                ):
                    return False
            parent = os.path.dirname(cur)
            if parent == cur:
                break
            cur = parent
        candidate = path_arg
    else:
        if not eff_cwd or not os.path.isabs(eff_cwd) or not os.path.isdir(eff_cwd):
            return False
        cwd_real = os.path.realpath(eff_cwd)
        step = cwd_real
        for seg in path_arg.split(os.sep):
            if not seg or seg == ".":
                continue
            if seg == "..":
                return False
            step = os.path.join(step, seg)
            if os.path.islink(step):
                return False
        candidate = os.path.join(cwd_real, path_arg)

    try:
        st = os.lstat(candidate)
    except OSError:
        return False
    if not stat.S_ISREG(st.st_mode) or not os.path.isfile(candidate):
        return False
    real = os.path.realpath(candidate)
    if not os.path.basename(real).endswith(".sh"):
        return False
    if not _cf(real).startswith(tests_cmp + os.sep):
        return False

    hit_tests = False
    cur = os.path.dirname(real)
    while True:
        ident = _dev_ino(cur)
        if ident is None:
            return False
        if ident in (hooks_id, scripts_id):
            return False
        if ident == tests_id:
            hit_tests = True
            break
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return hit_tests


def _exec_cmd_allowed(fleet_root, cwd, argv, orchestrator=False):
    if not argv or not argv[0]:
        return False
    head = argv[0]
    if head in READ_CMDS or head in ("file", "rg", "command"):
        return _is_read_cmd(argv)
    if head == "git":
        return _is_git_write(argv) if orchestrator else _is_git_readonly(argv)
    if head in ("pytest", "go", "cargo", "make") or head in PKG_RUNNERS:
        return _is_test_runner(argv)
    if head == "python3":
        return _py_module_allowed(argv)
    if head in ("bash", "sh"):
        return len(argv) >= 2 and _is_script_path(fleet_root, argv[1], cwd)
    return False


def _run(argv):
    if len(argv) != 1 or not argv[0]:
        return emit_deny("[bash-hook] BLOCKED: invalid bash gate invocation (rule:internal-error).")
    fleet_root = os.path.realpath(argv[0])
    contract_path = os.path.join(fleet_root, "config", "agent-contract.tsv")
    routes_path = os.path.join(fleet_root, "config", "cli-routes.tsv")
    home = os.environ.get("HOME", "")
    claude_home = os.environ.get("CLAUDE_CONFIG_DIR") or (os.path.join(home, ".claude") if home else "")

    def deny(reason, rule, agent="", session_id=""):
        write_audit_log(claude_home, "bash", agent, session_id, rule, "deny")
        return emit_deny(reason)

    def allow(rule, agent="", session_id="", decision="allow"):
        write_audit_log(claude_home, "bash", agent, session_id, rule, decision)
        return CLEAN_ALLOW_RC

    try:
        raw = read_stdin_bytes()
    except PayloadError as exc:
        return deny(f"[bash-hook] BLOCKED: {exc.message} (rule:{exc.rule}).", exc.rule)

    if not home or not os.path.isabs(home):
        return emit_deny(
            "[bash-hook] BLOCKED: HOME unset or non-absolute — cannot evaluate Bash gate (rule:env-home)."
        )

    try:
        data = parse_hook_payload(raw, mode="bash")
    except PayloadError as exc:
        if exc.rule == "field-conflict":
            return deny(
                "[bash-hook] BLOCKED: conflicting snake_case and camelCase fields (rule:field-conflict).",
                "field-conflict",
            )
        return deny(
            "[bash-hook] BLOCKED: invalid JSON, attribution, field conflict, or NUL in payload (rule:schema).",
            "schema",
        )

    agent = data["agent"]
    session_id = data["session_id"]
    cmd = data["command"]
    cwd = data["cwd"]
    _observe_attribution(agent)

    if agent == "":
        return allow("main-session", "", session_id)

    if cwd and ("\n" in cwd or "\r" in cwd or not os.path.isabs(cwd)):
        return deny("[bash-hook] BLOCKED: invalid cwd in payload (rule:schema).", "schema", agent, session_id)
    effective_cwd = cwd or os.getcwd()

    try:
        contract = load_contract(contract_path)
    except PolicyError as exc:
        rule_tag = "contract" if exc.rule in ("contract-missing", "contract-invalid") else exc.rule
        return deny(
            f"[bash-hook] BLOCKED: {exc.message} (rule:{rule_tag}).",
            exc.rule,
            agent,
            session_id,
        )

    if agent not in contract:
        found_md = _recursive_agent_md_exists(fleet_root, agent)
        if found_md is True or found_md == "error":
            detail = (
                "fleet definition scan failed"
                if found_md == "error"
                else f"{sanitize_token(agent)} has a fleet definition without a contract row"
            )
            return deny(
                f"[bash-hook] BLOCKED: {detail} — the fleet contract is damaged (rule:contract-incomplete).",
                "contract-incomplete",
                agent,
                session_id,
            )
        return allow("out-of-scope", agent, session_id, decision="abstain")

    entry = contract[agent]
    policy = entry["flag"]
    tools = entry["tools"]

    if policy == "review_only":
        return deny(
            f"[bash-hook] BLOCKED: agent_type={sanitize_token(agent)} must not use Bash (rule:review-only).",
            "review-only",
            agent,
            session_id,
        )

    if not tools:
        return deny(
            f"[bash-hook] BLOCKED: agent_type={sanitize_token(agent)} declares no tool set in the fleet contract (rule:no-tools).",
            "no-tools",
            agent,
            session_id,
        )
    if "Bash" not in tools:
        return deny(
            f"[bash-hook] BLOCKED: agent_type={sanitize_token(agent)} does not declare the Bash tool (rule:no-bash-tool).",
            "no-bash-tool",
            agent,
            session_id,
        )

    if len(cmd.encode("utf-8")) > MAX_COMMAND_BYTES:
        return deny(
            f"[bash-hook] BLOCKED: command exceeds {MAX_COMMAND_BYTES} bytes (rule:command-too-long).",
            "command-too-long",
            agent,
            session_id,
        )

    argv = _tokenize(cmd)
    if argv is None:
        return deny(
            "[bash-hook] BLOCKED: empty, ambiguous, or unsupported shell command (rule:no-shell-meta).",
            "no-shell-meta",
            agent,
            session_id,
        )

    try:
        routes = load_routes(routes_path, contract=contract)
    except PolicyError as exc:
        return deny(
            f"[bash-hook] BLOCKED: {exc.message} (rule:{exc.rule}).",
            exc.rule,
            agent,
            session_id,
        )

    if policy == "review_cli":
        if not _is_agent_cli(fleet_root, routes, argv, agent):
            return deny(
                f"[bash-hook] BLOCKED: review role {sanitize_token(agent)} may only run tools/agent-cli.sh {sanitize_token(agent)} <prompt> (rule:allowlist).",
                "allowlist",
                agent,
                session_id,
            )
        return allow("cli-dispatch", agent, session_id)

    # Single wrapper check for executor/orchestrator before global deny rules (F26).
    if policy in ("executor", "orchestrator") and _is_agent_cli(fleet_root, routes, argv, agent):
        return allow("allowlist", agent, session_id)

    if _is_destructive(argv):
        if not (policy == "orchestrator" and argv[0] == "git"):
            return deny(
                "[bash-hook] BLOCKED: destructive command denied (rule:deny-destructive).",
                "deny-destructive",
                agent,
                session_id,
            )
    if _is_network_or_escape(argv):
        return deny(
            "[bash-hook] BLOCKED: network/shell-escape/interpreter denied (rule:deny-escape).",
            "deny-escape",
            agent,
            session_id,
        )
    if _is_package_install(argv):
        return deny(
            "[bash-hook] BLOCKED: package install denied (rule:deny-install).",
            "deny-install",
            agent,
            session_id,
        )

    if policy in ("orchestrator", "executor"):
        is_orch = policy == "orchestrator"
        label = "orchestrator" if is_orch else "executor"
        if not _exec_cmd_allowed(fleet_root, effective_cwd, argv, orchestrator=is_orch):
            return deny(
                f"[bash-hook] BLOCKED: command not on {label} allowlist for {sanitize_token(agent)} (rule:allowlist).",
                "allowlist",
                agent,
                session_id,
            )
        return allow("allowlist", agent, session_id)

    return deny(
        f"[bash-hook] BLOCKED: command not on allowlist for {sanitize_token(agent)} (rule:allowlist).",
        "allowlist",
        agent,
        session_id,
    )


def main(argv=None):
    try:
        return _run(sys.argv[1:] if argv is None else argv)
    except BaseException as exc:
        if isinstance(exc, SystemExit):
            code = exc.code if isinstance(exc.code, int) else DENY_RC
            return DENY_RC if code == CLEAN_ALLOW_RC else code
        return emit_deny(
            f"[bash-hook] BLOCKED: unexpected bash gate error ({type(exc).__name__}) (rule:internal-error)."
        )


if __name__ == "__main__":
    sys.exit(main())
