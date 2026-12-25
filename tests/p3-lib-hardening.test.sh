#!/usr/bin/env bash
#
# p3-lib-hardening.test.sh — regression probes against live Python gates
# (retired dead core.sh / security.sh / executor.sh / exec_*_path.py removed in remediation).
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2
BASH_HOOK="$REPO_ROOT/hooks/restrict-bash-by-agent.sh"
WRITE_HOOK="$REPO_ROOT/hooks/restrict-mutator-write.sh"
TEST_BASH="${RUNNER_BASH:-${BASH:-/bin/bash}}"

command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required" >&2; exit 2; }

TMPD="$(mktemp -d)" || { echo "FATAL: mktemp -d failed" >&2; exit 2; }
[[ -n "$TMPD" && -d "$TMPD" ]] || { echo "FATAL: invalid TMPD" >&2; exit 2; }
_CLEANED=0
_cleanup() {
  if [[ "$_CLEANED" -eq 1 ]]; then return; fi
  _CLEANED=1
  chmod -R u+rwx "$TMPD" 2>/dev/null || true
  rm -rf -- "$TMPD"
}
trap _cleanup EXIT
trap '_cleanup; exit 130' INT
trap '_cleanup; exit 143' TERM

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL  $1"; }

echo "==> P3 live gate hardening probes"

# --- Retired dead legacy libraries must remain absent ---
legacy_left=()
for rel in hooks/lib/core.sh hooks/lib/security.sh hooks/lib/executor.sh \
           hooks/lib/py/exec_cli_path.py hooks/lib/py/exec_script_path.py; do
  [[ -e "$REPO_ROOT/$rel" ]] && legacy_left+=("$rel")
done
if [[ "${#legacy_left[@]}" -eq 0 ]]; then
  ok "retired legacy libraries are removed (zero parallel auth shims)"
else
  bad "legacy libraries still present: ${legacy_left[*]}"
fi

# --- #25: live Bash & Write hooks refuse symlinks at gate.log and .salt (incl. valid 32-hex salt) ---
CANARY_LOG="$TMPD/canary-log.txt"
CANARY_SALT="$TMPD/canary-salt.txt"
VALID_SALT_HEX="0123456789abcdef0123456789abcdef"
printf 'ORIGINAL-LOG\n' > "$CANARY_LOG" && chmod 600 "$CANARY_LOG" || exit 2
printf '%s\n' "$VALID_SALT_HEX" > "$CANARY_SALT" && chmod 600 "$CANARY_SALT" || exit 2
CFG_SYM_LOG="$TMPD/cfg-sym-log"
CFG_SYM_SALT="$TMPD/cfg-sym-salt"
mkdir -p "$CFG_SYM_LOG/hooks/audit" "$CFG_SYM_SALT/hooks/audit" && chmod 700 "$CFG_SYM_LOG/hooks/audit" "$CFG_SYM_SALT/hooks/audit" || exit 2
ln -s "$CANARY_LOG" "$CFG_SYM_LOG/hooks/audit/gate.log" || exit 2
ln -s "$CANARY_SALT" "$CFG_SYM_SALT/hooks/audit/.salt" || exit 2

b_sym_rc=0; w_sym_rc=0; s_sym_rc=0
printf '%s' '{"session_id":"s1","agent_type":"vorenus","tool_input":{"command":"git status"}}' | \
  env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$CFG_SYM_LOG" "$TEST_BASH" "$BASH_HOOK" >/dev/null 2>&1 || b_sym_rc=$?
printf '%s' "$(jq -nc --arg p "$TMPD/safe.txt" '{session_id:"s1",agent_type:"vorenus",tool_input:{file_path:$p}}')" | \
  env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$CFG_SYM_LOG" "$TEST_BASH" "$WRITE_HOOK" >/dev/null 2>&1 || w_sym_rc=$?
printf '%s' '{"session_id":"s1","agent_type":"vorenus","tool_input":{"command":"git status"}}' | \
  env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$CFG_SYM_SALT" "$TEST_BASH" "$BASH_HOOK" >/dev/null 2>&1 || s_sym_rc=$?

