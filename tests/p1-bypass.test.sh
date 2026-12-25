#!/usr/bin/env bash
#
# p1-bypass.test.sh — regression probes for P1 hook bypasses on live fleet roles
# (C15: every denial asserts the exact intended rule + paired positive controls).
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2
BASH_HOOK_SRC="${BASH_HOOK_SRC:-$REPO_ROOT/hooks/restrict-bash-by-agent.sh}"
WRITE_HOOK_SRC="${WRITE_HOOK_SRC:-$REPO_ROOT/hooks/restrict-mutator-write.sh}"
LIVE_CONTRACT_FILE="$REPO_ROOT/config/agent-contract.tsv"
LIVE_ROUTES_FILE="$REPO_ROOT/config/cli-routes.tsv"
TEST_BASH="${RUNNER_BASH:-${BASH:-/bin/bash}}"

command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required" >&2; exit 2; }

TMPD="$(mktemp -d)" || { echo "FATAL: mktemp -d failed" >&2; exit 2; }
[[ -n "$TMPD" && -d "$TMPD" ]] || { echo "FATAL: invalid TMPD" >&2; exit 2; }
_CLEANED=0
_cleanup() {
  if [[ "$_CLEANED" -eq 1 ]]; then return; fi
  _CLEANED=1
  rm -rf -- "$TMPD"
}
trap _cleanup EXIT
trap '_cleanup; exit 130' INT
trap '_cleanup; exit 143' TERM

TEST_CWD="$TMPD/cwd"; mkdir -p "$TEST_CWD" || exit 2
FAKE_CLAUDE="$TMPD/claude-home"; mkdir -p "$FAKE_CLAUDE/rules" "$FAKE_CLAUDE/hooks" || exit 2
: > "$FAKE_CLAUDE/rules/agents.md" || exit 2

FLEET="$TMPD/fleet"; mkdir -p "$FLEET/hooks/lib" "$FLEET/config" "$FLEET/.git" "$FLEET/.claude" || exit 2
cp "$WRITE_HOOK_SRC" "$FLEET/hooks/restrict-mutator-write.sh" && chmod +x "$FLEET/hooks/restrict-mutator-write.sh" || exit 2
cp "$BASH_HOOK_SRC" "$FLEET/hooks/restrict-bash-by-agent.sh" && chmod +x "$FLEET/hooks/restrict-bash-by-agent.sh" || exit 2
cp -R "$REPO_ROOT/hooks/lib/." "$FLEET/hooks/lib/" || exit 2
cp "$LIVE_CONTRACT_FILE" "$FLEET/config/agent-contract.tsv" || exit 2
cp "$LIVE_ROUTES_FILE" "$FLEET/config/cli-routes.tsv" || exit 2
WRITE_HOOK="$FLEET/hooks/restrict-mutator-write.sh"
BASH_HOOK="$FLEET/hooks/restrict-bash-by-agent.sh"
: > "$FLEET/.git/config" || exit 2
: > "$FLEET/.claude/settings.json" || exit 2

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "PASS  $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL  $1"; }

make_stub_dir() {
  local dst="$1"; shift
  mkdir -p "$dst" || exit 2
  local b src
  for b in "$@"; do
    src="$(type -P "$b" 2>/dev/null || true)"
    if [[ -n "$src" && -x "$src" ]]; then
      ln -sf "$src" "$dst/$b" || exit 2
    fi
  done
}