CFG_REG="$TMPD/cfg-reg"
mkdir -p "$CFG_REG/hooks/audit" && chmod 700 "$CFG_REG/hooks/audit" || exit 2
ctrl_rc=0
printf '%s' '{"session_id":"s1","agent_type":"vorenus","tool_input":{"command":"git status"}}' | \
  env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$CFG_REG" "$TEST_BASH" "$BASH_HOOK" >/dev/null 2>&1 || ctrl_rc=$?

if [[ "$b_sym_rc" -eq 0 && "$w_sym_rc" -eq 0 && "$s_sym_rc" -eq 0 && "$ctrl_rc" -eq 0 ]] \
   && python3 -I -B - "$CANARY_LOG" "$CANARY_SALT" "$VALID_SALT_HEX" "$CFG_SYM_SALT/hooks/audit/gate.log" "$CFG_REG/hooks/audit/gate.log" <<'PY'
import hashlib, hmac, pathlib, sys
log_p, salt_p, valid_hex, sym_salt_log, reg_log = sys.argv[1:6]
assert pathlib.Path(log_p).read_bytes() == b"ORIGINAL-LOG\n", "log canary mutated"
assert pathlib.Path(salt_p).read_bytes() == (valid_hex + "\n").encode("ascii"), "salt canary mutated"
reg = pathlib.Path(reg_log).read_bytes()
assert reg, "regular control log empty"
bad_sid = hmac.new(bytes.fromhex(valid_hex), b"s1", hashlib.sha256).hexdigest()[:12]
sym_text = pathlib.Path(sym_salt_log).read_text(encoding="utf-8")
assert f"session_id={bad_sid}" not in sym_text, "symlinked valid salt was followed and used"
assert "session_id=<redacted>" in sym_text, "expected <redacted> when .salt is a symlink"
PY
then
  ok "#25 live Bash/Write hooks refuse gate.log & valid-hex .salt symlinks (exact byte match + regular control)"
else
  bad "#25 symlink audit probe failed (b=$b_sym_rc w=$w_sym_rc s=$s_sym_rc ctrl=$ctrl_rc)"
fi

# --- Live bash_gate.py tokenizer and global deny probes (replaces dead security.sh) ---
check_live_bash() {
  local desc="$1" cmd="$2" want_rc="$3" want_rule="$4" payload out rc=0
  payload=$(jq -nc --arg c "$cmd" '{agent_type:"vorenus", tool_input:{command:$c}}')
  out="$(cd "$TMPD" && printf '%s' "$payload" | env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" \
    CLAUDE_CONFIG_DIR="$CFG_REG" "$TEST_BASH" "$BASH_HOOK" 2>&1)" || rc=$?
  if [[ "$rc" -eq "$want_rc" ]] && { [[ -z "$want_rule" ]] || [[ "$out" == *"rule:$want_rule"* ]]; }; then
    ok "$desc"
  else
    bad "$desc (rc=$rc want=$want_rc rule='$want_rule') :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}
check_live_bash "live bash_gate allows git status"                  "git status"                 0 ""
check_live_bash "live bash_gate denies shell chaining (;)"         "echo a; echo b"             2 "no-shell-meta"
check_live_bash "live bash_gate denies unterminated quote"         'echo "unterminated'         2 "no-shell-meta"
check_live_bash "live bash_gate denies destructive rm"             "rm -rf /tmp/x"              2 "deny-destructive"
check_live_bash "live bash_gate denies curl escape"                "curl https://example.com"   2 "deny-escape"
check_live_bash "live bash_gate denies bash -c escape"             'bash -c "echo hi"'          2 "deny-escape"
check_live_bash "live bash_gate denies npm install"                "npm install lodash"         2 "deny-install"
check_live_bash "live bash_gate allows npm test"                   "npm test"                   0 ""

# --- F04: shell-aware scan of ALL python3 invocations under hooks/, tools/, scripts/ ---
f04_out=""
f04_rc=0
f04_script="$(mktemp "$TMPD/f04-scan.XXXXXX")" || exit 2
cat > "$f04_script" <<'PY'
import os, re, sys

repo = sys.argv[1]
heredoc_re = re.compile(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?")
SKIP_PREFIXES = {"exec", "env", "then", "do", "else", "elif", "if", "while", "until", "!", "time", "command"}


def _split_commands(line):
    """Split a shell line into command token lists, descending into $(...) and backticks."""
    cmds = []
    cur_cmd = []
    cur_tok = []
    in_tok = False
    i = 0
    n = len(line)
    quote = None

    def flush_tok():
        nonlocal cur_tok, in_tok
        if in_tok:
            cur_cmd.append("".join(cur_tok))
            cur_tok = []
            in_tok = False

    def flush_cmd():
        nonlocal cur_cmd
        flush_tok()
        if cur_cmd:
            cmds.append(cur_cmd)
            cur_cmd = []

    while i < n:
        ch = line[i]
        if quote == "'":
            if ch == "'":
                quote = None
            else:
                cur_tok.append(ch)
            i += 1
            continue
        if quote == '"':
            if ch == "\\" and i + 1 < n:
                cur_tok.append(line[i + 1])
                i += 2
                continue
            if ch == '"':
                quote = None
                i += 1
                continue
            if ch == "$" and i + 1 < n and line[i + 1] == "(":
                depth = 1
                j = i + 2
                while j < n and depth > 0:
                    if line[j] == "\\" and j + 1 < n:
                        j += 2
                        continue
                    if line[j] == "(" and (j > 0 and line[j - 1] == "$"):
                        depth += 1
                    elif line[j] == ")":
                        depth -= 1
                    j += 1
                cmds.extend(_split_commands(line[i + 2 : j - 1]))
                in_tok = True
                cur_tok.append("__SUB__")
                i = j
                continue
            if ch == "`":
                j = line.find("`", i + 1)
                if j != -1:
                    cmds.extend(_split_commands(line[i + 1 : j]))
                    in_tok = True
                    cur_tok.append("__SUB__")
                    i = j + 1
                    continue
            cur_tok.append(ch)
            i += 1
            continue

        if ch == "#" and not in_tok and not cur_cmd:
            break
        if ch == "#" and not in_tok:
            break
        if ch == "\\" and i + 1 < n:
            in_tok = True
            cur_tok.append(line[i + 1])
            i += 2
            continue
        if ch in ("'", '"'):
            quote = ch
            in_tok = True
            i += 1
            continue
        if ch == "$" and i + 1 < n and line[i + 1] == "(":
            depth = 1
            j = i + 2
            while j < n and depth > 0:
                if line[j] == "\\" and j + 1 < n:
                    j += 2
                    continue
                if line[j] == "(" and (j > 0 and line[j - 1] == "$"):
                    depth += 1
                elif line[j] == ")":
                    depth -= 1
                j += 1
            cmds.extend(_split_commands(line[i + 2 : j - 1]))
            in_tok = True
            cur_tok.append("__SUB__")
            i = j
            continue
        if ch == "`":
            j = line.find("`", i + 1)
            if j != -1:
                cmds.extend(_split_commands(line[i + 1 : j]))
                in_tok = True
                cur_tok.append("__SUB__")
                i = j + 1
                continue
        if ch in (";", "|", "&", "(", ")"):
            flush_cmd()
            i += 1
            continue
        if ch.isspace():
            flush_tok()
            i += 1
            continue
        in_tok = True
        cur_tok.append(ch)
        i += 1
    flush_cmd()
    return cmds


def _is_python_exec_token(tok):
    return tok in ("python3", "$PY_BIN", "${PY_BIN}", "$cand", "${cand}") or (
        tok.startswith("/") and tok.endswith("/python3")
    )


def find_unisolated(text):
    hits = []
    heredoc_end = None
    for lineno, raw in enumerate(text.splitlines(), 1):
        if heredoc_end is not None:
            if raw.strip() == heredoc_end:
                heredoc_end = None
            continue
        stripped = raw.lstrip()
        if not stripped.startswith("#"):
            for tokens in _split_commands(raw):
                idx = 0
                while idx < len(tokens):
                    tok = tokens[idx]
                    if tok == "env":
                        idx += 1
                        while idx < len(tokens):
                            et = tokens[idx]
                            if et == "--":
                                idx += 1
                                break
                            if et in ("-i", "-0", "--ignore-environment", "--null"):
                                idx += 1
                                continue
                            if et in ("-u", "--unset", "-C", "--chdir", "-S", "--split-string", "-P"):
                                idx += 2
                                continue
                            if et.startswith(("--unset=", "--chdir=", "--split-string=", "-u", "-C", "-S", "-P")):
                                idx += 1
                                continue
                            if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", et):
                                idx += 1
                                continue
                            break
                        continue
                    if tok in SKIP_PREFIXES or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tok):
                        if tok == "command" and idx + 1 < len(tokens) and tokens[idx + 1] == "-v":
                            idx = len(tokens)
                            break
                        idx += 1
                        continue
                    break
                if idx >= len(tokens):
                    continue
                head = tokens[idx]
                if head in ("echo", "printf", "for", "[[", "[", "test", "case"):
                    continue
                if head == "command" and idx + 1 < len(tokens) and tokens[idx + 1] == "-v":
                    continue
                if _is_python_exec_token(head):
                    nxt = tokens[idx + 1] if idx + 1 < len(tokens) else ""
                    if nxt != "-I":
                        hits.append((lineno, raw.strip()))
            hm = heredoc_re.search(raw)
            if hm:
                heredoc_end = hm.group(1)
    return hits