probe_bash() {
  local desc="$1" agent="$2" cmd="$3" want_rc="$4" want_rule="$5"; shift 5
  local payload rc=0 out
  payload=$(jq -nc --arg a "$agent" --arg c "$cmd" '{agent_type:$a, tool_input:{command:$c}}')
  out="$(cd "$TEST_CWD" && printf '%s' "$payload" | env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" \
    CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" "$@" "$TEST_BASH" "$BASH_HOOK" 2>&1)" || rc=$?
  if [[ "$rc" -eq "$want_rc" ]] && { [[ -z "$want_rule" ]] || [[ "$out" == *"(rule:$want_rule)"* ]]; }; then
    ok "$desc"
  else
    bad "$desc (exit=$rc want=$want_rc rule='$want_rule') :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

probe_raw() {
  local desc="$1" hook="$2" payload="$3" want_rc="$4" want_rule="$5"; shift 5
  local rc=0 out
  out="$(cd "$TEST_CWD" && printf '%s' "$payload" | env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" \
    CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" "$@" "$TEST_BASH" "$hook" 2>&1)" || rc=$?
  if [[ "$rc" -eq "$want_rc" ]] && { [[ -z "$want_rule" ]] || [[ "$out" == *"(rule:$want_rule)"* ]]; }; then
    ok "$desc"
  else
    bad "$desc (exit=$rc want=$want_rc rule='$want_rule') :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

probe_write() {
  local desc="$1" fp="$2" agent="$3" want_rc="$4" want_rule="$5"; shift 5
  local payload rc=0 out
  payload=$(jq -nc --arg a "$agent" --arg f "$fp" '{agent_type:$a, tool_input:{file_path:$f}}')
  out="$(cd "$TEST_CWD" && printf '%s' "$payload" | env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" \
    CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" "$@" "$TEST_BASH" "$WRITE_HOOK" 2>&1)" || rc=$?
  if [[ "$rc" -eq "$want_rc" ]] && { [[ -z "$want_rule" ]] || [[ "$out" == *"(rule:$want_rule)"* ]]; }; then
    ok "$desc"
  else
    bad "$desc (exit=$rc want=$want_rc rule='$want_rule') :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

echo "==> P1 bypass probes (live fleet roles)"

# Positive controls verifying gates are genuinely operational (not failing on rule:lib).
probe_bash 'control: vorenus git status allowed' vorenus 'git status' 0 ''
probe_write 'control: vorenus ordinary write allowed' "$TEST_CWD/ordinary.txt" vorenus 0 ''

# --- #1 option-name quoting/escaping bypasses on live roles --------------------
probe_bash '#1 quoting bypass: git diff --out"put"' vorenus "git diff --out\"put\" $TMPD/p1-out" 2 allowlist
probe_bash '#1 escaping bypass: rg --p\re' vorenus 'rg --p\re python3 x y' 2 allowlist
probe_bash '#1 quoting bypass: git push --for"ce"' anthory 'git push --for"ce" origin main' 2 allowlist

# --- #2 git separated --output --------------------------------------------------
probe_bash '#2 git separated --output' vorenus "git diff --output $TMPD/p1-git-out" 2 allowlist
probe_bash '#2 git show separated --output' vorenus "git show --output $TMPD/p1-git-out2" 2 allowlist

# --- #9 schema confusion: valid JSON that is not an event object ----------------
probe_raw '#9 bash hook rejects []'    "$BASH_HOOK"  '[]'    2 schema
probe_raw '#9 bash hook rejects "str"' "$BASH_HOOK"  '"str"' 2 schema
probe_raw '#9 write hook rejects []'   "$WRITE_HOOK" '[]'    2 schema

# --- #8 attribution spoofing when jq is absent -----------------------------------
NOJQ="$TMPD/nojq"
make_stub_dir "$NOJQ" bash sh sed grep awk tr cat env head cut uname dirname basename readlink python3 mktemp rm date id stat
[[ -e "$NOJQ/jq" ]] && { echo "FATAL: jq leaked into NOJQ stub" >&2; exit 2; }
[[ -x "$NOJQ/python3" ]] || { echo "FATAL: python3 missing from NOJQ stub" >&2; exit 2; }

ctrl8_rc=0
cd "$TEST_CWD" && printf '%s' '{"agent_type":"vorenus","tool_input":{"command":"git status"}}' | \
  env -i PATH="$NOJQ" HOME="$TMPD" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" "$TEST_BASH" "$BASH_HOOK" >/dev/null 2>&1 || ctrl8_rc=$?
escaped='{"\u0061gent_type":"vorenus","tool_input":{"command":"rm -rf /tmp/p1-probe"}}'
out8=""
rc8=0
out8="$(cd "$TEST_CWD" && printf '%s' "$escaped" | env -i PATH="$NOJQ" HOME="$TMPD" TMPDIR="$TMPD" \
  CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" "$TEST_BASH" "$BASH_HOOK" 2>&1)" || rc8=$?
if [[ "$ctrl8_rc" -eq 0 && "$rc8" -eq 2 && "$out8" == *'(rule:deny-destructive)'* ]]; then
  ok '#8 jq-absent: escaped agent_type key still attributed (rule:deny-destructive)'
else
  bad "#8 jq-absent (ctrl=$ctrl8_rc exit=$rc8 want=2 rule:deny-destructive) :: $(printf '%s' "$out8" | tr '\n' ' | ')"
fi

# --- #7 self-protection gaps ------------------------------------------------------
probe_write '#7 rules/ is protected'           "$FAKE_CLAUDE/rules/agents.md" vorenus 2 self-protect
probe_write '#7 project .claude/settings.json' "$FLEET/.claude/settings.json" vorenus 2 self-protect
probe_write '#7 .git/config is protected'      "$FLEET/.git/config"           vorenus 2 self-protect

# --- #13 PATH poisoning resistance + missing trusted python3 fails closed with rule:lib ---
EVIL_BIN="$TMPD/evil-bin"
EVIL_HIT="$TMPD/evil-py.hit"
mkdir -p "$EVIL_BIN" || exit 2
cat > "$EVIL_BIN/python3" <<SH
#!/usr/bin/env bash
: > "$EVIL_HIT"
exit 10
SH
chmod +x "$EVIL_BIN/python3" || exit 2

b1_bash_rc=0
b1_bash_out="$(cd "$TEST_CWD" && printf '%s' '{"agent_type":"vorenus","tool_input":{"command":"rm -rf /tmp/p1-probe"}}' | \
  env -i PATH="$EVIL_BIN:$PATH" HOME="$TMPD" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" "$TEST_BASH" "$BASH_HOOK" 2>&1)" || b1_bash_rc=$?
if [[ "$b1_bash_rc" -eq 2 && "$b1_bash_out" == *'(rule:deny-destructive)'* && ! -e "$EVIL_HIT" ]]; then
  ok '#13b bash hook ignores poisoned PATH python3 (rule:deny-destructive, decoy untouched)'
else
  bad "#13b bash hook poisoned PATH (exit=$b1_bash_rc want=2 decoy=$([ -e "$EVIL_HIT" ] && echo HIT || echo no)) :: $(printf '%s' "$b1_bash_out" | tr '\n' ' | ')"
fi

payload13=$(jq -nc --arg f "$FLEET/hooks/lib/../restrict-bash-by-agent.sh" '{agent_type:"vorenus", tool_input:{file_path:$f}}')
b1_write_rc=0
b1_write_out="$(cd "$TEST_CWD" && printf '%s' "$payload13" | \
  env -i PATH="$EVIL_BIN:$PATH" HOME="$TMPD" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" "$TEST_BASH" "$WRITE_HOOK" 2>&1)" || b1_write_rc=$?
if [[ "$b1_write_rc" -eq 2 && "$b1_write_out" == *'(rule:self-protect)'* && ! -e "$EVIL_HIT" ]]; then
  ok '#13c write hook ignores poisoned PATH python3 (rule:self-protect, decoy untouched)'
else
  bad "#13c write hook poisoned PATH (exit=$b1_write_rc want=2 decoy=$([ -e "$EVIL_HIT" ] && echo HIT || echo no)) :: $(printf '%s' "$b1_write_out" | tr '\n' ' | ')"
fi

NOPY="$TMPD/nopy"
make_stub_dir "$NOPY" bash sh sed grep awk tr cat env head cut uname dirname basename jq mktemp rm date
[[ -e "$NOPY/python3" ]] && { echo "FATAL: python3 leaked into NOPY stub" >&2; exit 2; }
[[ -x "$NOPY/jq" ]] || { echo "FATAL: jq missing from NOPY stub" >&2; exit 2; }

PATCHED_FLEET="$TMPD/patched-nopy-fleet"
cp -R "$FLEET" "$PATCHED_FLEET" || exit 2
sed 's|/usr/bin/python3 /usr/local/bin/python3 /opt/homebrew/bin/python3|/nonexistent/python3|g' \
  "$FLEET/hooks/restrict-mutator-write.sh" > "$PATCHED_FLEET/hooks/restrict-mutator-write.sh" || exit 2