for bad_sample in (
    "python3 -c 'print(1)'",
    "/usr/bin/python3 main.py",
    '"/usr/bin/python3" evil.py',
    "python3 -I ok.py && python3 evil.py",
    'echo "$(python3 evil.py)"',
    'x="$(echo "$(python3 evil.py)")"',
    'echo python3 && python3 evil.py',
    'exec "$PY_BIN" evil.py',
    'if true; then "$PY_BIN" evil.py; fi',
    'if [[ -x "$cand" ]] && "$cand" -B -c "import tomllib"; then',
    'env -i "$cand" -B -c "import tomllib"',
    'env -u PYTHONPATH python3 evil.py',
    'env -i --unset=PYTHONPATH FOO=1 /usr/bin/python3 evil.py',
):
    if not find_unisolated(bad_sample):
        print(f"SELFTEST_FAIL: missed unisolated call: {bad_sample}")
        sys.exit(2)
for good_sample in (
    "python3 -I -c 'print(1)'",
    "/usr/bin/python3 -I -B main.py",
    '"/usr/bin/python3" -I -B main.py',
    "command -v python3 >/dev/null",
    'echo "foo: python3 is required" >&2',
    'exec "$PY_BIN" -I -B "$DISPATCH_PY"',
    'if [[ -x "$cand" ]] && "$cand" -I -B -c "import tomllib"; then',
    'env -i "$cand" -I -B -c "import tomllib"',
):
    if find_unisolated(good_sample):
        print(f"SELFTEST_FAIL: falsely rejected valid line: {good_sample}")
        sys.exit(2)

violations = []
for sub in ("hooks", "tools", "scripts"):
    base = os.path.join(repo, sub)
    if not os.path.isdir(base):
        print(f"MISSING_DIR: {sub}")
        sys.exit(2)
    for dirpath, _dirnames, filenames in os.walk(base):
        for fname in sorted(filenames):
            if not fname.endswith(".sh"):
                continue
            full = os.path.join(dirpath, fname)
            rel = os.path.relpath(full, repo)
            with open(full, encoding="utf-8") as fh:
                for lineno, line in find_unisolated(fh.read()):
                    violations.append(f"{rel}:{lineno}: {line}")

if violations:
    for v in violations:
        print(v)
    sys.exit(1)
PY
f04_out="$(python3 -I -B "$f04_script" "$REPO_ROOT" 2>&1)" || f04_rc=$?
if [[ "$f04_rc" -eq 0 ]]; then
  ok "F04 all python3 invocations under hooks/, tools/, scripts/ pass -I (with multi-call & path self-tests)"
else
  bad "F04 unisolated python3 call(s) found (rc=$f04_rc): $(printf '%s' "$f04_out" | tr '\n' ' | ')"
fi

echo
echo "==> result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