grep -q '/nonexistent/python3' "$PATCHED_FLEET/hooks/restrict-mutator-write.sh" || { echo "FATAL: sed failed to patch python3 list" >&2; exit 2; }
chmod +x "$PATCHED_FLEET/hooks/restrict-mutator-write.sh" || exit 2

so13="$TMPD/out13.stdout"
se13="$TMPD/out13.stderr"
rc13=0
(cd "$TEST_CWD" && printf '%s' "$payload13" | env -i PATH="$NOPY" HOME="$TMPD" TMPDIR="$TMPD" \
  CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" "$TEST_BASH" "$PATCHED_FLEET/hooks/restrict-mutator-write.sh" >"$so13" 2>"$se13") || rc13=$?
if [[ "$rc13" -eq 2 ]] \
   && grep -Fq '(rule:lib)' "$se13" \
   && jq -se 'length == 1 and .[0].hookSpecificOutput.hookEventName == "PreToolUse" and .[0].hookSpecificOutput.permissionDecision == "deny" and (.[0].hookSpecificOutput.permissionDecisionReason | contains("(rule:lib)"))' "$so13" >/dev/null 2>&1; then
  ok '#13 attributed write without trusted python3 fails closed (rule:lib + split JSON)'
else
  bad "#13 attributed write without trusted python3 (exit=$rc13 want=2 rule:lib) :: out=[$(cat "$so13")] err=[$(cat "$se13")]"
fi

rm -f "$PATCHED_FLEET/hooks/lib/py/write_gate.py" || exit 2
[[ ! -e "$PATCHED_FLEET/hooks/lib/py/write_gate.py" ]] || { echo "FATAL: write_gate.py still present" >&2; exit 2; }
out13d=""
rc13d=0
# Test deleting write_gate.py against an unpatched wrapper copy.
cp "$FLEET/hooks/restrict-mutator-write.sh" "$PATCHED_FLEET/hooks/restrict-mutator-write.sh" || exit 2
cmp -s "$FLEET/hooks/restrict-mutator-write.sh" "$PATCHED_FLEET/hooks/restrict-mutator-write.sh" || { echo "FATAL: wrapper restore mismatch" >&2; exit 2; }
chmod +x "$PATCHED_FLEET/hooks/restrict-mutator-write.sh" || exit 2
out13d="$(cd "$TEST_CWD" && printf '%s' "$payload13" | env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" \
  CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" "$TEST_BASH" "$PATCHED_FLEET/hooks/restrict-mutator-write.sh" 2>&1)" || rc13d=$?
if [[ "$rc13d" -eq 2 && "$out13d" == *'(rule:lib)'* ]]; then
  ok '#13d write hook without write_gate.py fails closed (rule:lib)'
else
  bad "#13d write hook without write_gate.py (exit=$rc13d want=2 rule:lib) :: $(printf '%s' "$out13d" | tr '\n' ' | ')"
fi

echo
echo "==> result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
