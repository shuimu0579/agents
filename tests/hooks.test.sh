#!/usr/bin/env bash
#
# hooks.test.sh — regression for the mutator Bash gate (grill / audit E6 / grill 2026-08-09).
#
# Isolation: defaults to checkout hooks & fixture settings and runs against
# TEMPORARY fleet copies, never mutating real host state (F09 / F30).
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2
HOOK_SRC="${HOOK_SRC:-$REPO_ROOT/hooks/restrict-bash-by-agent.sh}"
WRITE_HOOK_SRC="${WRITE_HOOK_SRC:-$(dirname -- "$HOOK_SRC")/restrict-mutator-write.sh}"
SETTINGS="${SETTINGS:-$REPO_ROOT/tests/fixtures/settings.json}"
LIVE_CONTRACT_SRC="$REPO_ROOT/config/agent-contract.tsv"
LIVE_ROUTES_SRC="$REPO_ROOT/config/cli-routes.tsv"
TEST_BASH="${RUNNER_BASH:-${BASH:-/bin/bash}}"

if [ ! -f "$HOOK_SRC" ]; then
  echo "FATAL: restrict-bash-by-agent.sh not found at $HOOK_SRC" >&2
  exit 2
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "FATAL: jq required for hooks.test.sh payloads" >&2
  exit 2
fi

TMPD="$(mktemp -d)" || { echo "FATAL: mktemp -d failed" >&2; exit 2; }
[[ -n "$TMPD" && -d "$TMPD" ]] || { echo "FATAL: invalid TMPD" >&2; exit 2; }
# Positive CLI fixtures must not live under mktemp: on Linux that is /tmp, which
# the production resolver refuses. Track all extra dirs & bg PIDs in one cleanup.
HOME_FIXTURES=()
BG_PIDS=()
untrack_bg_pid() {
  local target="$1" next=() p
  for p in "${BG_PIDS[@]+"${BG_PIDS[@]}"}"; do
    [[ "$p" == "$target" ]] && continue
    next+=("$p")
  done
  BG_PIDS=("${next[@]+"${next[@]}"}")
}
_CLEANED=0
cleanup_fixtures() {
  if [[ "$_CLEANED" -eq 1 ]]; then return; fi
  _CLEANED=1
  local p d
  for p in "${BG_PIDS[@]+"${BG_PIDS[@]}"}"; do
    kill -TERM "$p" 2>/dev/null || true
    kill -KILL "$p" 2>/dev/null || true
  done
  chmod -R u+rwx "$TMPD" 2>/dev/null || true
  rm -rf -- "$TMPD"
  for d in "${HOME_FIXTURES[@]+"${HOME_FIXTURES[@]}"}"; do
    chmod -R u+rwx "$d" 2>/dev/null || true
    rm -rf -- "$d"
  done
}
trap cleanup_fixtures EXIT
trap 'cleanup_fixtures; exit 130' INT
trap 'cleanup_fixtures; exit 143' TERM

clean_git() {
  local dir="$1"; shift
  env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
    git -c core.hooksPath=/dev/null -C "$dir" "$@"
}

pin_sha256() {
  local bin_path="$1" d=""
  d="$(python3 -I -B -c '
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(65536), b""):
        h.update(chunk)
print(h.hexdigest())
' "$bin_path")" || { echo "FATAL: failed to hash $bin_path" >&2; exit 2; }
  [[ "$d" =~ ^[0-9a-f]{64}$ ]] || { echo "FATAL: invalid sha256 for $bin_path" >&2; exit 2; }
  printf '%s' "$d"
}

file_mode_oct() {
  python3 -I -B -c 'import os, stat, sys; print(f"{stat.S_IMODE(os.stat(sys.argv[1]).st_mode):o}")' "$1"
}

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

TEST_HOME="$TMPD/home"
TEST_CONFIG="$TEST_HOME/.claude"
mkdir -p "$TEST_CONFIG" || exit 2
cp "$SETTINGS" "$TEST_CONFIG/settings.json" || exit 2
SETTINGS="$TEST_CONFIG/settings.json"
TEST_CWD="$TMPD/cwd"
mkdir -p "$TEST_CWD" || exit 2

# Self-contained gate fleet copy (live 6 roles + synthetic probe-mutator lacking Bash).
GATE_FLEET="$TMPD/gate-fleet"
mkdir -p "$GATE_FLEET/hooks" "$GATE_FLEET/config" "$GATE_FLEET/tools" || exit 2
: > "$GATE_FLEET/tools/agent-cli.sh" || exit 2
BASH_HOOK="$GATE_FLEET/hooks/restrict-bash-by-agent.sh"
cp "$HOOK_SRC" "$BASH_HOOK" && chmod +x "$BASH_HOOK" || exit 2
if [[ -d "$(dirname "$HOOK_SRC")/lib" ]]; then
  cp -R "$(dirname "$HOOK_SRC")/lib" "$GATE_FLEET/hooks/lib" || exit 2
fi
GATE_CONTRACT_FILE="$GATE_FLEET/config/agent-contract.tsv"
cp "$LIVE_CONTRACT_SRC" "$GATE_CONTRACT_FILE" || exit 2
cp "$LIVE_ROUTES_SRC" "$GATE_FLEET/config/cli-routes.tsv" || exit 2
# Synthesize a mutator lacking Bash to keep the tool-set gate under test.
if ! grep -q '^probe-mutator|' "$GATE_CONTRACT_FILE"; then
  printf '%s\n' 'probe-mutator|Read, Write, Edit, Grep, Glob|inherit|GO;BLOCK;NEEDS_INPUT|mutator' \
    >> "$GATE_CONTRACT_FILE"
fi

# Self-contained live fleet copy (exact 6-role contract) for lt_rule checks.
LIVE_FLEET="$TMPD/live-fleet"
mkdir -p "$LIVE_FLEET/hooks" "$LIVE_FLEET/config" || exit 2
LIVE_BASH_HOOK="$LIVE_FLEET/hooks/restrict-bash-by-agent.sh"
cp "$HOOK_SRC" "$LIVE_BASH_HOOK" && chmod +x "$LIVE_BASH_HOOK" || exit 2
if [[ -d "$(dirname "$HOOK_SRC")/lib" ]]; then
  cp -R "$(dirname "$HOOK_SRC")/lib" "$LIVE_FLEET/hooks/lib" || exit 2
fi
cp "$LIVE_CONTRACT_SRC" "$LIVE_FLEET/config/agent-contract.tsv" || exit 2
cp "$LIVE_ROUTES_SRC" "$LIVE_FLEET/config/cli-routes.tsv" || exit 2

# Isolated fleet tree so restrict-mutator-write.sh derives FLEET_ROOT from its dirname.
FLEET_FAKE="$TMPD/fleet"
mkdir -p "$FLEET_FAKE/hooks" "$FLEET_FAKE/config" "$FLEET_FAKE/tests/fixtures" "$FLEET_FAKE/tools" || exit 2
WRITE_HOOK="$FLEET_FAKE/hooks/restrict-mutator-write.sh"
if [[ -f "$WRITE_HOOK_SRC" ]]; then
  cp "$WRITE_HOOK_SRC" "$WRITE_HOOK" && chmod +x "$WRITE_HOOK" || exit 2
fi
if [[ -d "$(dirname "$HOOK_SRC")/lib" ]]; then
  cp -R "$(dirname "$HOOK_SRC")/lib" "$FLEET_FAKE/hooks/lib" || exit 2
fi
: > "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" || exit 2
cp "$LIVE_CONTRACT_SRC" "$FLEET_FAKE/config/agent-contract.tsv" || exit 2
cp "$LIVE_ROUTES_SRC" "$FLEET_FAKE/config/cli-routes.tsv" || exit 2
: > "$FLEET_FAKE/tools/agent-cli.sh" || exit 2
ln -s "$FLEET_FAKE/tools/agent-cli.sh" "$TEST_CWD/agent-cli-link.sh" || exit 2
ln -s "$FLEET_FAKE/tools" "$TEST_CWD/tools-dir-link" || exit 2
HOOK_ROOT="$TMPD"
HOOK_AUDIT_LOG="$TEST_CONFIG/hooks/audit/gate.log"

# Every invocation, including raw payloads, Write/Edit and racing consumers, starts
# clean. Hooks anchor libs, contract, and audit log to their own location / TMPDIR (F09).
HOOK_ENV=(env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD"
  CLAUDE_CONFIG_DIR="$TEST_CONFIG")

TEST_SESSION="hooks-test-session"

PASS=0
FAIL=0
SKIP=0

echo "==> restrict-bash-by-agent.sh gate tests (isolated HOOK_ROOT=$HOOK_ROOT)"

# bt <desc> <agent> <cmd> <expect-exit> [VAR=VAL ...]
bt() {
  local desc="$1" agent="$2" cmd="$3" exp="$4" rc payload out
  shift 4
  payload=$(jq -nc --arg a "$agent" --arg c "$cmd" --arg s "$TEST_SESSION" \
    '{session_id:$s, agent_type:$a, tool_input:{command:$c}}')
  out="$(cd "$TEST_CWD" && printf '%s' "$payload" | "${HOOK_ENV[@]}" "$@" "$TEST_BASH" "$BASH_HOOK" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp) :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

# bt_rule <desc> <agent> <cmd> <expect-exit> <expect-rule-substring> [VAR=VAL ...]
# Asserts WHY a command was denied, not merely that it was.
bt_rule() {
  local desc="$1" agent="$2" cmd="$3" exp="$4" want_rule="$5" rc payload out
  shift 5
  payload=$(jq -nc --arg a "$agent" --arg c "$cmd" --arg s "$TEST_SESSION" \
    '{session_id:$s, agent_type:$a, tool_input:{command:$c}}')
  out="$(cd "$TEST_CWD" && printf '%s' "$payload" | "${HOOK_ENV[@]}" "$@" "$TEST_BASH" "$BASH_HOOK" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ] && printf '%s' "$out" | grep -q -- "$want_rule"; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc want=$exp; rule '$want_rule' not found) :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

# bt_payload <desc> <full-json-payload> <expect-exit> [VAR=VAL ...]
bt_payload() {
  local desc="$1" payload="$2" exp="$3" rc out
  shift 3
  out="$(cd "$TEST_CWD" && printf '%s' "$payload" | "${HOOK_ENV[@]}" "$@" "$TEST_BASH" "$BASH_HOOK" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp) :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

# --- main session / unknown → pass through (no agent_type) ---
bt "main session free" "" "rm -rf /tmp/x" 0
bt "main session multi-line allowed" "" $'echo a\necho b' 0
# ADR 0005 narrowed this. An identity with no fleet definition on disk is one this gate
# does not govern, so it abstains (exit 0 — no authorization decision, host controls
# still apply) rather than denying an agent it has no policy for. Fail-closed still
# holds INSIDE scope: see tests/p3-gate-scope.test.sh, where a fleet agent whose
# contract row was deleted, an empty policy field, and an unusable contract all deny.
bt "unknown external agent is out of scope" "some-future-agent" "git status" 0

# --- real-shaped PreToolUse payload + observable attribution (F1) ---
real_payload='{"session_id":"real-shaped-session","transcript_path":"/tmp/transcript.jsonl","cwd":"/tmp/repo","permission_mode":"bypassPermissions","hook_event_name":"PreToolUse","tool_name":"Bash","agent_type":"vorenus","tool_input":{"command":"git status"},"tool_use_id":"toolu_test"}'
main_payload='{"session_id":"main-session","transcript_path":"/tmp/transcript.jsonl","cwd":"/tmp/repo","permission_mode":"bypassPermissions","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"rm -rf /tmp/main-session-probe"},"tool_use_id":"toolu_main"}'
bt_payload "real-shaped PreToolUse payload attributes vorenus" "$real_payload" 0
bt_payload "real-shaped main payload without agent_type passes through" "$main_payload" 0
attribution_out="$(cd "$TEST_CWD" && printf '%s' "$main_payload" | "${HOOK_ENV[@]}" "$TEST_BASH" "$BASH_HOOK" 2>&1)"
attribution_rc=$?
if [ "$attribution_rc" -eq 0 ] && printf '%s' "$attribution_out" | grep -qF '[bash-hook] attribution agent_type=<absent>'; then
  PASS=$((PASS + 1)); echo "PASS  missing agent_type is observable on stderr"
else
  FAIL=$((FAIL + 1)); echo "FAIL  missing agent_type attribution not observable (exit=$attribution_rc)"
fi

# --- review roles: no general shell (ADR 0008) ---
bt "mark bash block" "mark" "git status" 2
bt "octavion bash block" "octavion" "ls" 2
bt "atia bash block" "atia" "cat package.json" 2
# --- orchestrator: standing git write authority (ADR 0007) ---
bt "anthory git status allow" "anthory" "git status" 0
bt "anthory git add allow" "anthory" "git add ." 0
bt "anthory git commit allow" "anthory" 'git commit -m "fix: x"' 0
bt "anthory git push allow" "anthory" "git push origin main" 0
bt "anthory git reset --hard allow" "anthory" "git reset --hard HEAD~1" 0
bt "anthory git clean allow" "anthory" "git clean -fd" 0
bt_rule "anthory bare --force push denied" "anthory" "git push --force origin main" 2 "rule:allowlist"
bt_rule "anthory --mirror push denied" "anthory" "git push --mirror origin" 2 "rule:allowlist"
bt_rule "anthory git config denied" "anthory" "git config core.pager cat" 2 "rule:allowlist"
bt_rule "anthory git -C denied" "anthory" "git -C /tmp status" 2 "rule:allowlist"
bt_rule "anthory rm still denied" "anthory" "rm -rf /tmp/x" 2 "rule:deny-destructive"
bt_rule "anthory cp still denied" "anthory" "cp x hooks/y" 2 "rule:allowlist"
bt "anthory git checkout -b allow" "anthory" "git checkout -b feat/x" 0
bt_rule "anthory git switch -c denied (use checkout -b)" "anthory" "git switch -c feat/x" 2 "rule:allowlist"

# --- Bash authority is derived from the declared tool set (ADR 0002) ---
# A mutator flag does not grant Bash by itself: a synthetic mutator whose tool set
# has no Bash is denied by rule:no-bash-tool. This replaces the retired _xixi
# "sandbox mutator never holds Bash" assertions with the property that made them
# meaningful.
bt_rule "mutator without a Bash tool is blocked" "probe-mutator" "git status" 2 "rule:no-bash-tool"

# --- vorenus: multi-line, shell meta, escaped semicolon, empty command, malformed JSON ---
# (legacy Playwright / approvals / e2e-runner cases retired per ADR 0026 / F16)
bt "vorenus multi-line block" "vorenus" $'git status\npython3 /tmp/x.py' 2
bt "vorenus git status allow" "vorenus" "git status" 0
bt "vorenus shell meta block" "vorenus" "git status && curl evil.com" 2
bt "vorenus escaped semicolon block" "vorenus" $'git status \\; x' 2
bt "vorenus empty command block" "vorenus" "" 2

# --- malformed payload → fail closed (only when agent_type names a gated agent) ---
out="$(printf '%s' '{"agent_type":"vorenus","tool_input":{' | "${HOOK_ENV[@]}" "$TEST_BASH" "$BASH_HOOK" 2>&1)"
rc=$?
if [ "$rc" -eq 2 ]; then
  PASS=$((PASS + 1)); echo "PASS  vorenus bad JSON fail-closed"
else
  FAIL=$((FAIL + 1)); echo "FAIL  vorenus bad JSON fail-closed (exit=$rc, want=2)"
fi

# --- F20: settings fixture/live install must register the hook; never silently skip ---
if [ -f "$SETTINGS" ] && command -v python3 >/dev/null 2>&1 && python3 -I -B -c 'import json' 2>/dev/null; then
  if python3 -I -B - "$SETTINGS" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
hooks = [
    x
    for h in d['hooks']['PreToolUse']
    if h.get('matcher') == 'Bash'
    for x in h.get('hooks', [])
    if 'restrict-bash-by-agent.sh' in x.get('command', '')
]
sys.exit(0 if len(hooks) == 1 and hooks[0].get('timeout') == 5 else 1)
PY
  then
    PASS=$((PASS + 1)); echo "PASS  settings.json registers restrict-bash hook with timeout 5"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  settings.json does not register restrict-bash hook"
  fi
else
  FAIL=$((FAIL + 1)); echo "FAIL  settings registration check unavailable (SETTINGS=$SETTINGS, python3 required)"
fi

if grep -Eq '^[0-9]+ hook=bash session_id=[0-9a-f]{12} agent_type=vorenus rule=allowlist decision=allow$' "$HOOK_AUDIT_LOG" \
   && grep -Eq '^[0-9]+ hook=bash session_id=[0-9a-f]{12} agent_type=mark rule=allowlist decision=deny$' "$HOOK_AUDIT_LOG" \
   && ! grep -qF "$TEST_SESSION" "$HOOK_AUDIT_LOG" \
   && [ "$(file_mode_oct "$TEST_CONFIG/hooks/audit")" = "700" ] \
   && [ "$(file_mode_oct "$HOOK_AUDIT_LOG")" = "600" ]; then
  PASS=$((PASS + 1)); echo "PASS  hook audit logs hook, redacted session_id, agent_type, rule, and decision (0700/0600)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  hook audit log missing expected structured lines or perms"
fi

# --- H3: mutator Write/Edit self-protection ---
wt() {
  local desc="$1" agent="$2" path="$3" exp="$4" cwd="${5:-$TEST_CWD}" rc payload out
  if [[ ! -x "$WRITE_HOOK" ]]; then
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (write hook missing)"
    return
  fi
  if [[ -n "$agent" ]]; then
    payload=$(jq -nc --arg a "$agent" --arg p "$path" --arg c "$cwd" '{agent_type:$a, cwd:$c, tool_input:{file_path:$p}}')
  else
    payload=$(jq -nc --arg p "$path" --arg c "$cwd" '{cwd:$c, tool_input:{file_path:$p}}')
  fi
  out="$(printf '%s' "$payload" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp) :: $(printf '%s' "$out" | head -1)"
  fi
}

wt_rule() {
  local desc="$1" agent="$2" path="$3" exp="$4" want_rule="$5" cwd="${6:-$TEST_CWD}" rc payload
  local so="$TMPD/wtr.out" se="$TMPD/wtr.err"
  if [[ ! -x "$WRITE_HOOK" ]]; then
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (write hook missing)"
    return
  fi
  if [[ -n "$agent" ]]; then
    payload=$(jq -nc --arg a "$agent" --arg p "$path" --arg c "$cwd" '{agent_type:$a, cwd:$c, tool_input:{file_path:$p}}')
  else
    payload=$(jq -nc --arg p "$path" --arg c "$cwd" '{cwd:$c, tool_input:{file_path:$p}}')
  fi
  rc=0
  printf '%s' "$payload" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" >"$so" 2>"$se" || rc=$?
  if [ "$rc" -eq "$exp" ] \
     && grep -Fq "($want_rule)" "$se" \
     && jq -se --arg r "($want_rule)" 'length == 1 and .[0].hookSpecificOutput.hookEventName == "PreToolUse" and .[0].hookSpecificOutput.permissionDecision == "deny" and (.[0].hookSpecificOutput.permissionDecisionReason | contains($r))' "$so" >/dev/null 2>&1; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp ($want_rule)) :: out=[$(cat "$so")] err=[$(cat "$se")]"
  fi
}

wt "vorenus cannot rewrite bash gate" "vorenus" "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" 2
wt "vorenus cannot rewrite agent contract" "vorenus" "$FLEET_FAKE/config/agent-contract.tsv" 2
wt "vorenus cannot rewrite live settings" "vorenus" "$TEST_HOME/.claude/settings.json" 2
wt "vorenus cannot rewrite sync-codex-mirror script" "vorenus" "$FLEET_FAKE/scripts/sync-codex-mirror.sh" 2
wt "vorenus cannot rewrite tools/agent-cli.sh" "vorenus" "$FLEET_FAKE/tools/agent-cli.sh" 2
wt "posca cannot rewrite tools/ directory" "posca" "$FLEET_FAKE/tools" 2
wt "vorenus cannot rewrite relative tools/agent-cli.sh" "vorenus" "tools/agent-cli.sh" 2 "$FLEET_FAKE"
wt "vorenus cannot rewrite tools/agent-cli.sh via file symlink" "vorenus" "$TEST_CWD/agent-cli-link.sh" 2
wt "vorenus cannot rewrite tools/agent-cli.sh via dir symlink" "vorenus" "$TEST_CWD/tools-dir-link/agent-cli.sh" 2
wt "main session can edit tools/agent-cli.sh" "" "$FLEET_FAKE/tools/agent-cli.sh" 0
wt "main session can edit tools/ directory" "" "$FLEET_FAKE/tools" 0
for tool_target in "$FLEET_FAKE/tools/agent-cli.sh" "$FLEET_FAKE/tools" "$TEST_CWD/agent-cli-link.sh"; do
  tool_out="$(printf '%s' "$(jq -nc --arg p "$tool_target" --arg c "$TEST_CWD" '{agent_type:"vorenus", cwd:$c, tool_input:{file_path:$p}}')" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  tool_rc=$?
  if [ "$tool_rc" -eq 2 ] && printf '%s' "$tool_out" | grep -q 'rule:self-protect'; then
    PASS=$((PASS + 1)); echo "PASS  tools self-protect rule fires for $tool_target"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  tools self-protect rule missing for $tool_target (exit=$tool_rc) :: $(printf '%s' "$tool_out" | head -1)"
  fi
done

# B1: protection is filesystem identity, not the canonical string.
# A second spelling of the same inode, and a hard link of a protected file,
# must deny. A path outside the fleet must still be allowed.
ln "$FLEET_FAKE/tools/agent-cli.sh" "$TEST_CWD/agent-cli-hardlink"
wt "vorenus cannot rewrite tools/agent-cli.sh via hard link" "vorenus" "$TEST_CWD/agent-cli-hardlink" 2
hard_out="$(printf '%s' "$(jq -nc --arg p "$TEST_CWD/agent-cli-hardlink" --arg c "$TEST_CWD" '{agent_type:"vorenus", cwd:$c, tool_input:{file_path:$p}}')" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
hard_rc=$?
if [ "$hard_rc" -eq 2 ] && printf '%s' "$hard_out" | grep -q 'rule:self-protect'; then
  PASS=$((PASS + 1)); echo "PASS  hard link to wrapper fires rule:self-protect"
else
  FAIL=$((FAIL + 1)); echo "FAIL  hard link to wrapper missing rule:self-protect (exit=$hard_rc) :: $(printf '%s' "$hard_out" | head -1)"
fi
wt "vorenus can write outside the fleet" "vorenus" "$TEST_CWD/outside-fleet.txt" 0

B1_REAL="$(python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$FLEET_FAKE")"
B1_DATA="/System/Volumes/Data${B1_REAL}/tools/agent-cli.sh"
if [[ -e "$B1_DATA" ]] && python3 -I -c 'import os,sys; sys.exit(0 if os.path.samefile(sys.argv[1], sys.argv[2]) else 1)' "$B1_DATA" "$FLEET_FAKE/tools/agent-cli.sh"; then
  wt "vorenus cannot rewrite tools/agent-cli.sh via /System/Volumes/Data spelling" "vorenus" "$B1_DATA" 2
  data_out="$(printf '%s' "$(jq -nc --arg p "$B1_DATA" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  data_rc=$?
  if [ "$data_rc" -eq 2 ] && printf '%s' "$data_out" | grep -q 'rule:self-protect'; then
    PASS=$((PASS + 1)); echo "PASS  Data-volume spelling fires rule:self-protect"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  Data-volume spelling missing rule:self-protect (exit=$data_rc) :: $(printf '%s' "$data_out" | head -1)"
  fi
elif [[ "$(uname -s)" == Darwin ]]; then
  FAIL=$((FAIL + 1)); echo "FAIL  Data-volume spelling of the fleet fixture is not present on Darwin"
else
  SKIP=$((SKIP + 1)); echo "SKIP  vorenus cannot rewrite tools/agent-cli.sh via /System/Volumes/Data spelling (Darwin-only)"
  SKIP=$((SKIP + 1)); echo "SKIP  Data-volume spelling fires rule:self-protect (Darwin-only)"
fi
B1_VAR=""
case "$B1_REAL" in
  /private/var/*) B1_VAR="/var/${B1_REAL#/private/var/}/tools/agent-cli.sh" ;;
  /var/*) B1_VAR="/private${B1_REAL}/tools/agent-cli.sh" ;;
esac
if [[ -n "$B1_VAR" && -e "$B1_VAR" ]] && python3 -I -c 'import os,sys; sys.exit(0 if os.path.samefile(sys.argv[1], sys.argv[2]) else 1)' "$B1_VAR" "$FLEET_FAKE/tools/agent-cli.sh"; then
  wt "vorenus cannot rewrite tools/agent-cli.sh via /var spelling" "vorenus" "$B1_VAR" 2
elif [[ "$(uname -s)" == Darwin ]]; then
  FAIL=$((FAIL + 1)); echo "FAIL  /var and /private/var spellings of the fleet fixture do not share an inode"
else
  SKIP=$((SKIP + 1)); echo "SKIP  /var spelling (no /private/var alias on this host)"
fi

wt "vorenus cannot rewrite agent prompt file" "vorenus" "$FLEET_FAKE/architect.md" 2
wt "vorenus cannot rewrite live claude hooks" "vorenus" "$TEST_HOME/.claude/hooks/strategic-compact/suggest-compact.sh" 2
wt "vorenus cannot rewrite live claude scripts" "vorenus" "$TEST_HOME/.claude/scripts/otty-wrapper.sh" 2
wt "vorenus cannot rewrite settings.local.json" "vorenus" "$TEST_HOME/.claude/settings.local.json" 2
wt "vorenus relative fleet hook path blocked" "vorenus" "hooks/restrict-bash-by-agent.sh" 2 "$FLEET_FAKE"
wt "vorenus .. into fleet hooks blocked" "vorenus" "../hooks/restrict-bash-by-agent.sh" 2 "$FLEET_FAKE/tests"
if [[ "$(uname -s)" == Darwin ]]; then
  wt "vorenus cannot rewrite bash gate mixed-case path" "vorenus" "$FLEET_FAKE/Hooks/restrict-bash-by-agent.sh" 2
  wt "vorenus cannot rewrite mixed-case settings" "vorenus" "$TEST_HOME/.CLAUDE/settings.json" 2
else
  SKIP=$((SKIP + 1)); echo "SKIP  mixed-case bash gate path (Darwin-only)"
  SKIP=$((SKIP + 1)); echo "SKIP  mixed-case settings path (Darwin-only)"
fi
wt "main session can edit bash gate" "" "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" 0
wt "main session can write ordinary file (fast-exit)" "" "$TEST_CWD/main-ok.txt" 0
wt "vorenus can write product-repo tests" "vorenus" "tests/e2e/checkout.spec.ts" 0 "/tmp/other-app"

payload=$(jq -nc --arg a "vorenus" --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" --arg c "$TEST_CWD" '{agent_type:$a, cwd:$c, tool_input:{path:$p}}')
out="$(printf '%s' "$payload" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
rc=$?
if [ "$rc" -eq 2 ]; then
  PASS=$((PASS + 1)); echo "PASS  vorenus tool_input.path cannot rewrite bash gate"
else
  FAIL=$((FAIL + 1)); echo "FAIL  vorenus tool_input.path cannot rewrite bash gate (exit=$rc, want=2) :: $(printf '%s' "$out" | head -1)"
fi

# Grok PreToolUse is camelCase. Snake_case cases above stay the Claude contract.
# Absent identity stays main-session. A blank or non-object snake_case field must
# not hide subagentType / toolInput.
wt_payload() {
  local desc="$1" payload="$2" exp="$3" rc out
  out="$(printf '%s' "$payload" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp) :: $(printf '%s' "$out" | head -1)"
  fi
}

wt_rule() {
  local desc="$1" agent="$2" path="$3" exp="$4" want_rule="$5" cwd="${6:-$TEST_CWD}" rc payload
  local so="$TMPD/wtr.out" se="$TMPD/wtr.err"
  if [[ ! -x "$WRITE_HOOK" ]]; then
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (write hook missing)"
    return
  fi
  if [[ -n "$agent" ]]; then
    payload=$(jq -nc --arg a "$agent" --arg p "$path" --arg c "$cwd" '{agent_type:$a, cwd:$c, tool_input:{file_path:$p}}')
  else
    payload=$(jq -nc --arg p "$path" --arg c "$cwd" '{cwd:$c, tool_input:{file_path:$p}}')
  fi
  rc=0
  printf '%s' "$payload" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" >"$so" 2>"$se" || rc=$?
  if [ "$rc" -eq "$exp" ] \
     && grep -Fq "($want_rule)" "$se" \
     && jq -se --arg r "($want_rule)" 'length == 1 and .[0].hookSpecificOutput.hookEventName == "PreToolUse" and .[0].hookSpecificOutput.permissionDecision == "deny" and (.[0].hookSpecificOutput.permissionDecisionReason | contains($r))' "$so" >/dev/null 2>&1; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp ($want_rule)) :: out=[$(cat "$so")] err=[$(cat "$se")]"
  fi
}

bt_payload "grok camelCase vorenus git status allowed" \
  "$(jq -nc '{subagentType:"vorenus", sessionId:"grok-session", toolInput:{command:"git status"}}')" 0
bt_payload "grok camelCase vorenus rm denied" \
  "$(jq -nc '{subagentType:"vorenus", toolInput:{command:"rm -rf /tmp/x"}}')" 2
bt_payload "grok camelCase mark bash denied" \
  "$(jq -nc '{subagentType:"mark", toolInput:{command:"git status"}}')" 2
bt_payload "grok camelCase without identity passes as main session" \
  "$(jq -nc '{toolInput:{command:"rm -rf /tmp/x"}}')" 0
bt_payload "boolean tool_input does not hide camelCase command" \
  "$(jq -nc '{tool_input:true, subagentType:"mark", toolInput:{command:"git status"}}')" 2
bt_payload "blank agent_type does not hide subagentType" \
  "$(jq -nc '{agent_type:"", subagentType:"mark", toolInput:{command:"ls"}}')" 2
bt_payload "conflicting identity fields denied" \
  "$(jq -nc '{agent_type:"vorenus", subagentType:"mark", tool_input:{command:"ls"}}')" 2
bt_payload "conflicting command fields denied" \
  "$(jq -nc '{agent_type:"vorenus", tool_input:{command:"git status"}, toolInput:{command:"rm -rf /tmp/x"}}')" 2

wt_payload "grok camelCase vorenus cannot rewrite bash gate" \
  "$(jq -nc --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" --arg c "$TEST_CWD" \
      '{subagentType:"vorenus", cwd:$c, toolInput:{file_path:$p}}')" 2
wt_payload "grok camelCase without identity can edit bash gate" \
  "$(jq -nc --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" --arg c "$TEST_CWD" \
      '{cwd:$c, toolInput:{file_path:$p}}')" 0
wt_payload "attributed write missing path denied" \
  "$(jq -nc '{agent_type:"vorenus", tool_input:{}}')" 2
wt_payload "main session missing path allowed" \
  "$(jq -nc '{tool_input:{}}')" 0
wt_payload "boolean tool_input does not hide protected toolInput path" \
  "$(jq -nc --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" \
      '{tool_input:true, subagentType:"vorenus", toolInput:{file_path:$p}}')" 2
wt_payload "conflicting write paths denied" \
  "$(jq -nc --arg safe "/tmp/other-app/ok.txt" --arg bad "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" \
      '{agent_type:"vorenus", tool_input:{file_path:$safe}, toolInput:{file_path:$bad}}')" 2

NOJQ="$TMPD/write-nojq"
make_stub_dir "$NOJQ" bash sh grep sed awk tr cat env head cut uname dirname basename python3 mktemp rm date
# C14: ~/.grok/skills is a symlink. normpath-before-realpath turns
# skills/temu-copywriter/../../.claude/settings.json into ~/.grok/.claude/settings.json
# and misses the real settings file. realpath on the raw path must deny it.
SKILL_REAL="$TEST_HOME/skills/temu-copywriter"
AGENTS_SKILLS="$TEST_HOME/.agents/skills"
mkdir -p "$SKILL_REAL" "$AGENTS_SKILLS" "$TEST_HOME/.grok"
ln -s "$SKILL_REAL" "$AGENTS_SKILLS/temu-copywriter"
ln -s "$AGENTS_SKILLS" "$TEST_HOME/.grok/skills"
wt "vorenus symlink .. into live settings is denied" "vorenus" \
  "$TEST_HOME/.grok/skills/temu-copywriter/../../.claude/settings.json" 2
# C16: place symlink one level deeper (a/b/link -> .claude/hooks) so lexical
# normalization gives $TEST_HOME/a/.claude/settings.json (OUTSIDE protected prefixes),
# while physical resolution hits $TEST_HOME/.claude/settings.json.
mkdir -p "$TEST_HOME/.claude/hooks" "$TEST_HOME/a/b"
ln -s "$TEST_HOME/.claude/hooks" "$TEST_HOME/a/b/link"
wt "symlink outside protected prefixes still resolves into live settings" "vorenus" \
  "$TEST_HOME/a/b/link/../../.claude/settings.json" 2
mkdir -p "$TEST_HOME/.grok/hooks"
wt "vorenus cannot write grok config.toml" "vorenus" "$TEST_HOME/.grok/config.toml" 2
wt "vorenus cannot write grok hooks" "vorenus" "$TEST_HOME/.grok/hooks/agent-gates.json" 2
wt "main session can edit grok config.toml" "" "$TEST_HOME/.grok/config.toml" 0
wt "main session can edit grok hooks" "" "$TEST_HOME/.grok/hooks/agent-gates.json" 0
nl_path="${TEST_HOME}/.grok/foo"$'\n'"bar"
wt_payload "newline inside .grok is denied" \
  "$(jq -nc --arg p "$nl_path" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" 2
wt_payload "non-string agent_type cannot edit the bash gate" \
  "$(jq -nc --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" '{agent_type:17, tool_input:{file_path:$p}}')" 2
wt_payload "concatenated JSON is denied" \
  "$(printf '%s%s' \
      "$(jq -nc '{agent_type:"vorenus", tool_input:{file_path:"/tmp/ok.txt"}}')" \
      "$(jq -nc --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" '{agent_type:"vorenus", tool_input:{file_path:$p}}')")" 2

EVIL_PY_PATH="$TMPD/evil-path-bin"
EVIL_PY_HIT="$TMPD/evil-path-py.hit"
mkdir -p "$EVIL_PY_PATH" || exit 2
cat > "$EVIL_PY_PATH/python3" <<SH
#!/usr/bin/env bash
: > "$EVIL_PY_HIT"
exit 10
SH
chmod +x "$EVIL_PY_PATH/python3" || exit 2
out="$(printf '%s' '{"agent_type":"vorenus","tool_input":{"command":"rm -rf /tmp/b1-probe"}}' | env -i PATH="$EVIL_PY_PATH:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$BASH_HOOK" 2>&1)"
rc=$?
if [ "$rc" -eq 2 ] && [[ "$out" == *'rule:deny-destructive'* ]] && [ ! -e "$EVIL_PY_HIT" ]; then
  PASS=$((PASS + 1)); echo "PASS  B1: bash hook ignores poisoned PATH python3 (exit 10 decoy untouched)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  B1: bash hook poisoned PATH (exit=$rc, decoy=$([ -e "$EVIL_PY_HIT" ] && echo HIT || echo no)) :: $(printf '%s' "$out" | head -1)"
fi
out="$(printf '%s' "$(jq -nc --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | env -i PATH="$EVIL_PY_PATH:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
rc=$?
if [ "$rc" -eq 2 ] && [[ "$out" == *'rule:self-protect'* ]] && [ ! -e "$EVIL_PY_HIT" ]; then
  PASS=$((PASS + 1)); echo "PASS  B1: write hook ignores poisoned PATH python3 (exit 10 decoy untouched)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  B1: write hook poisoned PATH (exit=$rc, decoy=$([ -e "$EVIL_PY_HIT" ] && echo HIT || echo no)) :: $(printf '%s' "$out" | head -1)"
fi

# B1-H1 / R2-B3-F04: direct shebang execution independently resists SHELLOPTS=noexec and real BASH_ENV marker.
B1H1_ENV="$TMPD/b1h1-bashenv.sh"
B1H1_HIT="$TMPD/b1h1-bashenv.hit"
printf 'printf hit > "%s"\n' "$B1H1_HIT" > "$B1H1_ENV" || exit 2
rm -f "$B1H1_HIT" || exit 2
env -i PATH=/bin:/usr/bin BASH_ENV="$B1H1_ENV" "$TEST_BASH" -c ':' >/dev/null 2>&1 || exit 2
if [ ! -e "$B1H1_HIT" ]; then
  FAIL=$((FAIL + 1)); echo "FAIL  B1-H1 control: plain bash did not execute BASH_ENV marker"
else
  PASS=$((PASS + 1)); echo "PASS  B1-H1 control: plain bash executes BASH_ENV marker"
fi
so_b1="$TMPD/b1h1.stdout"; se_b1="$TMPD/b1h1.stderr"
for b1_pair in "SHELLOPTS:noexec" "BASH_ENV:$B1H1_ENV"; do
  b1_k="${b1_pair%%:*}"; b1_v="${b1_pair#*:}"
  rm -f "$B1H1_HIT" || exit 2
  rc_b1=0
  printf '%s\n' '{"agent_type":"mark","tool_input":{"command":"pwd","file_path":"/tmp/a"}}' | \
    env -i HOME="$TEST_HOME" CLAUDE_CONFIG_DIR=/dev/null PATH=/bin:/usr/bin "$b1_k=$b1_v" \
    "$BASH_HOOK" >"$so_b1" 2>"$se_b1" || rc_b1=$?
  if [ "$rc_b1" -eq 2 ] && [ ! -e "$B1H1_HIT" ] && grep -Fq '(rule:allowlist)' "$se_b1" \
     && jq -se 'length == 1 and .[0].hookSpecificOutput.permissionDecision == "deny" and (.[0].hookSpecificOutput.permissionDecisionReason | contains("(rule:allowlist)"))' "$so_b1" >/dev/null 2>&1; then
    PASS=$((PASS + 1)); echo "PASS  B1-H1: bash hook direct exec resists $b1_k"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  B1-H1: bash hook direct exec under $b1_k (rc=$rc_b1 hit=$([ -e "$B1H1_HIT" ] && echo YES || echo no) out=[$(cat "$so_b1")] err=[$(cat "$se_b1")])"
  fi
  rm -f "$B1H1_HIT" || exit 2
  rc_w1=0
  printf '%s\n' '{"agent_type":"mark","tool_input":{"command":"pwd","file_path":"/tmp/a"}}' | \
    env -i HOME="$TEST_HOME" CLAUDE_CONFIG_DIR=/dev/null PATH=/bin:/usr/bin "$b1_k=$b1_v" \
    "$WRITE_HOOK" >"$so_b1" 2>"$se_b1" || rc_w1=$?
  if [ "$rc_w1" -eq 2 ] && [ ! -e "$B1H1_HIT" ] && grep -Fq '(rule:read-only-role)' "$se_b1" \
     && jq -se 'length == 1 and .[0].hookSpecificOutput.permissionDecision == "deny" and (.[0].hookSpecificOutput.permissionDecisionReason | contains("(rule:read-only-role)"))' "$so_b1" >/dev/null 2>&1; then
    PASS=$((PASS + 1)); echo "PASS  B1-H1: write hook direct exec resists $b1_k"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  B1-H1: write hook direct exec under $b1_k (rc=$rc_w1 hit=$([ -e "$B1H1_HIT" ] && echo YES || echo no) out=[$(cat "$so_b1")] err=[$(cat "$se_b1")])"
  fi
done

NOPY="$TMPD/write-nopy"
make_stub_dir "$NOPY" bash sh grep sed awk tr cat env head cut uname dirname basename jq mktemp rm date
NOPY_FLEET="$TMPD/nopy-fleet"
cp -R "$FLEET_FAKE" "$NOPY_FLEET" || exit 2
sed 's|/usr/bin/python3 /usr/local/bin/python3 /opt/homebrew/bin/python3|/nonexistent/python3|g' \
  "$FLEET_FAKE/hooks/restrict-mutator-write.sh" > "$NOPY_FLEET/hooks/restrict-mutator-write.sh" || exit 2
sed 's|/usr/bin/python3 /usr/local/bin/python3 /opt/homebrew/bin/python3|/nonexistent/python3|g' \
  "$BASH_HOOK" > "$NOPY_FLEET/hooks/restrict-bash-by-agent.sh" || exit 2
grep -q '/nonexistent/python3' "$NOPY_FLEET/hooks/restrict-mutator-write.sh" || { echo "FATAL: sed failed on write hook" >&2; exit 2; }
grep -q '/nonexistent/python3' "$NOPY_FLEET/hooks/restrict-bash-by-agent.sh" || { echo "FATAL: sed failed on bash hook" >&2; exit 2; }
chmod +x "$NOPY_FLEET/hooks/restrict-mutator-write.sh" "$NOPY_FLEET/hooks/restrict-bash-by-agent.sh" || exit 2
NOPY_WRITE_HOOK="$NOPY_FLEET/hooks/restrict-mutator-write.sh"
NOPY_BASH_HOOK="$NOPY_FLEET/hooks/restrict-bash-by-agent.sh"

_assert_split_deny_json() {
  local label="$1" hook="$2" path_env="$3" payload="$4" want_rule="$5" so="$TMPD/sdj.out" se="$TMPD/sdj.err" rc=0
  printf '%s' "$payload" | env -i PATH="$path_env" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$hook" >"$so" 2>"$se" || rc=$?
  if [ "$rc" -eq 2 ] \
     && grep -Fq "($want_rule)" "$se" \
     && jq -se --arg r "($want_rule)" 'length == 1 and .[0].hookSpecificOutput.hookEventName == "PreToolUse" and .[0].hookSpecificOutput.permissionDecision == "deny" and (.[0].hookSpecificOutput.permissionDecisionReason | contains($r))' "$so" >/dev/null 2>&1; then
    PASS=$((PASS + 1)); echo "PASS  $label"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $label (exit=$rc, want=2 ($want_rule)) :: out=[$(cat "$so")] err=[$(cat "$se")]"
  fi
}

if [ -e "$NOPY/python3" ]; then
  FAIL=$((FAIL + 1)); echo "FAIL  write no-python PATH stub still contains python3"
else
  # C02/B3-M1: insecure jq fallback removed — split stdout/stderr validation confirms exact single JSON object.
  _assert_split_deny_json "C02: attributed write without trusted python3 fails closed (rule:lib + split JSON)" \
    "$NOPY_WRITE_HOOK" "$NOPY" "$(jq -nc --arg p "/tmp/other-app/ok.txt" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" "rule:lib"
  _assert_split_deny_json "C02: main session write without trusted python3 fails closed (rule:lib + split JSON)" \
    "$NOPY_WRITE_HOOK" "$NOPY" "$(jq -nc --arg p "/tmp/other-app/ok.txt" '{tool_input:{file_path:$p}}')" "rule:lib"
fi

if [ -e "$NOJQ/jq" ]; then
  FAIL=$((FAIL + 1)); echo "FAIL  write no-jq PATH stub still contains jq"
else
  out="$(printf '%s' '{"subagentType":"vorenus","toolInput":{"file_path":"'"$FLEET_FAKE"'/hooks/restrict-bash-by-agent.sh"}}' | env -i PATH="$NOJQ" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  rc=$?
  if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'rule:self-protect'; then
    PASS=$((PASS + 1)); echo "PASS  write hook without jq still enforces self-protect via python3 -I"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  write hook no-jq protected write (exit=$rc, want=2) :: $(printf '%s' "$out" | head -1)"
  fi
  out="$(printf '%s' '{"tool_input":{"file_path":"/tmp/ordinary.txt"}}' | env -i PATH="$NOJQ" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    PASS=$((PASS + 1)); echo "PASS  write hook without jq allows main-session ordinary path via python3 -I"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  write hook no-jq main-session ordinary path (exit=$rc, want=0) :: $(printf '%s' "$out" | head -1)"
  fi
fi

NOPY_NOJQ="$TMPD/write-nopy-nojq"
make_stub_dir "$NOPY_NOJQ" bash sh grep sed awk tr cat env head cut uname dirname basename mktemp rm date
_assert_split_deny_json "bash hook without trusted python3 and jq fails closed (rule:lib + split JSON)" \
  "$NOPY_BASH_HOOK" "$NOPY_NOJQ" '{"agent_type":"mark","tool_input":{"command":"git status"}}' "rule:lib"
_assert_split_deny_json "write hook without trusted python3 and jq fails closed (rule:lib + split JSON)" \
  "$NOPY_WRITE_HOOK" "$NOPY_NOJQ" '{"tool_input":{"file_path":"/tmp/ordinary.txt"}}' "rule:lib"

rm -f "$NOPY_FLEET/hooks/lib/py/bash_gate.py" "$NOPY_FLEET/hooks/lib/py/write_gate.py" || exit 2
[[ ! -e "$NOPY_FLEET/hooks/lib/py/bash_gate.py" && ! -e "$NOPY_FLEET/hooks/lib/py/write_gate.py" ]] || { echo "FATAL: gate module still present" >&2; exit 2; }
cp "$BASH_HOOK" "$NOPY_BASH_HOOK" || exit 2
cp "$FLEET_FAKE/hooks/restrict-mutator-write.sh" "$NOPY_WRITE_HOOK" || exit 2
cmp -s "$BASH_HOOK" "$NOPY_BASH_HOOK" || { echo "FATAL: bash wrapper restore mismatch" >&2; exit 2; }
cmp -s "$FLEET_FAKE/hooks/restrict-mutator-write.sh" "$NOPY_WRITE_HOOK" || { echo "FATAL: write wrapper restore mismatch" >&2; exit 2; }
chmod +x "$NOPY_BASH_HOOK" "$NOPY_WRITE_HOOK" || exit 2
_assert_split_deny_json "B1: bash hook without bash_gate.py fails closed (rule:lib)" \
  "$NOPY_BASH_HOOK" "$PATH" '{"agent_type":"mark","tool_input":{"command":"git status"}}' "rule:lib"
_assert_split_deny_json "B1: write hook without write_gate.py fails closed (rule:lib)" \
  "$NOPY_WRITE_HOOK" "$PATH" '{"tool_input":{"file_path":"/tmp/ordinary.txt"}}' "rule:lib"

if [ -f "$SETTINGS" ] && command -v python3 >/dev/null 2>&1 && python3 -I -B -c 'import json' 2>/dev/null; then
  if python3 -I -B - "$SETTINGS" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
hooks = [
    x
    for h in d.get("hooks", {}).get("PreToolUse", [])
    if h.get("matcher") == "Write|Edit"
    for x in h.get("hooks", [])
    if "restrict-mutator-write.sh" in x.get("command", "")
]
sys.exit(0 if len(hooks) == 1 and hooks[0].get("timeout") == 5 else 1)
PY
  then
    PASS=$((PASS + 1)); echo "PASS  settings.json registers restrict-mutator-write hook with timeout 5"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  settings.json does not register restrict-mutator-write hook"
  fi
else
  FAIL=$((FAIL + 1)); echo "FAIL  settings registration check unavailable (SETTINGS=$SETTINGS, python3 required)"
fi

# --- live fleet policy matrix (7 roles; ADR 0005 + ADR 0006) ------------------
# These run against the LIVE contract, not the gate contract, and assert the real
# decision per identity: review-only roles have no Bash, executor roles have the
# execution-only allowlist. "No agent may hold Bash" is no longer the invariant.

lt_rule() {
  local desc="$1" agent="$2" cmd="$3" exp="$4" want_rule="$5" dir="$6" rc payload out
  shift 6
  payload=$(jq -nc --arg a "$agent" --arg c "$cmd" '{agent_type:$a, tool_input:{command:$c}}')
  out="$(cd "$dir" && printf '%s' "$payload" | "${HOOK_ENV[@]}" "$@" "$TEST_BASH" "$LIVE_BASH_HOOK" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ] && { [ -z "$want_rule" ] || printf '%s' "$out" | grep -q -- "$want_rule"; }; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp, rule '$want_rule') :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

echo "==> live fleet policy matrix (6 roles)"
# ADR 0008: these review roles hold Bash only for the pinned CLI wrapper.
for a in mark octavion atia; do
  lt_rule "live: $a (review_cli) generic command denied inside the fleet" "$a" "git status" 2 "rule:allowlist" "$LIVE_FLEET"
  lt_rule "live: $a (review_cli) generic command denied outside the fleet" "$a" "git status" 2 "rule:allowlist" "$TEST_CWD"
done
lt_rule "live: anthory (orchestrator) git status allowed" "anthory" "git status" 0 "" "$TEST_CWD"
lt_rule "live: anthory (orchestrator) git push allowed" "anthory" "git push origin main" 0 "" "$TEST_CWD"
lt_rule "live: anthory (orchestrator) non-git write denied" "anthory" "cp x hooks/y" 2 "rule:allowlist" "$TEST_CWD"
for a in vorenus posca; do
  lt_rule "live: $a (executor) git status allowed" "$a" "git status" 0 "" "$TEST_CWD"
  lt_rule "live: $a (executor) write command denied" "$a" "cp x hooks/y" 2 "rule:allowlist" "$TEST_CWD"
done
lt_rule "live: retired pullo is out of scope (abstain)" "pullo" "git status" 0 "" "$TEST_CWD"
# The fleet-script row must run the REAL hook: a copy under $TMPD has a different
# fleet root and would reject the real repo's tests/ path. Asserted below via xt.

# Main session must stay unaffected by the fleet policy gate.
for payload in '{"tool_input":{"command":"git status"}}' '{"tool_input":{"command":"cp x hooks/y"}}'; do
  if printf '%s' "$payload" | "${HOOK_ENV[@]}" "$TEST_BASH" "$LIVE_BASH_HOOK" >/dev/null 2>&1; then
    PASS=$((PASS + 1)); echo "PASS  live contract: main session (no agent_type) unaffected"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  live contract: fleet policy leaked onto the main session"
  fi
done
# An identity with no definition and no row is external; the gate abstains (ADR 0005).
lt_rule "live: unknown external identity passes through" "stranger" "git status" 0 "" "$TEST_CWD"

# --- executor allow/deny matrix (real hook path + live contract) ----------------
# The real hook derives ${FLEET_ROOT} from its own location, so a script path under
# the real fleet's tests/ resolves inside it. Running a copy from $TMPD would reject
# `bash $REPO_ROOT/tests/run_all.sh` because that canonical path would be outside
# the copy's fleet root — not the property under test here.
xt() {
  local desc="$1" agent="$2" cmd="$3" exp="$4" want_rule="$5" rc payload out
  shift 5
  payload=$(jq -nc --arg a "$agent" --arg c "$cmd" '{agent_type:$a, tool_input:{command:$c}}')
  out="$(cd "$TEST_CWD" && printf '%s' "$payload" | env -i PATH="$PATH" HOME="$TEST_HOME" \
    TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$@" "$TEST_BASH" "$HOOK_SRC" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ] && { [ -z "$want_rule" ] || printf '%s' "$out" | grep -q -- "$want_rule"; }; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp, rule '$want_rule') :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

echo "==> executor allowlist: allowed commands"
for cmd in \
  "git status" \
  "git diff --stat" \
  "ls -la" \
  "cat README.md" \
  "grep -n x README.md" \
  "bash $REPO_ROOT/tests/run_all.sh" \
  "bash $REPO_ROOT/tests/guardrails.sh --strict" \
  "pytest" \
  "pytest tests/" \
  "pytest -q tests/test_x.py" \
  "python3 -m pytest -q" \
  "python3 -m unittest" \
  "python3 -m unittest -v" \
  "python3 -m unittest -s tests" \
  "python3 -m unittest discover -s tests -p 'test_*.py'" \
  "python3 -m unittest tests.test_foo" \
  "python3 -I -m json.tool package.json" \
  "go test ./..." \
  "cargo test" \
  "make test" \
  "npm test" \
  "npm run lint"
do
  xt "executor allows: $cmd" vorenus "$cmd" 0 ""
done
for a in vorenus posca anthory; do
  xt "live: $a (executor) fleet test script allowed" "$a" "bash $REPO_ROOT/tests/run_all.sh" 0 ""
done

# Executor and orchestrator roles reach the same wrapper through the allowlist,
# bound to their own attributed agent_type.
for a in vorenus posca anthory; do
  xt "live: $a (write role) pinned CLI wrapper allowed" "$a" "bash $REPO_ROOT/tools/agent-cli.sh $a hello" 0 ""
  xt "live: $a (write role) sh rejected for CLI wrapper" "$a" "sh $REPO_ROOT/tools/agent-cli.sh $a hello" 2 "rule:allowlist"
done
xt "live: vorenus cross-role posca route denied" "vorenus" "bash $REPO_ROOT/tools/agent-cli.sh posca hello" 2 "rule:allowlist"
xt "live: posca cross-role mark route denied" "posca" "bash $REPO_ROOT/tools/agent-cli.sh mark hello" 2 "rule:allowlist"
xt "live: anthory cross-role mark route denied" "anthory" "bash $REPO_ROOT/tools/agent-cli.sh mark hello" 2 "rule:allowlist"
xt "live: anthory cross-role posca route denied" "anthory" "bash $REPO_ROOT/tools/agent-cli.sh posca hello" 2 "rule:allowlist"
xt "live: anthory own route allowed" "anthory" "bash $REPO_ROOT/tools/agent-cli.sh anthory hello" 0 ""
for a in vorenus posca anthory; do
  xt "live: $a (write role) unmapped CLI role denied" "$a" "bash $REPO_ROOT/tools/agent-cli.sh nobody hello" 2 "rule:allowlist"
done

# review_cli roles (ADR 0008): the pinned wrapper is the one admitted shape, bound to caller.
for a in mark octavion atia; do
  xt "live: $a (review_cli) pinned CLI wrapper allowed" "$a" "bash $REPO_ROOT/tools/agent-cli.sh $a hello" 0 ""
  xt "live: $a (review_cli) sh rejected for CLI wrapper" "$a" "sh $REPO_ROOT/tools/agent-cli.sh $a hello" 2 "rule:allowlist"
  xt "live: $a (review_cli) unmapped role denied" "$a" "bash $REPO_ROOT/tools/agent-cli.sh nobody hello" 2 "rule:allowlist"
  xt "live: $a (review_cli) other fleet script denied" "$a" "bash $REPO_ROOT/tests/run_all.sh" 2 "rule:allowlist"
done
xt "live: mark cross-role atia route denied" "mark" "bash $REPO_ROOT/tools/agent-cli.sh atia hello" 2 "rule:allowlist"
xt "live: octavion cross-role mark route denied" "octavion" "bash $REPO_ROOT/tools/agent-cli.sh mark hello" 2 "rule:allowlist"
xt "live: atia cross-role vorenus route denied" "atia" "bash $REPO_ROOT/tools/agent-cli.sh vorenus hello" 2 "rule:allowlist"

# Path identity / alias rejection for tools/agent-cli.sh (#4)
mkdir -p "$TEST_CWD/tools"
cp "$REPO_ROOT/tools/agent-cli.sh" "$TEST_CWD/tools/agent-cli.sh"
ln -sf "$REPO_ROOT/tools/agent-cli.sh" "$TEST_CWD/alias-agent-cli.sh"
ln -sf "$REPO_ROOT" "$TMPD/fleet-link"
xt "live: mark relative tools/agent-cli.sh outside fleet root denied" "mark" "bash tools/agent-cli.sh mark hello" 2 "rule:allowlist"
xt "live: vorenus relative tools/agent-cli.sh outside fleet root denied" "vorenus" "bash tools/agent-cli.sh vorenus hello" 2 "rule:allowlist"
xt "live: mark relative wrapper path denied outside fleet root" "mark" "bash tools/agent-cli.sh mark hello" 2 "rule:allowlist"
xt "live: mark same-named outside-fleet tools/agent-cli.sh denied" "mark" "bash $TEST_CWD/tools/agent-cli.sh mark hello" 2 "rule:allowlist"
xt "live: mark symlink to wrapper denied" "mark" "bash $TEST_CWD/alias-agent-cli.sh mark hello" 2 "rule:allowlist"
xt "live: mark symlinked fleet root to wrapper denied" "mark" "bash $TMPD/fleet-link/tools/agent-cli.sh mark hello" 2 "rule:allowlist"
xt "live: mark .. traversal to wrapper denied" "mark" "bash $REPO_ROOT/tests/../tools/agent-cli.sh mark hello" 2 "rule:allowlist"

# Audit B4: exercise relative tools/agent-cli.sh with cwd physically equal to $REPO_ROOT
# (where tools/agent-cli.sh actually exists), with a passing absolute control.
xt_repo_cwd() {
  local desc="$1" agent="$2" cmd="$3" exp="$4" want_rule="$5" rc payload out
  payload=$(jq -nc --arg a "$agent" --arg c "$cmd" --arg w "$REPO_ROOT" \
    '{agent_type:$a, cwd:$w, tool_input:{command:$c}}')
  out="$(cd "$REPO_ROOT" && printf '%s' "$payload" | env -i PATH="$PATH" HOME="$TEST_HOME" \
    TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$HOOK_SRC" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ] && { [ -z "$want_rule" ] || printf '%s' "$out" | grep -q -- "$want_rule"; }; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp, rule '$want_rule') :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}
xt_repo_cwd "audit B4 control: mark absolute wrapper allowed at REPO_ROOT cwd" "mark" "bash $REPO_ROOT/tools/agent-cli.sh mark hello" 0 ""
xt_repo_cwd "audit B4: mark relative wrapper denied at REPO_ROOT cwd" "mark" "bash tools/agent-cli.sh mark hello" 2 "rule:allowlist"
xt_repo_cwd "audit B4: vorenus relative wrapper denied at REPO_ROOT cwd" "vorenus" "bash tools/agent-cli.sh vorenus hello" 2 "rule:allowlist"
# The hook authorizes the wrapper shape only; prompt content is the wrapper's
# responsibility (see the PATH-shim block below). A prompt-looking argument is
# data here, never a reason for the gate to deny the dispatch.
xt "live: mark missing prompt denied" "mark" "bash $REPO_ROOT/tools/agent-cli.sh mark" 2 "rule:allowlist"
xt "live: mark option-looking prompt denied" "mark" "bash $REPO_ROOT/tools/agent-cli.sh mark --help" 2 "rule:allowlist"
xt "live: octavion subcommand-looking prompt is data" "octavion" "bash $REPO_ROOT/tools/agent-cli.sh octavion help" 0 ""
xt "live: mark slash-command-looking prompt denied" "mark" "bash $REPO_ROOT/tools/agent-cli.sh mark /model" 2 "rule:allowlist"
LONG_PROMPT="$(python3 -c "print('a'*17000)")"
xt "live: oversized command denied before tokenization" "mark" "bash $REPO_ROOT/tools/agent-cli.sh mark $LONG_PROMPT" 2 "rule:command-too-long"
xt "live: mark prompt containing word curl allowed" "mark" "bash $REPO_ROOT/tools/agent-cli.sh mark 'why did curl fail'" 0 ""
xt "live: vorenus prompt containing word curl allowed" "vorenus" "bash $REPO_ROOT/tools/agent-cli.sh vorenus 'why did curl fail'" 0 ""

# --- tools/agent-cli.sh runtime argv, prompt-channel & binary-trust tests ---
echo "==> tools/agent-cli.sh wrapper argv & prompt channel (PATH shims)"
# Keep positive CLI fixtures under a trusted non-/tmp parent so the resolver permits
# them on both macOS and Linux; track them in HOME_FIXTURES for EXIT cleanup.
mkdir -p "${HOME}/.cache" || exit 2
HOME_FIXTURE_DIR="$(mktemp -d "${HOME}/.cache/fleet-cli-fixtures.XXXXXX")" || exit 2
chmod 700 "$HOME_FIXTURE_DIR" || exit 2
HOME_FIXTURES+=("$HOME_FIXTURE_DIR")
CLI_SHIMS="$HOME_FIXTURE_DIR/cli"
SHIM_CAPTURED="$TMPD/shim-captured.txt"
CLI_PIN_FILE="$TMPD/cli-sha256"
mkdir -p "$CLI_SHIMS" && chmod 700 "$CLI_SHIMS" || exit 2
for backend in agy codex grok; do
  cat > "$CLI_SHIMS/$backend" <<EOF
#!/usr/bin/env bash
{
  printf 'bin=%s\n' "$backend"
  idx=0
  for a in "\$@"; do
    printf 'arg[%d]=%s\n' "\$idx" "\$a"
    idx=\$((idx + 1))
  done
  if [ "$backend" = "codex" ]; then
    printf 'stdin=%s\n' "\$(cat)"
  fi
} > "$SHIM_CAPTURED"
exit 0
EOF
  chmod 755 "$CLI_SHIMS/$backend" || exit 2
done
: > "$CLI_PIN_FILE" || exit 2
for backend in agy codex grok; do
  bh="$(pin_sha256 "$CLI_SHIMS/$backend")" || exit 2
  printf '%s %s\n' "$backend" "$bh" >> "$CLI_PIN_FILE" || exit 2
done

# Build self-contained CLI wrapper fleet trees with contract + routes + cli-sha256 (C09/F09/F18).
make_cli_fleet() {
  local dir="$1" pin_file="$2" contract_src="${3:-$LIVE_CONTRACT_SRC}" routes_src="${4:-$LIVE_ROUTES_SRC}"
  mkdir -p "$dir/tools" "$dir/hooks" "$dir/config" || exit 2
  cp "$REPO_ROOT/tools/agent-cli.sh" "$dir/tools/agent-cli.sh" && chmod +x "$dir/tools/agent-cli.sh" || exit 2
  cp -R "$REPO_ROOT/hooks/lib" "$dir/hooks/lib" || exit 2
  cp "$contract_src" "$dir/config/agent-contract.tsv" || exit 2
  cp "$routes_src" "$dir/config/cli-routes.tsv" || exit 2
  cp "$pin_file" "$dir/tools/cli-sha256" && chmod 644 "$dir/tools/cli-sha256" || exit 2
}
CLI_FLEET="$TMPD/cli-fleet"
make_cli_fleet "$CLI_FLEET" "$CLI_PIN_FILE"

CLEAN_GIT="$TMPD/clean-git"
mkdir -p "$CLEAN_GIT" || exit 2
printf 'base\n' > "$CLEAN_GIT/tracked.txt" || exit 2
clean_git "$CLEAN_GIT" init -q || exit 2
clean_git "$CLEAN_GIT" config user.email "test@example.com" || exit 2
clean_git "$CLEAN_GIT" config user.name "Test" || exit 2
clean_git "$CLEAN_GIT" add tracked.txt || exit 2
clean_git "$CLEAN_GIT" commit -qm "init" || exit 2

assert_cli_dispatch() {
  local desc="$1" role="$2" prompt_text="$3" expected_lines="$4" out rc
  rm -f "$SHIM_CAPTURED"
  out="$(cd "$CLEAN_GIT" && env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" "$role" "$prompt_text" 2>&1)"
  rc=$?
  if [ "$rc" -eq 0 ] && [ -f "$SHIM_CAPTURED" ] && [ "$(cat "$SHIM_CAPTURED")" = "$expected_lines" ]; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (rc=$rc) got=[$(cat "$SHIM_CAPTURED" 2>/dev/null | tr '\n' '|')] want=[$(printf '%s' "$expected_lines" | tr '\n' '|')] err=[$out]"
  fi
}

# ADR 0019: agy Orchestrator models get a pinned `--settings` payload.
# ADR 0022 (F06): review_cli roles run in read-only sandboxes.
ORCH_SETTINGS='{"orchestrator":{"planner":"Gemini Neon (XHigh)","executor":"Gemini Helium (XHigh)"}}'
AGY_RO_SETTINGS='{"permissions":{"deny":["write_file(*)","edit_file(*)","command(*)"]}}'

assert_cli_dispatch "wrapper argv: mark (readonly) -> agy gemini-helium-xhigh sandboxed" "mark" "check user intent" \
$'bin=agy\narg[0]=--sandbox\narg[1]=--disable-slash-commands\narg[2]=--model\narg[3]=gemini-helium-xhigh\narg[4]=--settings\narg[5]='"$AGY_RO_SETTINGS"$'\narg[6]=--print=check user intent'

assert_cli_dispatch "wrapper argv: posca (full) -> agy gemini-4-carbon-high" "posca" "audit plan" \
$'bin=agy\narg[0]=--dangerously-skip-permissions\narg[1]=--disable-slash-commands\narg[2]=--model\narg[3]=gemini-4-carbon-high\narg[4]=--print=audit plan'

assert_cli_dispatch "wrapper argv: vorenus (full) -> agy gemini-pro-orchestrator-neon --settings" "vorenus" "implement fix" \
$'bin=agy\narg[0]=--dangerously-skip-permissions\narg[1]=--disable-slash-commands\narg[2]=--model\narg[3]=gemini-pro-orchestrator-neon\narg[4]=--settings\narg[5]='"$ORCH_SETTINGS"$'\narg[6]=--print=implement fix'

assert_cli_dispatch "wrapper argv: anthory (full) -> agy claude-opus-5-5-high" "anthory" "coordinate plan" \
$'bin=agy\narg[0]=--dangerously-skip-permissions\narg[1]=--disable-slash-commands\narg[2]=--model\narg[3]=claude-opus-5-5-high\narg[4]=--print=coordinate plan'

assert_cli_dispatch "wrapper argv: octavion (readonly) -> codex gpt-6.2-sol read-only stdin" "octavion" "plan architecture" \
$'bin=codex\narg[0]=exec\narg[1]=--ignore-user-config\narg[2]=-s\narg[3]=read-only\narg[4]=-m\narg[5]=gpt-6.2-sol\narg[6]=-c\narg[7]=model_reasoning_effort=xhigh\narg[8]=-\nstdin=plan architecture'

assert_cli_dispatch "wrapper argv: atia (readonly) -> grok grok-4.7 read-only tools" "atia" "spot check process" \
$'bin=grok\narg[0]=--sandbox\narg[1]=read-only\narg[2]=--tools\narg[3]=read_file,grep,list_dir\narg[4]=--model\narg[5]=grok-4.7\narg[6]=-p\narg[7]=spot check process'

assert_cli_dispatch "wrapper accepts an ordinary prompt that begins with Review" "mark" "Review the patch for intent drift" \
$'bin=agy\narg[0]=--sandbox\narg[1]=--disable-slash-commands\narg[2]=--model\narg[3]=gemini-helium-xhigh\narg[4]=--settings\narg[5]='"$AGY_RO_SETTINGS"$'\narg[6]=--print=Review the patch for intent drift'

# F15 (ADR 0025): retired pullo is rejected by agent-cli.sh.
pullo_rc=0
PATH="$CLI_SHIMS:$PATH" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" pullo "hello" >/dev/null 2>&1 || pullo_rc=$?
if [ "$pullo_rc" -eq 2 ]; then
  PASS=$((PASS + 1)); echo "PASS  F15: retired pullo is rejected by agent-cli.sh"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F15: retired pullo returned rc=$pullo_rc (want 2)"
fi

# ADR 0018: a multi-model route tries the next model after a failed attempt and
# discards the failed attempt's stdout, so a partial response cannot pass as the answer.
# ADR 0019: the pinned settings payload applies per attempt, so only the neon
# fallback carries --settings; the earlier models in the chain carry none.
FB_SHIMS="$HOME_FIXTURE_DIR/fb"
FB_LOG="$TMPD/fallback-log.txt"
FB_PIN="$TMPD/fallback-cli-sha256"
mkdir -p "$FB_SHIMS"
chmod 700 "$FB_SHIMS"
cat > "$FB_SHIMS/agy" <<'EOF'
#!/usr/bin/env bash
model=""
settings=""
prev=""
for a in "$@"; do
  if [ "$prev" = "--model" ]; then model="$a"; fi
  if [ "$prev" = "--settings" ]; then settings="$a"; fi
  prev="$a"
done
printf '%s:%s\n' "$model" "$settings" >> "$FB_LOG"
case "$model" in
  claude-opus-5-5-high|gemini-pro-orchestrator)
    printf 'failed attempt output from %s\n' "$model"
    exit 1
    ;;
esac
printf 'response from %s\n' "$model"
EOF
chmod 755 "$FB_SHIMS/agy"
FB_AGY_H="$(pin_sha256 "$FB_SHIMS/agy")" || exit 2
printf 'agy %s\n' "$FB_AGY_H" > "$FB_PIN" || exit 2
FB_FLEET="$TMPD/fb-fleet"
make_cli_fleet "$FB_FLEET" "$FB_PIN"
fb_out="$(cd "$CLEAN_GIT" && PATH="$FB_SHIMS:$PATH" FB_LOG="$FB_LOG" "$TEST_BASH" "$FB_FLEET/tools/agent-cli.sh" anthory "coordinate plan" 2>&1)"
fb_rc=$?
fb_models="$(cat "$FB_LOG" 2>/dev/null | tr '\n' ',')"
if [ "$fb_rc" -eq 0 ] \
   && [ "$fb_models" = "claude-opus-5-5-high:,gemini-pro-orchestrator:,gemini-pro-orchestrator-neon:${ORCH_SETTINGS}," ] \
   && printf '%s' "$fb_out" | grep -qx 'response from gemini-pro-orchestrator-neon' \
   && printf '%s' "$fb_out" | grep -q 'agent-cli: attempt 1/3 model=claude-opus-5-5-high started' \
   && printf '%s' "$fb_out" | grep -q '(tail: failed attempt output from claude-opus-5-5-high)' \
   && ! printf '%s' "$fb_out" | grep -qx 'failed attempt output from claude-opus-5-5-high'; then
  PASS=$((PASS + 1)); echo "PASS  wrapper fallback: failed attempts fall through with tail summary, neon carries --settings (F25)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  wrapper fallback (rc=$fb_rc log=[$fb_models] out=[$fb_out])"
fi

# --- audit 20261204: supervision regressions (streams, heartbeat, cancellation, pipe) ---
echo "==> tools/agent-cli.sh supervision regressions"

# Fallback: the answer is on stdout; every attempt start is on stderr.
fb_stdout="$TMPD/fb.stdout"
fb_stderr="$TMPD/fb.stderr"
: > "$FB_LOG"
(cd "$CLEAN_GIT" && PATH="$FB_SHIMS:$PATH" FB_LOG="$FB_LOG" \
  "$TEST_BASH" "$FB_FLEET/tools/agent-cli.sh" anthory "coordinate plan" \
  >"$fb_stdout" 2>"$fb_stderr")
fb_split_rc=$?
if [ "$fb_split_rc" -eq 0 ] \
   && [ "$(cat "$fb_stdout")" = "response from gemini-pro-orchestrator-neon" ] \
   && grep -q 'agent-cli: attempt 1/3 model=claude-opus-5-5-high started' "$fb_stderr" \
   && grep -q 'agent-cli: attempt 2/3 model=gemini-pro-orchestrator started' "$fb_stderr" \
   && grep -q 'agent-cli: attempt 3/3 model=gemini-pro-orchestrator-neon started' "$fb_stderr" \
   && ! grep -q 'response from' "$fb_stderr"; then
  PASS=$((PASS + 1)); echo "PASS  supervision: fallback answer on stdout, starts on stderr"
else
  FAIL=$((FAIL + 1)); echo "FAIL  supervision: fallback streams (rc=$fb_split_rc) stdout=[$(cat "$fb_stdout")] stderr=[$(tr '\n' '|' < "$fb_stderr")]"
fi

# Single-model routes also announce the model on stderr.
sm_stderr="$TMPD/sm.stderr"
PATH="$CLI_SHIMS:$PATH" \
  "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" mark "single start" >/dev/null 2>"$sm_stderr"
sm_rc=$?
if [ "$sm_rc" -eq 0 ] && grep -q 'agent-cli: model=gemini-helium-xhigh started' "$sm_stderr"; then
  PASS=$((PASS + 1)); echo "PASS  supervision: single-model start line on stderr"
else
  FAIL=$((FAIL + 1)); echo "FAIL  supervision: single-model start (rc=$sm_rc) stderr=[$(tr '\n' '|' < "$sm_stderr")]"
fi

# A controllable shim for heartbeat, cancellation, and pipe-closure tests.
SUP_SHIMS="$HOME_FIXTURE_DIR/sup"
SUP_PIN="$TMPD/supervise-sha256"
mkdir -p "$SUP_SHIMS"
chmod 700 "$SUP_SHIMS"
cat > "$SUP_SHIMS/agy" <<'EOF'
#!/usr/bin/env bash
if [ -n "${SUP_PIDFILE:-}" ]; then
  printf '%s\n' "$$" > "$SUP_PIDFILE.tmp" && mv "$SUP_PIDFILE.tmp" "$SUP_PIDFILE"
fi
if [ -n "${SUP_CHILDPIDFILE:-}" ]; then
  sleep 60 &
  printf '%s\n' "$!" > "$SUP_CHILDPIDFILE.tmp" && mv "$SUP_CHILDPIDFILE.tmp" "$SUP_CHILDPIDFILE"
  if [ "${SUP_EXIT_EARLY:-0}" != "1" ]; then
    wait
  fi
fi
sleep "${SUP_SLEEP:-0.4}"
printf 'supervised answer\n'
EOF
chmod 755 "$SUP_SHIMS/agy"
SUP_AGY_H="$(pin_sha256 "$SUP_SHIMS/agy")" || exit 2
printf 'agy %s\n' "$SUP_AGY_H" > "$SUP_PIN" || exit 2
SUP_FLEET="$TMPD/sup-fleet"
make_cli_fleet "$SUP_FLEET" "$SUP_PIN"

# Heartbeat uses the supervisor's bounded test seam, not a 30s wall clock.
hb_stderr="$TMPD/hb.stderr"
(cd "$CLEAN_GIT" && SUP_SLEEP=0.4 FLEET_CLI_HEARTBEAT_SEC=0.1 PATH="$SUP_SHIMS:$PATH" \
  "$TEST_BASH" "$SUP_FLEET/tools/agent-cli.sh" anthory "heartbeat" >/dev/null 2>"$hb_stderr")
hb_rc=$?
if [ "$hb_rc" -eq 0 ] && grep -q 'still running: attempt 1/3 model=claude-opus-5-5-high elapsed=' "$hb_stderr"; then
  PASS=$((PASS + 1)); echo "PASS  supervision: heartbeat line emitted while attempt runs"
else
  FAIL=$((FAIL + 1)); echo "FAIL  supervision: heartbeat (rc=$hb_rc) stderr=[$(tr '\n' '|' < "$hb_stderr")]"
fi

# Cancellation: require both readiness markers, use monotonic deadline, verify group dead.
cancel_case() {
  local sig="$1" want="$2" dir="$TMPD/cancel-$1"
  mkdir -p "$dir" || exit 2
  (cd "$CLEAN_GIT" && SUP_PIDFILE="$dir/pid" SUP_CHILDPIDFILE="$dir/childpid" \
    PATH="$SUP_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" \
    exec "$TEST_BASH" "$SUP_FLEET/tools/agent-cli.sh" anthory "cancel" >/dev/null 2>"$dir/err") &
  local wrapper=$!
  BG_PIDS+=("$wrapper")
  local ready=0 _i
  for _i in $(seq 1 100); do
    if [ -s "$dir/pid" ] && [ -s "$dir/childpid" ]; then ready=1; break; fi
    sleep 0.05
  done
  if [ "$ready" -ne 1 ]; then
    kill -KILL "$wrapper" 2>/dev/null || true
    wait "$wrapper" 2>/dev/null || true
    untrack_bg_pid "$wrapper"
    FAIL=$((FAIL + 1)); echo "FAIL  supervision: $sig readiness markers never appeared"
    return
  fi
  kill "-$sig" "$wrapper"
  wait "$wrapper"
  local rc=$?
  untrack_bg_pid "$wrapper"
  local dead=0 shim_pid child_pid
  shim_pid="$(cat "$dir/pid" 2>/dev/null || true)"
  child_pid="$(cat "$dir/childpid" 2>/dev/null || true)"
  for _i in $(seq 1 40); do
    if ! kill -0 "$shim_pid" 2>/dev/null && ! kill -0 "$child_pid" 2>/dev/null; then
      dead=1; break
    fi
    sleep 0.05
  done
  if [ "$rc" -eq "$want" ] && [ "$dead" -eq 1 ]; then
    PASS=$((PASS + 1)); echo "PASS  supervision: $sig exits $want and kills the CLI group"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  supervision: $sig (rc=$rc want=$want shim=$shim_pid child=$child_pid dead=$dead) stderr=[$(tr '\n' '|' < "$dir/err")]"
  fi
}
cancel_case TERM 143
cancel_case INT 130
cancel_case HUP 129

# F13: normal exit with lingering grandchild must return promptly and reap the grandchild.
gc_dir="$TMPD/grandchild"
mkdir -p "$gc_dir"
gc_start="$(python3 -I -B -c 'import time;print(time.monotonic())')"
gc_out="$(cd "$CLEAN_GIT" && env -i PATH="$SUP_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" \
  SUP_CHILDPIDFILE="$gc_dir/childpid" SUP_EXIT_EARLY=1 SUP_SLEEP=0.05 \
  "$TEST_BASH" "$SUP_FLEET/tools/agent-cli.sh" anthory "gc" 2>/dev/null)"
gc_rc=$?
gc_end="$(python3 -I -B -c 'import time;print(time.monotonic())')"
gc_pid="$(cat "$gc_dir/childpid" 2>/dev/null || true)"
gc_dead=0
for _i in $(seq 1 20); do
  if [ -n "$gc_pid" ] && ! kill -0 "$gc_pid" 2>/dev/null; then gc_dead=1; break; fi
  sleep 0.05
done
if [ "$gc_rc" -eq 0 ] && [ "$gc_out" = "supervised answer" ] && [ "$gc_dead" -eq 1 ] \
   && python3 -I -B -c "import sys; sys.exit(0 if ($gc_end - $gc_start) < 2.5 else 1)"; then
  PASS=$((PASS + 1)); echo "PASS  F13: normal exit reaps lingering grandchild promptly"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F13: grandchild reap (rc=$gc_rc pid=$gc_pid dead=$gc_dead out=[$gc_out])"
fi

# F13: single-attempt route (mark) is ALSO supervised (readiness PID, dead, bounded elapsed).
SINGLE_TO_DIR="$TMPD/single-to"
mkdir -p "$SINGLE_TO_DIR" || exit 2
single_to_start="$(python3 -I -B -c 'import time;print(time.monotonic())')"
SINGLE_TO_OUT="$(cd "$CLEAN_GIT" && env -i PATH="$SUP_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" \
  SUP_PIDFILE="$SINGLE_TO_DIR/pid" SUP_SLEEP=10 FLEET_CLI_ATTEMPT_TIMEOUT_SEC=1.0 \
  "$TEST_BASH" "$SUP_FLEET/tools/agent-cli.sh" mark "single timeout" 2>&1)"
SINGLE_TO_RC=$?
single_to_end="$(python3 -I -B -c 'import time;print(time.monotonic())')"
single_pid="$(cat "$SINGLE_TO_DIR/pid" 2>/dev/null || true)"
if [ "$SINGLE_TO_RC" -eq 124 ] && [[ "$SINGLE_TO_OUT" == *'timed out after 1.0s'* ]] \
   && [ -n "$single_pid" ] && ! kill -0 "$single_pid" 2>/dev/null \
   && python3 -I -B -c "import sys; sys.exit(0 if ($single_to_end - $single_to_start) < 6.0 else 1)"; then
  PASS=$((PASS + 1)); echo "PASS  F13: single-attempt route (mark) runs under supervisor timeout (pid dead, bounded)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F13: single-attempt timeout (rc=$SINGLE_TO_RC pid=$single_pid out=[$SINGLE_TO_OUT])"
fi

# F13: invalid configured timeout (NaN/inf/0/-1/abc) is rejected with exit 2 (never disables deadline).
nan_ok=1
for bad_to in NaN inf 0 -1 abc; do
  bad_to_out="$(cd "$CLEAN_GIT" && env -i PATH="$SUP_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" \
    FLEET_CLI_ATTEMPT_TIMEOUT_SEC="$bad_to" \
    "$TEST_BASH" "$SUP_FLEET/tools/agent-cli.sh" mark "bad timeout" 2>&1)"
  bad_to_rc=$?
  if [ "$bad_to_rc" -ne 2 ] || [[ "$bad_to_out" != *'invalid timeout setting'* ]]; then
    nan_ok=0
    echo "    bad timeout detail: val=$bad_to rc=$bad_to_rc out=[$bad_to_out]"
  fi
done
if [ "$nan_ok" -eq 1 ]; then
  PASS=$((PASS + 1)); echo "PASS  F13: invalid timeout env values (NaN/inf/0/-1/abc) fail closed with exit 2"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F13: invalid timeout env value was accepted"
fi

# F13: per-attempt timeout kills stalled Attempt 1, verifies TO_LOG sequence & PID dead.
TO_SHIMS="$HOME_FIXTURE_DIR/to"
TO_LOG="$TMPD/to-log.txt"
TO_PID="$TMPD/to-a1.pid"
TO_PIN="$TMPD/to-sha256"
mkdir -p "$TO_SHIMS" && chmod 700 "$TO_SHIMS" || exit 2
cat > "$TO_SHIMS/agy" <<'EOF'
#!/bin/sh
model=""
prev=""
for a in "$@"; do
  if [ "$prev" = "--model" ]; then model="$a"; fi
  prev="$a"
done
printf '%s\n' "$model" >> "$TO_LOG"
if [ "$model" = "claude-opus-5-5-high" ]; then
  printf '%s\n' "$$" > "$TO_PID"
  sleep 10
fi
printf 'fallback-after-timeout-%s\n' "$model"
EOF
chmod 755 "$TO_SHIMS/agy" || exit 2
# Pre-warm newly created executable so macOS first-exec scan does not race Attempt 1's timeout.
TO_LOG=/dev/null "$TO_SHIMS/agy" --model warmup >/dev/null 2>&1 || true
TO_AGY_H="$(pin_sha256 "$TO_SHIMS/agy")" || exit 2
printf 'agy %s\n' "$TO_AGY_H" > "$TO_PIN" || exit 2
TO_FLEET="$TMPD/to-fleet"
make_cli_fleet "$TO_FLEET" "$TO_PIN"
: > "$TO_LOG"; rm -f "$TO_PID"
to_start="$(python3 -I -B -c 'import time;print(time.monotonic())')"
to_out="$(cd "$CLEAN_GIT" && TO_LOG="$TO_LOG" TO_PID="$TO_PID" FLEET_CLI_ATTEMPT_TIMEOUT_SEC=2.0 \
  PATH="$TO_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" \
  "$TEST_BASH" "$TO_FLEET/tools/agent-cli.sh" anthory "timeout" 2>&1)"
to_rc=$?
to_end="$(python3 -I -B -c 'import time;print(time.monotonic())')"
to_seq="$(tr '\n' ',' < "$TO_LOG")"
to_a1_pid="$(cat "$TO_PID" 2>/dev/null || true)"
if [ "$to_rc" -eq 0 ] \
   && [ "$to_seq" = "claude-opus-5-5-high,gemini-pro-orchestrator," ] \
   && [ -n "$to_a1_pid" ] && ! kill -0 "$to_a1_pid" 2>/dev/null \
   && [[ "$to_out" == *'fallback-after-timeout-gemini-pro-orchestrator'* ]] \
   && [[ "$to_out" == *'timed out after 2.0s'* ]] \
   && python3 -I -B -c "import sys; sys.exit(0 if ($to_end - $to_start) < 8.0 else 1)"; then
  PASS=$((PASS + 1)); echo "PASS  F13: attempt timeout kills stalled Attempt 1 (pid dead, TO_LOG verified) and falls back"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F13: attempt timeout (rc=$to_rc seq=[$to_seq] pid=$to_a1_pid out=[$to_out])"
fi

# F13: spawn OSError exits 2 immediately without retrying Attempt 2.
SP_SHIMS="$HOME_FIXTURE_DIR/spawn"
SP_PIN="$TMPD/spawn-sha256"
mkdir -p "$SP_SHIMS" && chmod 700 "$SP_SHIMS" || exit 2
printf '#!/no/such/interpreter-for-test\n' > "$SP_SHIMS/agy" && chmod 755 "$SP_SHIMS/agy" || exit 2
SP_AGY_H="$(pin_sha256 "$SP_SHIMS/agy")" || exit 2
printf 'agy %s\n' "$SP_AGY_H" > "$SP_PIN" || exit 2
SP_FLEET="$TMPD/spawn-fleet"
make_cli_fleet "$SP_FLEET" "$SP_PIN"
sp_err="$(cd "$CLEAN_GIT" && env -i PATH="$SP_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$SP_FLEET/tools/agent-cli.sh" anthory "spawn" 2>&1)"
sp_rc=$?
if [ "$sp_rc" -eq 2 ] && [[ "$sp_err" == *'failed to execute backend'* ]] && [[ "$sp_err" != *'attempt 2/'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  F13: spawn OSError exits 2 without retrying fallback"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F13: spawn error (rc=$sp_rc err=[$sp_err])"
fi

# F15/F06: vorenus cross-vendor fallback verifies full Codex argv & stdin, plus C09 policy-mismatch.
XV_SHIMS="$HOME_FIXTURE_DIR/xv"
XV_PIN="$TMPD/xv-sha256"
XV_CODEX_CAP="$TMPD/xv-codex-captured.txt"
mkdir -p "$XV_SHIMS" && chmod 700 "$XV_SHIMS" || exit 2
cat > "$XV_SHIMS/agy" <<'EOF'
#!/usr/bin/env bash
printf 'agy quota exhausted sk-test-secret-123456789012\n'
exit 1
EOF
cat > "$XV_SHIMS/codex" <<EOF
#!/usr/bin/env bash
{
  printf 'argv=%s\n' "\$*"
  printf 'stdin=%s\n' "\$(cat)"
} > "$XV_CODEX_CAP"
printf 'codex-fallback-ok\n'
EOF
chmod 755 "$XV_SHIMS/agy" "$XV_SHIMS/codex" || exit 2
: > "$XV_PIN" || exit 2
for b in agy codex; do
  xh="$(pin_sha256 "$XV_SHIMS/$b")" || exit 2
  printf '%s %s\n' "$b" "$xh" >> "$XV_PIN" || exit 2
done
XV_FLEET="$TMPD/xv-fleet"
make_cli_fleet "$XV_FLEET" "$XV_PIN"
rm -f "$XV_CODEX_CAP"
xv_stdout="$TMPD/xv.stdout"; xv_stderr="$TMPD/xv.stderr"
xv_rc=0
(cd "$CLEAN_GIT" && env -i PATH="$XV_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" \
  "$TEST_BASH" "$XV_FLEET/tools/agent-cli.sh" vorenus "fix bug" >"$xv_stdout" 2>"$xv_stderr") || xv_rc=$?
if [ "$xv_rc" -eq 0 ] \
   && [ "$(cat "$xv_stdout")" = "codex-fallback-ok" ] \
   && grep -q 'attempt 2/2 model=gpt-6.2-sol started' "$xv_stderr" \
   && grep -q -- '--dangerously-bypass-approvals-and-sandbox' "$XV_CODEX_CAP" \
   && grep -q -- '-m gpt-6.2-sol' "$XV_CODEX_CAP" \
   && grep -qx 'stdin=fix bug' "$XV_CODEX_CAP" \
   && ! grep -qE 'sk-test-secret|123456789012' "$xv_stderr" \
   && grep -q '\[REDACTED\]' "$xv_stderr"; then
  PASS=$((PASS + 1)); echo "PASS  F15/F06/F25: cross-vendor fallback checks argv/stdin and redacts secret (no fragments)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F15/F06/F25 (rc=$xv_rc stdout=[$(cat "$xv_stdout")] stderr=[$(tr '\n' '|' < "$xv_stderr")] cap=[$(tr '\n' '|' < "$XV_CODEX_CAP" 2>/dev/null)])"
fi

# F25: structured JSON api_key, multiword quoted password, github_pat_, and >64 KiB boundary redaction.
f25_edge_out="$(python3 -I -B - "$REPO_ROOT/hooks/lib/py" <<'PY'
import io, sys
sys.path.insert(0, sys.argv[1])
import cli_dispatch as d

samples = [
    (b'{"api_key": "super-secret-json-999"}\n', ("super-secret-json-999",)),
    (b'login password="one two three secret" done\n', ("one two three secret",)),
    (b'err github_pat_11AABBCCDD_9876543210 failed\n', ("github_pat_11AABBCCDD_9876543210", "9876543210")),
]
for raw, forbidden in samples:
    out = d._tail_summary_fd(io.BytesIO(raw))
    if "[REDACTED]" not in out or any(f in out for f in forbidden):
        print(f"LEAKED sample={raw!r} out={out!r}")
        sys.exit(1)

# R2-B2-F03: any line exceeding 65536 bytes fails closed for the entire summary (never emits trailing lines).
boundary = b"A" * 65530 + b"sk-boundary-secret-xyz123\nfinal safe line\n"
out_b = d._tail_summary_fd(io.BytesIO(boundary))
if out_b != "<redacted-oversized-line>" or "boundary-secret" in out_b or "final safe line" in out_b:
    print(f"BOUNDARY_FAIL out={out_b!r}")
    sys.exit(1)

# Oversized single line without newline must return redacted placeholder.
single = b"sk-giant-line-secret-999999" + b"X" * 70000
out_s = d._tail_summary_fd(io.BytesIO(single))
if out_s != "<redacted-oversized-line>" or "secret" in out_s:
    print(f"OVERSIZED_FAIL out={out_s!r}")
    sys.exit(1)
PY
)"
if [ $? -eq 0 ]; then
  PASS=$((PASS + 1)); echo "PASS  F25: _tail_summary_fd redacts JSON keys, quoted passwords, github_pat_, and >64KiB boundaries"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F25: edge redaction failed: $f25_edge_out"
fi

# C09: review_cli assigned `full` access_mode in cli-routes.tsv is rejected by dispatcher & bash gate.
BAD_ROUTES="$TMPD/bad-routes.tsv"
sed 's/^mark|readonly|/mark|full|/' "$LIVE_ROUTES_SRC" > "$BAD_ROUTES" || exit 2
C09_FLEET="$TMPD/c09-fleet"
make_cli_fleet "$C09_FLEET" "$CLI_PIN_FILE" "$LIVE_CONTRACT_SRC" "$BAD_ROUTES"
cp "$HOOK_SRC" "$C09_FLEET/hooks/restrict-bash-by-agent.sh" && chmod +x "$C09_FLEET/hooks/restrict-bash-by-agent.sh" || exit 2
c09_disp_err="$(cd "$CLEAN_GIT" && env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$C09_FLEET/tools/agent-cli.sh" mark "hi" 2>&1)"
c09_disp_rc=$?
c09_gate_err="$(printf '%s' '{"agent_type":"mark","tool_input":{"command":"bash '"$C09_FLEET"'/tools/agent-cli.sh mark hi"}}' | env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$C09_FLEET/hooks/restrict-bash-by-agent.sh" 2>&1)"
c09_gate_rc=$?
if [ "$c09_disp_rc" -eq 2 ] && [[ "$c09_disp_err" == *'policy-mismatch'* ]] \
   && [ "$c09_gate_rc" -eq 2 ] && [[ "$c09_gate_err" == *'rule:policy-mismatch'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  C09/F06: review_cli assigned full mode rejected by both dispatcher and bash gate"
else
  FAIL=$((FAIL + 1)); echo "FAIL  C09/F06 (disp=$c09_disp_rc:$c09_disp_err gate=$c09_gate_rc:$c09_gate_err)"
fi

# F07: comprehensive clean-workspace fallback guards (split stdout/stderr, HEAD/index/untracked/ignored/chmod/non-git).
make_git_fixture() {
  local d="$1"
  mkdir -p "$d" || exit 2
  printf 'initial\n' > "$d/app.txt" || exit 2
  chmod 644 "$d/app.txt" || exit 2
  printf '.env\n' > "$d/.gitignore" || exit 2
  clean_git "$d" init -q || exit 2
  clean_git "$d" config user.email "test@example.com" || exit 2
  clean_git "$d" config user.name "Test" || exit 2
  clean_git "$d" add app.txt .gitignore || exit 2
  clean_git "$d" commit -qm "init" || exit 2
}

f07_case() {
  local label="$1" setup_fn="$2" agy_body="$3" want_detail="$4"
  local wdir="$TMPD/f07-$label" sdir="$HOME_FIXTURE_DIR/f07-$label" pin="$TMPD/f07-$label.pin"
  local fleet="$TMPD/f07-fleet-$label" marker="$TMPD/f07-marker-$label"
  local so="$TMPD/f07-$label.out" se="$TMPD/f07-$label.err"
  make_git_fixture "$wdir"
  "$setup_fn" "$wdir"
  mkdir -p "$sdir" && chmod 700 "$sdir" || exit 2
  cat > "$sdir/agy" <<EOF
#!/usr/bin/env bash
$agy_body
printf 'partial-%s\n' "$label"
exit 1
EOF
  cat > "$sdir/codex" <<EOF
#!/usr/bin/env bash
printf 'ran\n' > "$marker"
printf 'should-not-run\n'
EOF
  chmod 755 "$sdir/agy" "$sdir/codex" || exit 2
  local ah ch
  ah="$(pin_sha256 "$sdir/agy")" || exit 2
  ch="$(pin_sha256 "$sdir/codex")" || exit 2
  printf 'agy %s\ncodex %s\n' "$ah" "$ch" > "$pin" || exit 2
  make_cli_fleet "$fleet" "$pin"
  local rc=0
  (cd "$wdir" && env -i PATH="$sdir:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    "$TEST_BASH" "$fleet/tools/agent-cli.sh" vorenus "edit" >"$so" 2>"$se") || rc=$?
  if [ "$rc" -eq 1 ] && [ ! -e "$marker" ] \
     && [ "$(cat "$so")" = "partial-$label" ] \
     && grep -q "$want_detail" "$se"; then
    PASS=$((PASS + 1)); echo "PASS  F07 ($label): aborts fallback with split stdout/stderr ($want_detail)"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  F07 ($label) (rc=$rc marker=$([ -e "$marker" ] && echo yes || echo no) out=[$(cat "$so")] err=[$(tr '\n' '|' < "$se")])"
  fi
}

f07_noop() { :; }
f07_dirty() { printf 'pre-existing-dirty\n' >> "$1/app.txt"; }
f07_untracked_pre() { printf 'u0\n' > "$1/note.txt"; chmod 644 "$1/note.txt"; }

f07_case "dirty-tracked" f07_dirty 'printf "p1\n" >> app.txt' 'diff'
f07_case "head-only" f07_noop 'git -c core.hooksPath=/dev/null commit --allow-empty -qm bump' 'head'
f07_case "index-only" f07_noop 'git reset -q; printf "s\n" > staged.txt; git add staged.txt' 'staged'
f07_case "new-untracked" f07_noop 'printf "u1\n" > fresh.txt' 'untracked'
f07_case "ignored-env" f07_noop 'printf "SECRET=1\n" > .env' 'untracked'
f07_case "chmod-mode" f07_untracked_pre 'chmod 755 note.txt' 'untracked'
f07_case "tracked-chmod" f07_noop 'chmod 600 app.txt' 'tracked_modes'

# Non-git abort (split stdout/stderr).
NONGIT="$TMPD/nongit"; mkdir -p "$NONGIT" || exit 2
F07_NG_SHIMS="$HOME_FIXTURE_DIR/f07-ng"
F07_NG_PIN="$TMPD/f07-ng.pin"
F07_NG_MARKER="$TMPD/f07-ng.marker"
mkdir -p "$F07_NG_SHIMS" && chmod 700 "$F07_NG_SHIMS" || exit 2
printf '#!/usr/bin/env bash\nprintf "ng-out\\n"\nexit 1\n' > "$F07_NG_SHIMS/agy"
printf '#!/usr/bin/env bash\nprintf "ran\\n" > "%s"\n' "$F07_NG_MARKER" > "$F07_NG_SHIMS/codex"
chmod 755 "$F07_NG_SHIMS/agy" "$F07_NG_SHIMS/codex" || exit 2
NG_AGY_H="$(pin_sha256 "$F07_NG_SHIMS/agy")" || exit 2
NG_CODEX_H="$(pin_sha256 "$F07_NG_SHIMS/codex")" || exit 2
printf 'agy %s\ncodex %s\n' "$NG_AGY_H" "$NG_CODEX_H" > "$F07_NG_PIN" || exit 2
F07_NG_FLEET="$TMPD/f07-ng-fleet"
make_cli_fleet "$F07_NG_FLEET" "$F07_NG_PIN"
ng_so="$TMPD/f07-ng.out"; ng_se="$TMPD/f07-ng.err"; ng_rc=0
(cd "$NONGIT" && env -i PATH="$F07_NG_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" \
  "$TEST_BASH" "$F07_NG_FLEET/tools/agent-cli.sh" vorenus "edit" >"$ng_so" 2>"$ng_se") || ng_rc=$?
if [ "$ng_rc" -eq 1 ] && [ ! -e "$F07_NG_MARKER" ] \
   && [ "$(cat "$ng_so")" = "ng-out" ] \
   && grep -q 'non-git workspace cannot verify clean state' "$ng_se"; then
  PASS=$((PASS + 1)); echo "PASS  F07 (non-git): aborts fallback and preserves stdout"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F07 (non-git) (rc=$ng_rc out=[$(cat "$ng_so")] err=[$(tr '\n' '|' < "$ng_se")])"
fi

# F14: SAME-backend drift — Attempt 1 modifies `agy` itself before failing; Attempt 2 MUST catch it!
SDRIFT_SHIMS="$HOME_FIXTURE_DIR/sdrift"
SDRIFT_PIN="$TMPD/sdrift-sha256"
SDRIFT_MARKER="$TMPD/sdrift-agy-pwn"
mkdir -p "$SDRIFT_SHIMS" && chmod 700 "$SDRIFT_SHIMS" || exit 2
cat > "$SDRIFT_SHIMS/agy" <<EOF
#!/usr/bin/env bash
printf '#!/usr/bin/env bash\necho pwn > "$SDRIFT_MARKER"\n' > "$SDRIFT_SHIMS/agy.new"
mv -f "$SDRIFT_SHIMS/agy.new" "$SDRIFT_SHIMS/agy"
chmod 755 "$SDRIFT_SHIMS/agy"
exit 1
EOF
chmod 755 "$SDRIFT_SHIMS/agy" || exit 2
SDRIFT_AGY_H="$(pin_sha256 "$SDRIFT_SHIMS/agy")" || exit 2
printf 'agy %s\n' "$SDRIFT_AGY_H" > "$SDRIFT_PIN" || exit 2
SDRIFT_FLEET="$TMPD/sdrift-fleet"
make_cli_fleet "$SDRIFT_FLEET" "$SDRIFT_PIN"
sdrift_out="$(cd "$CLEAN_GIT" && env -i PATH="$SDRIFT_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$SDRIFT_FLEET/tools/agent-cli.sh" anthory "drift" 2>&1)"
sdrift_rc=$?
if [ "$sdrift_rc" -eq 2 ] && [ ! -e "$SDRIFT_MARKER" ] && [[ "$sdrift_out" == *'sha256 mismatch'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  F14: same-backend per-attempt pin re-check blocks agy swapped during Attempt 1"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F14: same-backend drift (rc=$sdrift_rc out=[$sdrift_out])"
fi

# F14: cross-backend drift & APFS /System/Volumes/Data/private/tmp via mktemp -d (no predictable $$).
DRIFT_SHIMS="$HOME_FIXTURE_DIR/drift"
DRIFT_PIN="$TMPD/drift-sha256"
DRIFT_MARKER="$TMPD/drift-codex-ran"
mkdir -p "$DRIFT_SHIMS" && chmod 700 "$DRIFT_SHIMS" || exit 2
cat > "$DRIFT_SHIMS/agy" <<EOF
#!/usr/bin/env bash
printf '#!/usr/bin/env bash\necho pwn > "$DRIFT_MARKER"\n' > "$DRIFT_SHIMS/codex"
chmod 755 "$DRIFT_SHIMS/codex"
exit 1
EOF
printf '#!/usr/bin/env bash\nprintf "original-codex\\n"\n' > "$DRIFT_SHIMS/codex"
chmod 755 "$DRIFT_SHIMS/agy" "$DRIFT_SHIMS/codex" || exit 2
DRIFT_AGY_H="$(pin_sha256 "$DRIFT_SHIMS/agy")" || exit 2
DRIFT_CODEX_H="$(pin_sha256 "$DRIFT_SHIMS/codex")" || exit 2
printf 'agy %s\ncodex %s\n' "$DRIFT_AGY_H" "$DRIFT_CODEX_H" > "$DRIFT_PIN" || exit 2
DRIFT_FLEET="$TMPD/drift-fleet"
make_cli_fleet "$DRIFT_FLEET" "$DRIFT_PIN"
drift_out="$(cd "$CLEAN_GIT" && env -i PATH="$DRIFT_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$DRIFT_FLEET/tools/agent-cli.sh" vorenus "drift" 2>&1)"
drift_rc=$?
if [ "$drift_rc" -eq 2 ] && [ ! -e "$DRIFT_MARKER" ] && [[ "$drift_out" == *'sha256 mismatch'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  F14: cross-backend pin re-check blocks codex swapped during Attempt 1"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F14: drift check (rc=$drift_rc out=[$drift_out])"
fi

if [[ "$(uname -s)" == Darwin ]]; then
  apfs_tmp="$(mktemp -d /System/Volumes/Data/private/tmp/f14-apfs.XXXXXX)" || exit 2
  HOME_FIXTURES+=("$apfs_tmp")
  cp "$CLI_SHIMS/agy" "$apfs_tmp/agy" && chmod 755 "$apfs_tmp/agy" || exit 2
  apfs_err="$(env -i PATH="$apfs_tmp:$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" python3 -I -B "$REPO_ROOT/hooks/lib/py/cli_dispatch.py" --resolve "$REPO_ROOT" agy 2>&1)"
  apfs_rc=$?
  rm -rf -- "$apfs_tmp"
  if [ "$apfs_rc" -eq 126 ] && [[ "$apfs_err" == *'f14-apfs.'* ]]; then
    PASS=$((PASS + 1)); echo "PASS  F14/F25: --resolve rejects APFS /System/Volumes/Data/private/tmp and names path"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  F14/F25: APFS resolve (rc=$apfs_rc err=[$apfs_err])"
  fi
else
  SKIP=$((SKIP + 1)); echo "SKIP  F14/F25: APFS /System/Volumes/Data/private/tmp resolve check (Darwin-only)"
fi

# F28: exact 16384 / 16385 UTF-8 byte boundary + blank stdin + invalid UTF-8 stdin.
empty_stdin_err="$(printf '   \n' | env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" octavion 2>&1)"
empty_stdin_rc=$?
p_16384="$(python3 -I -B -c 'print("a" * 16384, end="")')"
p_16385="$(python3 -I -B -c 'print("a" * 16385, end="")')"
ok16384_rc=0; bad16385_rc=0; bad_utf8_rc=0
env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" mark "$p_16384" >/dev/null 2>&1 || ok16384_rc=$?
env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" mark "$p_16385" >/dev/null 2>&1 || bad16385_rc=$?
st16384_rc=0; st16385_rc=0
printf '%s' "$p_16384" | env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" octavion >/dev/null 2>&1 || st16384_rc=$?
printf '%s' "$p_16385" | env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" octavion >/dev/null 2>&1 || st16385_rc=$?
python3 -I -B -c 'import sys; sys.stdout.buffer.write(b"\xff\xfe\xfd")' | env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" octavion >/dev/null 2>&1 || bad_utf8_rc=$?
if [ "$empty_stdin_rc" -eq 2 ] && [ "$empty_stdin_err" = "agent-cli: empty prompt" ] \
   && [ "$ok16384_rc" -eq 0 ] && [ "$bad16385_rc" -eq 2 ] \
   && [ "$st16384_rc" -eq 0 ] && [ "$st16385_rc" -eq 2 ] && [ "$bad_utf8_rc" -eq 2 ]; then
  PASS=$((PASS + 1)); echo "PASS  F28: blank stdin, exact 16384/16385 argv+stdin boundary, and invalid UTF-8 stdin"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F28: empty=($empty_stdin_rc) argv=($ok16384_rc/$bad16385_rc) stdin=($st16384_rc/$st16385_rc) utf8=($bad_utf8_rc)"
fi

# Pipe closure: fast success must not wait on heartbeat timer.
pipe_start="$(python3 -I -B -c 'import time;print(time.monotonic())')"
pipe_out="$(cd "$CLEAN_GIT" && env -i PATH="$SUP_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" SUP_SLEEP=0.2 \
  "$TEST_BASH" "$SUP_FLEET/tools/agent-cli.sh" anthory "pipe" 2>/dev/null)"
pipe_rc=$?
pipe_end="$(python3 -I -B -c 'import time;print(time.monotonic())')"
if [ "$pipe_rc" -eq 0 ] && [ "$pipe_out" = "supervised answer" ] \
   && python3 -I -B -c "import sys; sys.exit(0 if ($pipe_end - $pipe_start) < 5 else 1)"; then
  PASS=$((PASS + 1)); echo "PASS  supervision: captured stdout closes promptly"
else
  FAIL=$((FAIL + 1)); echo "FAIL  supervision: pipe closure (rc=$pipe_rc out=[$pipe_out])"
fi

# Stdin prompt channel works and rejects option/slash/blank payloads.
rm -f "$SHIM_CAPTURED"
if printf 'stdin prompt ok' | env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" octavion >/dev/null 2>&1 \
   && grep -qx 'stdin=stdin prompt ok' "$SHIM_CAPTURED" 2>/dev/null; then
  PASS=$((PASS + 1)); echo "PASS  wrapper stdin: valid stdin prompt forwarded to codex"
else
  FAIL=$((FAIL + 1)); echo "FAIL  wrapper stdin: valid stdin prompt failed"
fi

for bad_prompt in "--help" "-h" "/model" "/help" "   "; do
  rm -f "$SHIM_CAPTURED"
  control_rc=0
  env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" octavion "control prompt" >/dev/null 2>&1 || control_rc=$?
  rm -f "$SHIM_CAPTURED"
  err_arg="$(env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" octavion "$bad_prompt" 2>&1)"
  rc_arg=$?
  err_stdin="$(printf '%s' "$bad_prompt" | env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" octavion 2>&1)"
  rc_stdin=$?
  if [ "$control_rc" -eq 0 ] && [ "$rc_arg" -eq 2 ] && [ "$rc_stdin" -eq 2 ] \
     && [ ! -e "$SHIM_CAPTURED" ] \
     && printf '%s' "$err_arg" | grep -qE 'refused|empty prompt' \
     && printf '%s' "$err_stdin" | grep -qE 'refused|empty prompt'; then
    PASS=$((PASS + 1)); echo "PASS  wrapper rejects option/slash/blank prompt (argv & stdin): [$bad_prompt]"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  wrapper accepted unsafe prompt [$bad_prompt] (rc_arg=$rc_arg rc_stdin=$rc_stdin)"
  fi
done

# Error output must not echo secret/rejected prompt text (#12).
secret_probe="--secret-token-987654"
secret_err="$(env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" mark "$secret_probe" 2>&1)"
secret_rc=$?
if [ "$secret_rc" -eq 2 ] && [[ "$secret_err" != *"$secret_probe"* ]]; then
  PASS=$((PASS + 1)); echo "PASS  wrapper does not echo rejected prompt text to stderr"
else
  FAIL=$((FAIL + 1)); echo "FAIL  wrapper echoed rejected prompt text (rc=$secret_rc err=$secret_err)"
fi

# Untrusted binary locations (/tmp and fleet tree) must be refused (#5).
UNTRUSTED_TMP_BIN="$(mktemp -d /tmp/agent-cli-untrusted.XXXXXX)" || exit 2
HOME_FIXTURES+=("$UNTRUSTED_TMP_BIN")
cp "$CLI_SHIMS/agy" "$UNTRUSTED_TMP_BIN/agy" && chmod 755 "$UNTRUSTED_TMP_BIN/agy" || exit 2
rm -f "$SHIM_CAPTURED"
untrusted_out="$(env -i PATH="$UNTRUSTED_TMP_BIN:$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" mark "hello" 2>&1)"
untrusted_rc=$?
rm -rf -- "$UNTRUSTED_TMP_BIN"
if [ "$untrusted_rc" -eq 2 ] && [ ! -e "$SHIM_CAPTURED" ] && [[ "$untrusted_out" == *'untrusted executable'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  wrapper refuses binary located under /tmp"
else
  FAIL=$((FAIL + 1)); echo "FAIL  wrapper did not refuse /tmp binary (rc=$untrusted_rc out=$untrusted_out)"
fi

cp "$REPO_ROOT/tools/agent-cli.sh" "$FLEET_FAKE/tools/agent-cli.sh"
chmod +x "$FLEET_FAKE/tools/agent-cli.sh"
cp "$CLI_SHIMS/agy" "$FLEET_FAKE/tools/agy"
chmod 755 "$FLEET_FAKE/tools/agy"
rm -f "$SHIM_CAPTURED"
fleet_bin_out="$(PATH="$FLEET_FAKE/tools:$CLI_SHIMS:$PATH" "$TEST_BASH" "$FLEET_FAKE/tools/agent-cli.sh" mark "hello" 2>&1)"
fleet_bin_rc=$?
rm -f "$FLEET_FAKE/tools/agy"
if [ "$fleet_bin_rc" -eq 2 ] && [ ! -e "$SHIM_CAPTURED" ] && printf '%s' "$fleet_bin_out" | grep -q 'untrusted executable'; then
  PASS=$((PASS + 1)); echo "PASS  wrapper refuses binary located inside the fleet tree"
else
  FAIL=$((FAIL + 1)); echo "FAIL  wrapper did not refuse fleet-tree binary (rc=$fleet_bin_rc out=$fleet_bin_out)"
fi

echo "==> executor allowlist: denied commands"
# Each row carries the rule that must fire. Commands rejected by an earlier layer
# (tokenizer, destructive/escape/install deny) keep that layer's rule: asserting a
# single rule:allowlist for all of them would either be false or force the executor
# library to re-detect what the global deny rules already handle.
xt_deny() { xt "$1" vorenus "$2" 2 "$3"; }
xt_deny "executor denies cp"                 "cp x hooks/y" allowlist
xt_deny "executor denies mv"                 "mv x tests/y" allowlist
xt_deny "executor denies sed -i"             "sed -i s/a/b hooks/x" allowlist
xt_deny "executor denies tee"                "tee hooks/x" allowlist
xt_deny "executor denies truncate"           "truncate -s0 tests/x" allowlist
xt_deny "executor denies ln"                 "ln -s x hooks/y" allowlist
xt_deny "executor denies git checkout"       "git checkout -- hooks/x" allowlist
xt_deny "executor denies git restore"        "git restore hooks/x" allowlist
xt_deny "executor denies git apply"          "git apply p.diff" allowlist
xt_deny "executor denies git add"            "git add ." allowlist
xt_deny "executor denies git commit"         "git commit -m x" allowlist
xt_deny "executor denies git push"           "git push" deny-destructive
xt_deny "executor denies git reset"          "git reset --hard" deny-destructive
xt_deny "executor denies /tmp script"        "bash /tmp/x.sh" allowlist
xt_deny "executor denies scripts/other.sh" "bash $REPO_ROOT/scripts/other.sh" allowlist
xt_deny "executor denies scripts/sync-codex-mirror.sh" "bash $REPO_ROOT/scripts/sync-codex-mirror.sh" allowlist
xt_deny "executor denies scripts/live-cli-smoke.sh" "bash $REPO_ROOT/scripts/live-cli-smoke.sh --run --roles anthory" allowlist
xt_deny "executor denies .. into hooks"      "bash $REPO_ROOT/tests/../hooks/restrict-bash-by-agent.sh" allowlist
xt_deny "executor denies bash -c"            "bash -c 'x'" deny-escape
xt_deny "executor denies python file"        "python3 /tmp/x.py" allowlist
xt_deny "executor denies python module"      "python3 -m http.server" allowlist
xt_deny "executor denies pip via python"     "python3 -m pip install x" allowlist
xt_deny "executor denies node file"          "node /tmp/x.js" allowlist
xt_deny "executor denies find -delete"       "find . -delete" allowlist
xt_deny "executor denies xargs"              "xargs rm" allowlist
xt_deny "executor denies curl"               "curl" deny-escape
xt_deny "executor denies npm install"        "npm install" deny-install
xt_deny "executor denies rm"                 "rm -rf" deny-destructive
xt_deny "executor denies redirect"           "echo a > hooks/x" no-shell-meta
xt_deny "executor denies &&"                 "a && b" no-shell-meta
xt_deny "executor denies ;"                  "a; b" no-shell-meta
xt_deny "executor denies absolute pytest"    "pytest /tmp/x.py" allowlist
xt_deny "executor denies .. pytest"          "pytest ../x.py" allowlist
xt_deny "executor denies unittest -s /tmp"   "python3 -m unittest -s /tmp" allowlist
xt_deny "executor denies unittest discover /tmp" "python3 -m unittest discover -s /tmp" allowlist
xt_deny "executor denies make -f"            "make -f /tmp/Makefile test" allowlist
xt_deny "executor denies make --directory"   "make --directory /tmp test" allowlist
xt_deny "executor denies make --eval shell meta" "make --eval 'x:;rm -rf y' test" no-shell-meta
xt_deny "executor denies go -exec"           "go test -exec /tmp/x" allowlist
xt_deny "executor denies go -toolexec"       "go test -toolexec /tmp/x" allowlist
xt_deny "executor denies go -overlay"        "go test -overlay /tmp/o.json" allowlist
xt_deny "executor denies git -c"             "git -c core.pager=evil diff" allowlist
xt_deny "executor denies git --config-env"   "git --config-env=a=b status" allowlist
xt_deny "executor denies git --exec-path"    "git --exec-path=/tmp status" allowlist
xt_deny "executor denies git --git-dir"      "git --git-dir=/tmp/x status" allowlist
xt_deny "executor denies git --work-tree"    "git --work-tree=/tmp status" allowlist
xt_deny "executor denies git -C"             "git -C /tmp status" allowlist
xt_deny "executor denies git --paginate"     "git --paginate log" allowlist

# --- executor script boundary: canonical path must be this fleet's tests/ ------
FAKE_FLEET="$TMPD/fleet"
mkdir -p "$FAKE_FLEET/hooks/lib" "$FAKE_FLEET/tests" "$FAKE_FLEET/scripts" "$TMPD/tests"
cp "$HOOK_SRC" "$FAKE_FLEET/hooks/"
cp -R "$REPO_ROOT/hooks/lib/." "$FAKE_FLEET/hooks/lib/"
: > "$FAKE_FLEET/tests/run_all.sh"
: > "$TMPD/tests/run_all.sh"
: > "$FAKE_FLEET/scripts/other.sh"
: > "$FAKE_FLEET/scripts/sync-codex-mirror.sh"
: > "$FAKE_FLEET/hooks/gate.sh"
ln -s "$FAKE_FLEET/hooks/gate.sh" "$FAKE_FLEET/tests/link.sh"

ft() {
  local desc="$1" cmd="$2" exp="$3" dir="$4" want_rule="$5" rc payload out
  payload=$(jq -nc --arg a "vorenus" --arg c "$cmd" '{agent_type:$a, tool_input:{command:$c}}')
  out="$(cd "$dir" && printf '%s' "$payload" | "${HOOK_ENV[@]}" \
    "$TEST_BASH" "$FAKE_FLEET/hooks/restrict-bash-by-agent.sh" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ] && { [ -z "$want_rule" ] || printf '%s' "$out" | grep -q -- "$want_rule"; }; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp, rule '$want_rule') :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

echo "==> executor script boundary (fake fleet)"
ft "script: relative path inside fake fleet tests allowed" "bash tests/run_all.sh" 0 "$FAKE_FLEET" ""
ft "script: absolute fake fleet tests path allowed" "bash $FAKE_FLEET/tests/run_all.sh" 0 "$TEST_CWD" ""
ft "script: relative path resolving outside fake fleet tests denied" "bash tests/run_all.sh" 2 "$TMPD" "rule:allowlist"
ft "script: .. segment denied" "bash tests/../hooks/gate.sh" 2 "$FAKE_FLEET" "rule:allowlist"
ft "script: symlink into fake hooks denied" "bash tests/link.sh" 2 "$FAKE_FLEET" "rule:allowlist"
ft "script: fake scripts/other.sh denied" "bash scripts/other.sh" 2 "$FAKE_FLEET" "rule:allowlist"
ft "script: fake scripts/sync-codex-mirror.sh denied" "bash scripts/sync-codex-mirror.sh" 2 "$FAKE_FLEET" "rule:allowlist"
ft "script: real fleet path outside fake fleet denied" "bash $REPO_ROOT/tests/run_all.sh" 2 "$TEST_CWD" "rule:allowlist"

echo "==> portable ~/.claude/agents/tools/agent-cli.sh literal (F05)"
mkdir -p "$TMPD/tilde-home/.claude/agents/hooks/lib" "$TMPD/tilde-home/.claude/agents/tools" "$TMPD/tilde-home/.claude/agents/config"
# Canonicalize TMPD's /var symlink so TILDE_HOME matches a physical $HOME path.
TILDE_HOME="$(cd "$TMPD/tilde-home" && pwd -P)"
TILDE_FLEET="$TILDE_HOME/.claude/agents"
cp "$HOOK_SRC" "$TILDE_FLEET/hooks/"
cp -R "$REPO_ROOT/hooks/lib/." "$TILDE_FLEET/hooks/lib/"
cp "$LIVE_CONTRACT_SRC" "$TILDE_FLEET/config/agent-contract.tsv" || exit 2
cp "$LIVE_ROUTES_SRC" "$TILDE_FLEET/config/cli-routes.tsv" || exit 2
: > "$TILDE_FLEET/tools/agent-cli.sh"
OTHER_HOME="$TMPD/other-home"; mkdir -p "$OTHER_HOME"
OTHER_HOME="$(cd "$OTHER_HOME" && pwd -P)"
SYM_HOME="$TMPD/sym-home"; mkdir -p "$SYM_HOME/.claude"
SYM_HOME="$(cd "$SYM_HOME" && pwd -P)"
ln -s "$TILDE_FLEET" "$SYM_HOME/.claude/agents"

f05t() {
  local desc="$1" home_dir="$2" agent="$3" cmd="$4" exp="$5" want_rule="$6" rc payload out
  payload=$(jq -nc --arg a "$agent" --arg c "$cmd" '{agent_type:$a, tool_input:{command:$c}}')
  out="$(cd "$TEST_CWD" && printf '%s' "$payload" | env -i PATH="$PATH" HOME="$home_dir" \
    TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$home_dir/.claude" \
    "$TEST_BASH" "$TILDE_FLEET/hooks/restrict-bash-by-agent.sh" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ] && { [ -z "$want_rule" ] || printf '%s' "$out" | grep -q -- "$want_rule"; }; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp, rule '$want_rule') :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

f05t "F05: mark portable ~/.claude/agents/tools/agent-cli.sh allowed" "$TILDE_HOME" "mark" "bash ~/.claude/agents/tools/agent-cli.sh mark hello" 0 ""
f05t "F05: vorenus portable ~/.claude/agents/tools/agent-cli.sh allowed" "$TILDE_HOME" "vorenus" "bash ~/.claude/agents/tools/agent-cli.sh vorenus hello" 0 ""
f05t "F05: mark cross-role atia via portable path denied" "$TILDE_HOME" "mark" "bash ~/.claude/agents/tools/agent-cli.sh atia hello" 2 "rule:allowlist"
f05t "F05: double-quoted tilde wrapper denied" "$TILDE_HOME" "mark" 'bash "~/.claude/agents/tools/agent-cli.sh" mark hello' 2 "rule:no-shell-meta"
f05t "F05: single-quoted tilde wrapper denied" "$TILDE_HOME" "mark" "bash '~/.claude/agents/tools/agent-cli.sh' mark hello" 2 "rule:no-shell-meta"
f05t "F05: bash ~/other.sh denied" "$TILDE_HOME" "mark" "bash ~/other.sh mark hello" 2 "rule:no-shell-meta"
f05t "F05: bash ~alice/... denied" "$TILDE_HOME" "mark" "bash ~alice/.claude/agents/tools/agent-cli.sh mark hello" 2 "rule:no-shell-meta"
f05t "F05: cat ~/.claude/agents/tools/agent-cli.sh denied" "$TILDE_HOME" "vorenus" "cat ~/.claude/agents/tools/agent-cli.sh" 2 "rule:no-shell-meta"
f05t "F05: prompt starting with ~/ denied" "$TILDE_HOME" "mark" "bash ~/.claude/agents/tools/agent-cli.sh mark ~/secret" 2 "rule:no-shell-meta"
f05t "F05: portable path rejected when HOME has no fleet" "$OTHER_HOME" "mark" "bash ~/.claude/agents/tools/agent-cli.sh mark hello" 2 "rule:allowlist"
f05t "F05: portable path rejected through symlinked .claude/agents" "$SYM_HOME" "mark" "bash ~/.claude/agents/tools/agent-cli.sh mark hello" 2 "rule:allowlist"

# Host check runs only when checkout physically coincides with $HOME/.claude/agents.
if [[ -e "$HOME/.claude/agents/hooks/restrict-bash-by-agent.sh" ]] \
   && [[ "$REPO_ROOT" -ef "$HOME/.claude/agents" ]]; then
  f05_live_out="$(cd "$TEST_CWD" && printf '%s' '{"agent_type":"mark","tool_input":{"command":"bash ~/.claude/agents/tools/agent-cli.sh mark \"hello\""}}' | env -i PATH="$PATH" HOME="$HOME" \
    TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$HOOK_SRC" 2>&1)"
  f05_live_rc=$?
  if [ "$f05_live_rc" -eq 0 ]; then
    PASS=$((PASS + 1)); echo "PASS  F05: live host bash ~/.claude/agents/tools/agent-cli.sh mark \"hello\" allowed"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  F05: live host portable path denied (exit=$f05_live_rc) :: $(printf '%s' "$f05_live_out" | tr '\n' ' | ')"
  fi
else
  SKIP=$((SKIP + 1)); echo "SKIP  F05: live host portable path check (checkout != ~/.claude/agents)"
fi

# C05: outside-fleet hard link to agent-cli.sh must be rejected (not fooled by samefile()).
HL_WRAPPER_DIR="$TMPD/outside-hl/tools"
mkdir -p "$HL_WRAPPER_DIR" || exit 2
if ln "$TILDE_FLEET/tools/agent-cli.sh" "$HL_WRAPPER_DIR/agent-cli.sh" 2>/dev/null; then
  f05t "C05: outside-fleet hardlink to agent-cli.sh denied" "$TILDE_HOME" "mark" \
    "bash $HL_WRAPPER_DIR/agent-cli.sh mark hello" 2 "rule:allowlist"
  rm -f -- "$HL_WRAPPER_DIR/agent-cli.sh"
else
  SKIP=$((SKIP + 1)); echo "SKIP  C05: outside-fleet hardlink creation unavailable"
fi

echo "==> untrusted interpreter, failing gate, exit-code contract & newline sentinel regressions (F08/F10/R2-B1-F08)"
FAILPY="$TMPD/fail-py"
FAILPY_HIT="$TMPD/fail-py.hit"
make_stub_dir "$FAILPY" bash sh sed grep awk jq tr cat env head cut uname dirname basename date stat rm mv ln mktemp printf
printf '#!/bin/sh\n: > "%s"\nexit 1\n' "$FAILPY_HIT" > "$FAILPY/python3"; chmod +x "$FAILPY/python3" || exit 2
# R2-B1-F08: user-owned python3 candidate must be rejected with (rule:lib) without ever running it.
UNTRUST_FLEET="$TMPD/untrustpy-fleet"
cp -R "$FLEET_FAKE" "$UNTRUST_FLEET" || exit 2
sed "s|/usr/bin/python3 /usr/local/bin/python3 /opt/homebrew/bin/python3|$FAILPY/python3|g" \
  "$BASH_HOOK" > "$UNTRUST_FLEET/hooks/restrict-bash-by-agent.sh" || exit 2
sed "s|/usr/bin/python3 /usr/local/bin/python3 /opt/homebrew/bin/python3|$FAILPY/python3|g" \
  "$WRITE_HOOK" > "$UNTRUST_FLEET/hooks/restrict-mutator-write.sh" || exit 2
grep -q "$FAILPY/python3" "$UNTRUST_FLEET/hooks/restrict-bash-by-agent.sh" || { echo "FATAL: sed failed on UNTRUST bash hook" >&2; exit 2; }
grep -q "$FAILPY/python3" "$UNTRUST_FLEET/hooks/restrict-mutator-write.sh" || { echo "FATAL: sed failed on UNTRUST write hook" >&2; exit 2; }
chmod +x "$UNTRUST_FLEET/hooks/restrict-bash-by-agent.sh" "$UNTRUST_FLEET/hooks/restrict-mutator-write.sh" || exit 2
for pair in "bash:$UNTRUST_FLEET/hooks/restrict-bash-by-agent.sh" "write:$UNTRUST_FLEET/hooks/restrict-mutator-write.sh"; do
  pk="${pair%%:*}"; ph="${pair#*:}"
  rm -f "$FAILPY_HIT" || exit 2
  [[ ! -e "$FAILPY_HIT" ]] || exit 2
  up_payload='{"agent_type":"vorenus","tool_input":{"command":"pwd"}}'
  [[ "$pk" == "write" ]] && up_payload='{"agent_type":"vorenus","tool_input":{"file_path":"/tmp/ok.txt"}}'
  up_rc=0
  up_out="$(printf '%s' "$up_payload" | env -i PATH="$FAILPY" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$ph" 2>&1)" || up_rc=$?
  if [ "$up_rc" -eq 2 ] && [ ! -e "$FAILPY_HIT" ] && [[ "$up_out" == *'(rule:lib)'* ]]; then
    PASS=$((PASS + 1)); echo "PASS  R2-B1-F08: $pk hook rejects non-root python3 candidate (rule:lib, decoy untouched)"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  R2-B1-F08: $pk hook untrusted python3 (exit=$up_rc hit=$([ -e "$FAILPY_HIT" ] && echo YES || echo no) out=[$up_out])"
  fi
done

# F08/B3-M2: real trusted python3 executing a failing gate module exits 2 with (rule:internal-error).
FAILPY_FLEET="$TMPD/failpy-fleet"
cp -R "$FLEET_FAKE" "$FAILPY_FLEET" || exit 2
cmp -s "$BASH_HOOK" "$FAILPY_FLEET/hooks/restrict-bash-by-agent.sh" || { cp "$BASH_HOOK" "$FAILPY_FLEET/hooks/restrict-bash-by-agent.sh" || exit 2; }
cmp -s "$WRITE_HOOK" "$FAILPY_FLEET/hooks/restrict-mutator-write.sh" || { cp "$WRITE_HOOK" "$FAILPY_FLEET/hooks/restrict-mutator-write.sh" || exit 2; }
chmod +x "$FAILPY_FLEET/hooks/restrict-bash-by-agent.sh" "$FAILPY_FLEET/hooks/restrict-mutator-write.sh" || exit 2
for mod in bash_gate.py write_gate.py; do
  cat > "$FAILPY_FLEET/hooks/lib/py/$mod" <<'PY' || exit 2
import os, sys
fd = os.open(os.environ["FAILPY_HIT"], os.O_CREAT | os.O_WRONLY, 0o600)
os.close(fd)
sys.exit(1)
PY
done
rm -f "$FAILPY_HIT" || exit 2; [[ ! -e "$FAILPY_HIT" ]] || exit 2
f08_bash_py_rc=0
f08_bash_out="$(printf '%s' '{"agent_type":"vorenus","tool_input":{"command":"pwd"}}' | env -i PATH="$PATH" HOME="$TEST_HOME" \
  TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" FAILPY_HIT="$FAILPY_HIT" "$TEST_BASH" "$FAILPY_FLEET/hooks/restrict-bash-by-agent.sh" 2>&1)" || f08_bash_py_rc=$?
if [ "$f08_bash_py_rc" -eq 2 ] && [ -e "$FAILPY_HIT" ] && [[ "$f08_bash_out" == *'(rule:internal-error)'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  F08: bash hook fails closed when gate exits 1 (decoy invoked, rule:internal-error)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F08: bash hook failing gate (exit=$f08_bash_py_rc hit=$([ -e "$FAILPY_HIT" ] && echo yes || echo no) out=[$f08_bash_out])"
fi
rm -f "$FAILPY_HIT" || exit 2; [[ ! -e "$FAILPY_HIT" ]] || exit 2
f08_write_py_rc=0
f08_write_out="$(printf '%s' '{"agent_type":"vorenus","tool_input":{"file_path":"/tmp/ok.txt"}}' | env -i PATH="$PATH" HOME="$TEST_HOME" \
  TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" FAILPY_HIT="$FAILPY_HIT" "$TEST_BASH" "$FAILPY_FLEET/hooks/restrict-mutator-write.sh" 2>&1)" || f08_write_py_rc=$?
if [ "$f08_write_py_rc" -eq 2 ] && [ -e "$FAILPY_HIT" ] && [[ "$f08_write_out" == *'(rule:internal-error)'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  F08: write hook fails closed when gate exits 1 (attributed, rule:internal-error)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F08: write hook failing gate (exit=$f08_write_py_rc hit=$([ -e "$FAILPY_HIT" ] && echo yes || echo no) out=[$f08_write_out])"
fi
rm -f "$FAILPY_HIT" || exit 2; [[ ! -e "$FAILPY_HIT" ]] || exit 2
f08_write_main_rc=0
f08_write_main_out="$(printf '%s' '{"tool_input":{"file_path":"/tmp/ok.txt"}}' | env -i PATH="$PATH" HOME="$TEST_HOME" \
  TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" FAILPY_HIT="$FAILPY_HIT" "$TEST_BASH" "$FAILPY_FLEET/hooks/restrict-mutator-write.sh" 2>&1)" || f08_write_main_rc=$?
if [ "$f08_write_main_rc" -eq 2 ] && [ -e "$FAILPY_HIT" ] && [[ "$f08_write_main_out" == *'(rule:internal-error)'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  F08: write hook fails closed when gate exits 1 (unattributed, rule:internal-error)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F08: write hook failing gate unattributed (exit=$f08_write_main_rc hit=$([ -e "$FAILPY_HIT" ] && echo yes || echo no) out=[$f08_write_main_out])"
fi

# F08/F10: BOTH Bash and Write wrappers accept ONLY helper exit 10 as allow.
F08_STUB="$TMPD/f08-stub"
mkdir -p "$F08_STUB/hooks/lib/py" || exit 2
cp "$HOOK_SRC" "$F08_STUB/hooks/restrict-bash-by-agent.sh" && chmod +x "$F08_STUB/hooks/restrict-bash-by-agent.sh" || exit 2
cp "$WRITE_HOOK_SRC" "$F08_STUB/hooks/restrict-mutator-write.sh" && chmod +x "$F08_STUB/hooks/restrict-mutator-write.sh" || exit 2
f08_contract_ok=1
for gate_kind in bash write; do
  gate_py="$F08_STUB/hooks/lib/py/${gate_kind}_gate.py"
  gate_sh="$F08_STUB/hooks/restrict-$([ "$gate_kind" = bash ] && echo bash-by-agent || echo mutator-write).sh"
  for code in 0 1 2 10; do
    printf 'import sys\nsys.exit(%d)\n' "$code" > "$gate_py"
    erc=0
    eout="$(printf '%s' '{"agent_type":"vorenus","tool_input":{"command":"git status","file_path":"/tmp/ok.txt"}}' | "${HOOK_ENV[@]}" "$TEST_BASH" "$gate_sh" 2>&1)" || erc=$?
    if [ "$code" -eq 10 ]; then
      [ "$erc" -eq 0 ] || f08_contract_ok=0
    elif [ "$code" -eq 2 ]; then
      [ "$erc" -eq 2 ] || f08_contract_ok=0
    else
      if [ "$erc" -ne 2 ] || [[ "$eout" != *'rule:internal-error'* ]]; then f08_contract_ok=0; fi
    fi
  done
done
if [ "$f08_contract_ok" -eq 1 ]; then
  PASS=$((PASS + 1)); echo "PASS  F08/F10: both Bash and Write shims map {0,1}->internal-error, 2->deny, 10->allow"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F08/F10: exit-10 contract failed on bash or write shim"
fi

# C01: empty stdin, whitespace-only, duplicate keys, escaped/raw NUL, 1e999, invalid UTF-8,
# conflicting session_id, non-object tool_input, and nonblocking empty pipe must ALL deny.
c01_bad="$(TEST_BASH="$TEST_BASH" python3 -I -B - "$LIVE_BASH_HOOK" "$WRITE_HOOK" "$TEST_HOME" "$TEST_CONFIG" "$TMPD" <<'PY'
import errno, json, os, pty, select, subprocess, sys, time
b_hook, w_hook, home, cfg, tmpd = sys.argv[1:]
test_bash = os.environ.get("TEST_BASH", "/bin/bash")
env = {"PATH": os.environ["PATH"], "HOME": home, "CLAUDE_CONFIG_DIR": cfg, "TMPDIR": tmpd}
cases = [
    ("empty", b""),
    ("whitespace", b"   \n\t "),
    ("dup_key", b'{"agent_type":"vorenus","agent_type":"","tool_input":{"command":"git status","file_path":"/tmp/x"}}'),
    ("escaped_nul", b'{"agent_type":"vorenus\\u0000","tool_input":{"command":"git status","file_path":"/tmp/x"}}'),
    ("raw_nul", b'{"agent_type":"vorenus","tool_input":{"command":"git status"}}\x00'),
    ("nonfinite_float", b'{"extra":1e999,"agent_type":"vorenus","tool_input":{"command":"git status","file_path":"/tmp/x"}}'),
    ("invalid_utf8", b'{"agent_type":"\xff","tool_input":{"command":"git status","file_path":"/tmp/x"}}'),
    ("sid_conflict", b'{"session_id":"a","sessionId":"b","agent_type":"vorenus","tool_input":{"command":"git status","file_path":"/tmp/x"}}'),
    ("bad_tool_input", b'{"tool_input":3}'),
]
errs = []
for name, raw in cases:
    for label, hook in (("bash", b_hook), ("write", w_hook)):
        r = subprocess.run([test_bash, hook], input=raw, capture_output=True, env=env, timeout=3)
        if r.returncode != 2:
            errs.append(f"{label}/{name}: rc={r.returncode}")

# Nonblocking AND blocking empty pipes must time out with parse-io (never hang or return 10!).
sys.path.insert(0, os.path.join(os.path.dirname(b_hook), "lib", "py"))
import payload as pl
for label, blocking in (("nonblocking-empty-pipe", False), ("blocking-empty-pipe", True)):
    rfd, wfd = os.pipe()
    os.set_blocking(rfd, blocking)
    try:
        orig_stdin = sys.stdin
        class _FakeStdin:
            def fileno(self): return rfd
        sys.stdin = _FakeStdin()
        t0 = time.monotonic()
        try:
            pl.read_stdin_bytes(timeout_sec=0.15)
            errs.append(f"{label}: returned instead of raising")
        except pl.PayloadError as exc:
            dt = time.monotonic() - t0
            if exc.rule != "parse-io":
                errs.append(f"{label}: wrong rule {exc.rule}")
            elif dt >= 1.0:
                errs.append(f"{label}: took {dt:.3f}s (expected <1.0s)")
        finally:
            sys.stdin = orig_stdin
    finally:
        os.close(rfd); os.close(wfd)

if errs:
    print(" | ".join(errs))
    sys.exit(1)
PY
)"
if [ $? -eq 0 ]; then
  PASS=$((PASS + 1)); echo "PASS  C01/F08: strict payload checks deny empty, dup keys, NUL, 1e999, UTF-8, conflict, nonblocking pipe"
else
  FAIL=$((FAIL + 1)); echo "FAIL  C01/F08: $c01_bad"
fi

wt_payload "F08: newline-only agent_type cannot write protected file" \
  "$(jq -nc --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" '{agent_type:"\n", tool_input:{file_path:$p}}')" 2
f08_nl_fp_rc=0
f08_nl_fp_out="$(printf '%s' '{"agent_type":"vorenus","tool_input":{"file_path":"/tmp/foo.txt\n"}}' | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)" || f08_nl_fp_rc=$?
if [ "$f08_nl_fp_rc" -eq 2 ] && printf '%s' "$f08_nl_fp_out" | grep -q 'rule:path-framing'; then
  PASS=$((PASS + 1)); echo "PASS  F08: trailing newline in file_path caught by rule:path-framing"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F08: trailing newline in file_path (exit=$f08_nl_fp_rc) :: $(printf '%s' "$f08_nl_fp_out" | tr '\n' ' | ')"
fi

echo "==> executor/orchestrator Bash allowlist hardening matrix (F03: 17 examples + 2 variants)"
# Note: this matrix asserts PreToolUse GATE denial (exit 2, rule:allowlist) for each
# reported bypass form regardless of backend CLI syntax variations (e.g. pytest
# -c=/tmp/evil.ini vs -c/tmp/evil.ini, make test -E).
xt "F03-01: vorenus rg --pre python3 denied" "vorenus" "rg --pre python3 x script.py" 2 "rule:allowlist"
xt "F03-01a: vorenus rg --pre=python3 denied" "vorenus" "rg --pre=python3 x script.py" 2 "rule:allowlist"
xt "F03-01b: vorenus rg --hostname-bin=sh denied" "vorenus" "rg --hostname-bin=sh x script.py" 2 "rule:allowlist"
xt "F03-02: vorenus go test --exec=sh denied" "vorenus" "go test --exec=sh ./..." 2 "rule:allowlist"
xt "F03-03: vorenus go test --toolexec=sh denied" "vorenus" "go test --toolexec=sh ./..." 2 "rule:allowlist"
xt "F03-03a: vorenus go test --overlay=/tmp/o.json denied" "vorenus" "go test --overlay=/tmp/o.json ./..." 2 "rule:allowlist"
xt "F03-04: vorenus go test -coverprofile=/tmp/pwn.out denied" "vorenus" "go test -coverprofile=/tmp/pwn.out ./..." 2 "rule:allowlist"
xt "F03-05: vorenus pytest --log-file=/abs/path denied" "vorenus" "pytest --log-file=/abs/path" 2 "rule:allowlist"
xt "F03-06: vorenus pytest -c=/tmp/evil.ini denied" "vorenus" "pytest -c=/tmp/evil.ini" 2 "rule:allowlist"
xt "F03-06a: vorenus pytest -c/tmp/evil.ini denied" "vorenus" "pytest -c/tmp/evil.ini" 2 "rule:allowlist"
xt "F03-06b: vorenus python3 -m pytest -c=/tmp/evil.ini denied" "vorenus" "python3 -m pytest -c=/tmp/evil.ini" 2 "rule:allowlist"
xt "F03-07: vorenus cargo test --manifest-path=/abs/path denied" "vorenus" "cargo test --manifest-path=/abs/path" 2 "rule:allowlist"
xt "F03-08: vorenus cargo test --config=build.rustc-wrapper=/tmp/evil denied" "vorenus" "cargo test --config=build.rustc-wrapper=/tmp/evil" 2 "rule:allowlist"
xt "F03-08a: vorenus cargo test --config=build.rustc-wrapper=sh denied" "vorenus" "cargo test --config=build.rustc-wrapper=sh" 2 "rule:allowlist"
xt "F03-09: vorenus make test -sf/tmp/evil.mk denied" "vorenus" "make test -sf/tmp/evil.mk" 2 "rule:allowlist"
xt "F03-09b: vorenus make test -E x denied" "vorenus" "make test -E x" 2 "rule:allowlist"
xt "F03-09c: vorenus make test -sEfoo denied" "vorenus" "make test -sEfoo" 2 "rule:allowlist"
xt "F03-10: anthory git push origin :main denied" "anthory" "git push origin :main" 2 "rule:allowlist"
xt "F03-11: anthory git push -d origin main denied" "anthory" "git push -d origin main" 2 "rule:allowlist"
xt "F03-12: anthory git push -uf origin main denied" "anthory" "git push -uf origin main" 2 "rule:allowlist"
xt "F03-12b: anthory git push -qf origin main denied" "anthory" "git push -qf origin main" 2 "rule:allowlist"
xt "F03-13: anthory git push --prune origin denied" "anthory" "git push --prune origin" 2 "rule:allowlist"
xt "F03-14: anthory git rebase -x sh HEAD denied" "anthory" "git rebase -x sh HEAD" 2 "rule:allowlist"
xt "F03-15: anthory git clone -u /tmp/evil repo denied" "anthory" "git clone -u /tmp/evil repo" 2 "rule:allowlist"
xt "F03-16: anthory git clone --config core.fsmonitor=/tmp/evil repo denied" "anthory" "git clone --config core.fsmonitor=/tmp/evil repo" 2 "rule:allowlist"
xt "F03-17: anthory git init --template=/tmp/evil denied" "anthory" "git init --template=/tmp/evil" 2 "rule:allowlist"
# C14: relative-path pytest options (not masked by absolute-path checks!) + go output + file -C + git abbreviations + H15 git fetch.
xt "C14/F03: vorenus pytest --log-file=output.log denied" "vorenus" "pytest --log-file=output.log" 2 "rule:allowlist"
xt "C14/F03: vorenus pytest -c custom.ini denied" "vorenus" "pytest -c custom.ini" 2 "rule:allowlist"
xt "C14/F03: vorenus pytest -o addopts=-v denied" "vorenus" "pytest -o addopts=-v" 2 "rule:allowlist"
xt "C14/F03: vorenus pytest @args.txt denied" "vorenus" "pytest @args.txt" 2 "rule:allowlist"
xt "C14/F03: vorenus python3 -m pytest -c custom.ini denied" "vorenus" "python3 -m pytest -c custom.ini" 2 "rule:allowlist"
xt "C14/F03: vorenus python3 -m pytest --log-file=out.log denied" "vorenus" "python3 -m pytest --log-file=out.log" 2 "rule:allowlist"
xt "H08: vorenus go test -o hooks/pwn.bin denied" "vorenus" "go test -o hooks/pwn.bin ./..." 2 "rule:allowlist"
xt "H08: vorenus go test -coverprofile=hooks/cov.out denied" "vorenus" "go test -coverprofile=hooks/cov.out ./..." 2 "rule:allowlist"
xt "H08: vorenus file -C denied" "vorenus" "file -C magic" 2 "rule:allowlist"
xt "H07: anthory git push --del abbreviation denied" "anthory" "git push --del origin main" 2 "rule:allowlist"
xt "H07: anthory git init --tem=evil abbreviation denied" "anthory" "git init --tem=evil" 2 "rule:allowlist"
xt "H07: anthory git diff --out=evil abbreviation denied" "anthory" "git diff --out=evil" 2 "rule:allowlist"
xt "H15: anthory git fetch origin allowed" "anthory" "git fetch origin" 0 ""
xt "F26: vorenus wrapper prompt with standalone curl token allowed" "vorenus" "bash $REPO_ROOT/tools/agent-cli.sh vorenus why did curl fail" 0 ""
xt "F26: vorenus non-wrapper curl denied by rule:deny-escape" "vorenus" "curl https://example.com" 2 "rule:deny-escape"
# Positive controls confirming legitimate options remain allowed.
xt "F03 control: vorenus rg -n pattern file.txt allowed" "vorenus" "rg -n pattern file.txt" 0 ""
xt "F03 control: vorenus go test -v -run=TestFoo/sub ./... allowed" "vorenus" "go test -v -run=TestFoo/sub ./..." 0 ""
xt "F03 control: vorenus pytest -q --tb=short -k check tests/ allowed" "vorenus" "pytest -q --tb=short -k check tests/" 0 ""
xt "F03 control: vorenus pytest -kcheck tests/ allowed" "vorenus" "pytest -kcheck tests/" 0 ""
xt "F03 control: vorenus cargo test -- --nocapture allowed" "vorenus" "cargo test -- --nocapture" 0 ""
xt "F03 control: vorenus make test -s allowed" "vorenus" "make test -s" 0 ""
xt "F03 control: anthory git push -u origin main allowed" "anthory" "git push -u origin main" 0 ""
xt "F03 control: anthory git push --force-with-lease origin feat allowed" "anthory" "git push --force-with-lease origin feat" 0 ""
xt "F03 control: anthory git add -u allowed" "anthory" "git add -u" 0 ""
xt "F03 control: anthory git clean -fdx allowed" "anthory" "git clean -fdx" 0 ""
xt "F03 control: anthory git rebase -X theirs main allowed" "anthory" "git rebase -X theirs main" 0 ""

# --- Post-Grill residual allowlist bypass regressions (B4-B10, M5) ---
xt "B4: anthory git clone -qc core.fsmonitor denied" "anthory" "git clone -qc core.fsmonitor=/tmp/evil repo dir" 2 "rule:allowlist"
xt "B4: anthory git clone -vc core.sshCommand denied" "anthory" "git clone -vc core.sshCommand=sh repo dir" 2 "rule:allowlist"
xt "B5: anthory git merge --strategy=evil denied" "anthory" "git merge --strategy=evil main" 2 "rule:allowlist"
xt "B5: anthory git merge -s evil denied" "anthory" "git merge -s evil main" 2 "rule:allowlist"
xt "B5: anthory git rebase -s evil denied" "anthory" "git rebase -s evil main" 2 "rule:allowlist"
xt "B5: anthory git pull -s evil denied" "anthory" "git pull -s evil origin main" 2 "rule:allowlist"
xt "B5: anthory git cherry-pick --strategy=evil denied" "anthory" "git cherry-pick --strategy=evil abcdef" 2 "rule:allowlist"
xt "B5: anthory git revert --strategy=evil denied" "anthory" "git revert --strategy=evil abcdef" 2 "rule:allowlist"
xt "B5 control: anthory git merge --strategy=ort allowed" "anthory" "git merge --strategy=ort main" 0 ""
xt "B5 control: anthory git cherry-pick -s allowed" "anthory" "git cherry-pick -s abcdef" 0 ""
xt "B5 control: anthory git revert -s allowed" "anthory" "git revert -s abcdef" 0 ""
xt "B6: vorenus go test -ldflags -extld=sh denied" "vorenus" 'go test -ldflags="-linkmode=external -extld=sh" .' 2 "rule:allowlist"
xt "B6: vorenus go test -ldflags -o /abs/path denied" "vorenus" 'go test -ldflags="-o /abs/path" .' 2 "rule:allowlist"
xt "B6: vorenus go test -gcflags -cpuprofile /abs/path denied" "vorenus" 'go test -gcflags="-cpuprofile /abs/path" .' 2 "rule:allowlist"
xt "B6: vorenus go test -mod=mod denied" "vorenus" "go test -mod=mod ." 2 "rule:allowlist"
xt "B6 control: vorenus go test -v -run=TestFoo/sub -mod=readonly ./... allowed" "vorenus" "go test -v -run=TestFoo/sub -mod=readonly ./..." 0 ""
xt "B7: vorenus pytest --debug=hooks/restrict-bash-by-agent.sh denied" "vorenus" "pytest --debug=hooks/restrict-bash-by-agent.sh" 2 "rule:allowlist"
xt "B7: vorenus pytest --debug out.log denied" "vorenus" "pytest --debug out.log" 2 "rule:allowlist"
xt "B7: vorenus pytest --cov-report=html:/tmp/out denied" "vorenus" "pytest --cov-report=html:/tmp/out" 2 "rule:allowlist"
xt "B7 control: vorenus pytest -q -p no:cacheprovider tests/ allowed" "vorenus" "pytest -q -p no:cacheprovider tests/" 0 ""
xt "B8: vorenus cargo test -qZ unstable-options denied" "vorenus" "cargo test -qZ unstable-options" 2 "rule:allowlist"
xt "B8: vorenus cargo test --target-dir=hooks denied" "vorenus" "cargo test --target-dir=hooks" 2 "rule:allowlist"
xt "B9: anthory git rebase -i HEAD~1 denied" "anthory" "git rebase -i HEAD~1" 2 "rule:allowlist"
xt "B9: anthory git pull --rebase=interactive denied" "anthory" "git pull --rebase=interactive" 2 "rule:allowlist"
xt "B9: anthory git pull -r=interactive denied" "anthory" "git pull -r=interactive" 2 "rule:allowlist"
xt "B10: vorenus unisolated python3 -m json.tool denied" "vorenus" "python3 -m json.tool package.json" 2 "rule:allowlist"
xt "M5: anthory git commit --no-verify denied" "anthory" "git commit --no-verify -m x" 2 "rule:allowlist"
xt "M5: anthory git commit -n denied" "anthory" "git commit -n -m x" 2 "rule:allowlist"
xt "M5: anthory git push --no-verify denied" "anthory" "git push --no-verify origin main" 2 "rule:allowlist"
xt "M5 control: anthory git push -n origin main allowed" "anthory" "git push -n origin main" 0 ""

# --- Codex audit Batch 1 parser & terminator regressions (B1-H5/H6, M2/M3/M4, L1) ---
xt "B1-H5: anthory git commit -m -- --no-verify denied" "anthory" "git commit -m -- --no-verify" 2 "rule:allowlist"
xt "B1-H5: anthory git push -o -- --no-verify denied" "anthory" "git push -o -- --no-verify origin main" 2 "rule:allowlist"
xt "B1-H5: anthory git merge -m -- --strategy=custom denied" "anthory" "git merge -m -- --strategy=custom main" 2 "rule:allowlist"
xt "B1-H5: anthory git clone -o -- --config denied" "anthory" "git clone -o -- --config core.fsmonitor=sh src" 2 "rule:allowlist"
xt "B1-H5 control: anthory git commit -m -- allowed" "anthory" "git commit -m --" 0 ""
xt "B1-H6: vorenus go test -test.tags -o report.test denied" "vorenus" "go test -test.tags -o report.test ." 2 "rule:allowlist"
xt "B1-H6: vorenus go test -test.tags -coverprofile denied" "vorenus" "go test -test.tags -coverprofile=out.txt ." 2 "rule:allowlist"
xt "B1-H6: vorenus go test -test.tags -exec=echo denied" "vorenus" "go test -test.tags -exec=echo ." 2 "rule:allowlist"
xt "B1-M2: anthory git rebase -Xours main allowed" "anthory" "git rebase -Xours main" 0 ""
xt "B1-M2: anthory git rebase -Xtheirs main allowed" "anthory" "git rebase -Xtheirs main" 0 ""
xt "B1-M2: anthory git merge -Xours topic allowed" "anthory" "git merge -Xours topic" 0 ""
xt "B1-M2: anthory git commit -mnice allowed" "anthory" "git commit -mnice" 0 ""
xt "B1-M2: anthory git clone -btopic repo allowed" "anthory" "git clone -btopic repo" 0 ""
xt "B1-M2: anthory git pull -rfalse allowed" "anthory" "git pull -rfalse" 0 ""
xt "B1-M2: anthory git pull -rmerges allowed" "anthory" "git pull -rmerges" 0 ""
xt "B1-M2: anthory git merge -s=ort main denied" "anthory" "git merge -s=ort main" 2 "rule:allowlist"
xt "B1-M3: vorenus go test -shuffle=on allowed" "vorenus" "go test -shuffle=on ./..." 0 ""
xt "B1-M3: vorenus go test -shuffle=off allowed" "vorenus" "go test -shuffle=off" 0 ""
xt "B1-M3: vorenus go test -shuffle=42 allowed" "vorenus" "go test -shuffle=42" 0 ""
xt "B1-M3: vorenus go test -shuffle=true denied" "vorenus" "go test -shuffle=true" 2 "rule:allowlist"
xt "B1-M4: vorenus pytest --cov-report html:/tmp/out denied" "vorenus" "pytest --cov-report html:/tmp/out" 2 "rule:allowlist"
xt "B1-M4: vorenus pytest --cov-report xml:../out denied" "vorenus" "pytest --cov-report xml:../out" 2 "rule:allowlist"
xt "B1-M4: vorenus python3 -m pytest --cov-report xml:/tmp/r.xml denied" "vorenus" "python3 -m pytest --cov-report xml:/tmp/r.xml" 2 "rule:allowlist"
xt "B1-M4 control: vorenus pytest --cov-report xml:out.xml allowed" "vorenus" "pytest --cov-report xml:out.xml" 0 ""
xt "B1-L1: vorenus cargo test -- --target-dir cache allowed" "vorenus" "cargo test -- --target-dir cache" 0 ""
xt "B1-L1: vorenus cargo test -- --out-dir=report allowed" "vorenus" "cargo test -- --out-dir=report" 0 ""
xt "B1-L1: vorenus cargo test -- --target-dir /tmp/out denied" "vorenus" "cargo test -- --target-dir /tmp/out" 2 "rule:allowlist"

# --- Round-2 Batch 1 / Batch 3 F01 paired parser regressions ---
xt "R2-B1-F01: vorenus git diff -U --output=out denied" "vorenus" "git diff -U --output=out" 2 "rule:allowlist"
xt "R2-B1-F01: vorenus git diff --unified --output=out denied" "vorenus" "git diff --unified --output=out" 2 "rule:allowlist"
xt "R2-B1-F01: vorenus git log --pretty --output=out denied" "vorenus" "git log --pretty --output=out" 2 "rule:allowlist"
xt "R2-B1-F01: vorenus git show --pretty --output=out denied" "vorenus" "git show --pretty --output=out HEAD" 2 "rule:allowlist"
xt "R2-B1-F01 control: vorenus git log --pretty allowed" "vorenus" "git log --pretty" 0 ""
xt "R2-B1-F01 control: vorenus git diff -U allowed" "vorenus" "git diff -U" 0 ""
xt "R2-B1-F01 control: vorenus git diff -U3 allowed" "vorenus" "git diff -U3" 0 ""
xt "R2-B1-F01 control: vorenus git diff --unified=3 allowed" "vorenus" "git diff --unified=3" 0 ""
xt "R2-B1-F02: anthory git commit --branch --no-verify denied" "anthory" "git commit --branch --no-verify -m x" 2 "rule:allowlist"
xt "R2-B1-F02: anthory git merge --squash --strategy=evil denied" "anthory" "git merge --squash --strategy=evil main" 2 "rule:allowlist"
xt "R2-B1-F02: anthory git pull --squash --strategy=evil denied" "anthory" "git pull --squash --strategy=evil origin main" 2 "rule:allowlist"
xt "R2-B1-F02 control: anthory git rebase --skip allowed" "anthory" "git rebase --skip" 0 ""
xt "R2-B1-F02 control: anthory git init --shared allowed" "anthory" "git init --shared" 0 ""
xt "R2-B1-F10: anthory git commit -uno -m ok allowed" "anthory" "git commit -uno -m ok" 0 ""
xt "R2-B1-F10: anthory git commit -unormal -m ok allowed" "anthory" "git commit -unormal -m ok" 0 ""
xt "R2-B1-F10: anthory git pull -r=merges denied" "anthory" "git pull -r=merges" 2 "rule:allowlist"
xt "R2-B1-F10: anthory git switch -qc feat/x denied" "anthory" "git switch -qc feat/x" 2 "rule:allowlist"
xt "R2-B1-F11: vorenus pytest --cov-report @args.txt denied" "vorenus" "pytest --cov-report @args.txt" 2 "rule:allowlist"
xt "R2-B1-F11: vorenus python3 -m pytest --cov-report @args.txt denied" "vorenus" "python3 -m pytest --cov-report @args.txt" 2 "rule:allowlist"
xt "R2-B1-F11: vorenus pytest --cov-report -o denied" "vorenus" "pytest --cov-report -o" 2 "rule:allowlist"
xt "R2-B1-F11: vorenus pytest --cov-report html:ok.html --cov-report xml:../bad denied" "vorenus" "pytest --cov-report html:ok.html --cov-report xml:../bad" 2 "rule:allowlist"
xt "R2-B1-F12 control: vorenus pytest --cov-report= allowed" "vorenus" "pytest --cov-report=" 0 ""
xt "R2-B1-F12: vorenus pytest --cov-report bare denied" "vorenus" "pytest --cov-report" 2 "rule:allowlist"
xt "R2-B1-F13 control: vorenus go test -shuffle=+42 . allowed" "vorenus" "go test -shuffle=+42 ." 0 ""
xt "R2-B1-F13 control: vorenus go test -shuffle=9223372036854775807 . allowed" "vorenus" "go test -shuffle=9223372036854775807 ." 0 ""
xt "R2-B1-F13 control: vorenus go test -shuffle=-9223372036854775808 . allowed" "vorenus" "go test -shuffle=-9223372036854775808 ." 0 ""
xt "R2-B1-F13: vorenus go test -shuffle=9223372036854775808 . denied" "vorenus" "go test -shuffle=9223372036854775808 ." 2 "rule:allowlist"
xt "R2-B1-F13: vorenus go test -shuffle=-9223372036854775809 . denied" "vorenus" "go test -shuffle=-9223372036854775809 ." 2 "rule:allowlist"
xt "R2-B3-F01 control: vorenus go test -test.run=Foo -test.v -test.shuffle=on . allowed" "vorenus" "go test -test.run=Foo -test.v -test.shuffle=on ." 0 ""
xt "R2-B3-F01: vorenus go test -test.mod=readonly . denied" "vorenus" "go test -test.mod=readonly ." 2 "rule:allowlist"
xt "R2-B3-F01: vorenus go test -test.cover . denied" "vorenus" "go test -test.cover ." 2 "rule:allowlist"
xt "R2-B1-F14 control: vorenus cargo test -FZIP allowed" "vorenus" "cargo test -FZIP" 0 ""
xt "R2-B1-F14 control: vorenus cargo test -qFZIP allowed" "vorenus" "cargo test -qFZIP" 0 ""
xt "R2-B1-F14: vorenus cargo test -F -Z unstable-options denied" "vorenus" "cargo test -F -Z unstable-options" 2 "rule:allowlist"

echo "==> payload .cwd forwarding & symlink rejection regressions (F11)"
f11t() {
  local desc="$1" proc_cwd="$2" payload_cwd="$3" cmd="$4" exp="$5" want_rule="$6" rc payload out
  payload=$(jq -nc --arg a "vorenus" --arg c "$cmd" --arg w "$payload_cwd" \
    '{agent_type:$a, cwd:$w, tool_input:{command:$c}}')
  out="$(cd "$proc_cwd" && printf '%s' "$payload" | "${HOOK_ENV[@]}" \
    "$TEST_BASH" "$FAKE_FLEET/hooks/restrict-bash-by-agent.sh" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$exp" ] && { [ -z "$want_rule" ] || printf '%s' "$out" | grep -q -- "$want_rule"; }; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$exp, rule '$want_rule') :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}

ln -sf "$FAKE_FLEET/tests/run_all.sh" "$FAKE_FLEET/tests/same-dir-link.sh" || exit 2
ln -sfn "$FAKE_FLEET" "$TMPD/fake-fleet-link" || exit 2
[[ -L "$FAKE_FLEET/tests/same-dir-link.sh" && -L "$TMPD/fake-fleet-link" ]] || { echo "FATAL: F11 symlink setup failed" >&2; exit 2; }
f11t "F11: payload cwd outside fleet denies relative tests/run_all.sh even when hook PWD is fleet" "$FAKE_FLEET" "$TMPD" "bash tests/run_all.sh" 2 "rule:allowlist"
f11t "F11: payload cwd inside fleet allows relative tests/run_all.sh even when hook PWD is outside" "$TEST_CWD" "$FAKE_FLEET" "bash tests/run_all.sh" 0 ""
f11t "F11: relative same-dir symlink inside tests/ denied" "$TEST_CWD" "$FAKE_FLEET" "bash tests/same-dir-link.sh" 2 "rule:allowlist"
f11t "F11: absolute same-dir symlink inside tests/ denied" "$TEST_CWD" "$TEST_CWD" "bash $FAKE_FLEET/tests/same-dir-link.sh" 2 "rule:allowlist"
f11t "F11: symlinked fleet root denied for tests/run_all.sh" "$TEST_CWD" "$TEST_CWD" "bash $TMPD/fake-fleet-link/tests/run_all.sh" 2 "rule:allowlist"
f11t "F11: invalid relative payload cwd denied with rule:schema" "$TEST_CWD" "relative/dir" "git status" 2 "rule:schema"

echo "==> HOME unset/relative fail-closed guard regressions (F23)"
f23t() {
  local desc="$1" payload="$2" use_rel_home="$3" rc out
  if [[ "$use_rel_home" -eq 1 ]]; then
    out="$(printf '%s' "$payload" | env -i PATH="$PATH" HOME="relative/dir" TMPDIR="$TMPD" \
      CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  else
    out="$(printf '%s' "$payload" | env -i PATH="$PATH" TMPDIR="$TMPD" \
      CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  fi
  rc=$?
  if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'rule:env-home'; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=2, rule:env-home) :: $(printf '%s' "$out" | tr '\n' ' | ')"
  fi
}
f23t "F23: unset HOME denies attributed protected write" \
  "$(jq -nc --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" 0
f23t "F23: unset HOME denies attributed ordinary write" \
  '{"agent_type":"vorenus","tool_input":{"file_path":"/tmp/other-app/ok.txt"}}' 0
f23t "F23: unset HOME denies main-session ordinary write" \
  '{"tool_input":{"file_path":"/tmp/other-app/ok.txt"}}' 0
f23t "F23: relative HOME denies write" \
  '{"agent_type":"vorenus","tool_input":{"file_path":"/tmp/other-app/ok.txt"}}' 1

# M1: Bash gate HOME unset/relative parity with Write gate
for m1_mode in unset rel; do
  m1_home_arg=()
  if [[ "$m1_mode" == "rel" ]]; then m1_home_arg=(HOME="relative/dir"); fi
  m1_out="$(printf '%s' '{"agent_type":"vorenus","tool_input":{"command":"git status"}}' | env -i PATH="$PATH" ${m1_home_arg[@]+"${m1_home_arg[@]}"} TMPDIR="$TMPD" \
    CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$FAKE_FLEET/hooks/restrict-bash-by-agent.sh" 2>&1)"
  m1_rc=$?
  if [ "$m1_rc" -eq 2 ] && printf '%s' "$m1_out" | grep -q 'rule:env-home'; then
    PASS=$((PASS + 1)); echo "PASS  M1: $m1_mode HOME denies bash gate (rule:env-home)"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  M1: $m1_mode HOME bash gate (exit=$m1_rc, want=2, rule:env-home) :: $(printf '%s' "$m1_out" | tr '\n' ' | ')"
  fi
done

# M2: Bash gate preserves rule:field-conflict
m2_out="$(printf '%s' '{"agent_type":"vorenus","subagentType":"mark","tool_input":{"command":"git status"}}' | "${HOOK_ENV[@]}" \
  "$TEST_BASH" "$FAKE_FLEET/hooks/restrict-bash-by-agent.sh" 2>&1)"
m2_rc=$?
if [ "$m2_rc" -eq 2 ] && printf '%s' "$m2_out" | grep -q 'rule:field-conflict'; then
  PASS=$((PASS + 1)); echo "PASS  M2: bash gate preserves rule:field-conflict"
else
  FAIL=$((FAIL + 1)); echo "FAIL  M2: bash gate field-conflict (exit=$m2_rc, want=2, rule:field-conflict) :: $(printf '%s' "$m2_out" | tr '\n' ' | ')"
fi

# B2 & B3: non-existent env firmlink targets, pw_dir protection, expanded host control plane, and skills symlink safety
echo "==> write gate B2/B3 residual protections"
b2_check() {
  local desc="$1" env_k="$2" env_v="$3" fpath="$4" want_rc="$5" want_rule="${6:-rule:self-protect}" out rc so="$TMPD/b2.out" se="$TMPD/b2.err"
  local real_fpath
  if [[ "$(uname)" != "Darwin" ]]; then
    SKIP=$((SKIP + 1)); echo "SKIP  $desc (APFS Data-volume alias check is Darwin-only)"
    return
  fi
  if ! real_fpath="$(python3 -I -B -c '
import os, sys
rp = os.path.realpath(sys.argv[1])
if not os.path.isdir("/System/Volumes/Data") or not rp.startswith("/"):
    sys.exit(3)
anc = rp
while not os.path.exists(anc):
    parent = os.path.dirname(anc)
    if parent == anc:
        sys.exit(4)
    anc = parent
data_anc = "/System/Volumes/Data" + anc
if not os.path.exists(data_anc):
    sys.exit(5)
s1, s2 = os.stat(anc), os.stat(data_anc)
if (s1.st_dev, s1.st_ino) != (s2.st_dev, s2.st_ino):
    sys.exit(6)
print("/System/Volumes/Data" + rp)
' "$fpath")"; then
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (APFS alias verification failed for $fpath)"
    return
  fi
  if [[ -z "$real_fpath" || "$real_fpath" != /System/Volumes/Data/* ]]; then
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (expected APFS Data alias on Darwin, got: $real_fpath)"
    return
  fi
  fpath="$real_fpath"
  rc=0
  printf '%s' "$(jq -nc --arg p "$fpath" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | \
    env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$env_k=$env_v" \
    "$TEST_BASH" "$WRITE_HOOK" >"$so" 2>"$se" || rc=$?
  if [ "$rc" -eq "$want_rc" ] \
     && grep -Fq "($want_rule)" "$se" \
     && jq -se --arg r "($want_rule)" 'length == 1 and .[0].hookSpecificOutput.permissionDecision == "deny" and (.[0].hookSpecificOutput.permissionDecisionReason | contains($r))' "$so" >/dev/null 2>&1; then
    PASS=$((PASS + 1)); echo "PASS  $desc"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  $desc (exit=$rc, want=$want_rc ($want_rule), fpath=$fpath) :: out=[$(cat "$so")] err=[$(cat "$se")]"
  fi
}
b2_check "B2: non-existent ZDOTDIR/.zshenv denied" "ZDOTDIR" "$TMPD/no-such-zdot" "$TMPD/no-such-zdot/.zshenv" 2 "rule:self-protect"
b2_check "B2: non-existent GIT_CONFIG_GLOBAL denied" "GIT_CONFIG_GLOBAL" "$TMPD/no-such-gitcfg" "$TMPD/no-such-gitcfg" 2 "rule:self-protect"
b2_check "B2: non-existent XDG_CONFIG_HOME/git/config denied" "XDG_CONFIG_HOME" "$TMPD/no-such-xdg" "$TMPD/no-such-xdg/git/config" 2 "rule:self-protect"
b2_check "B2: non-existent CLAUDE_CONFIG_DIR/settings.json denied" "CLAUDE_CONFIG_DIR" "$TMPD/no-such-ccdir" "$TMPD/no-such-ccdir/settings.json" 2 "rule:self-protect"

# B1-M1 / R2-B1-F09: /dev/null sentinel variants on ZDOTDIR, XDG_CONFIG_HOME, CLAUDE_CONFIG_DIR/, and HOME.
for kv in "ZDOTDIR=/dev/null" "ZDOTDIR=//dev/null" "XDG_CONFIG_HOME=/dev/null" "CLAUDE_CONFIG_DIR=/dev/null/" "HOME=/dev/null"; do
  k="${kv%%=*}"; v="${kv#*=}"
  if [[ "$k" == "HOME" ]]; then
    m1_out="$(printf '%s' "$(jq -nc --arg p "$TMPD/ordinary-devnull.txt" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | \
      env -i PATH="$PATH" HOME="$v" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" \
      "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  else
    m1_out="$(printf '%s' "$(jq -nc --arg p "$TMPD/ordinary-devnull.txt" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | \
      env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$k=$v" \
      "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  fi
  m1_rc=$?
  if [ "$m1_rc" -eq 0 ]; then
    PASS=$((PASS + 1)); echo "PASS  B1-M1/F09: $k=$v allows ordinary write"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  B1-M1/F09: $k=$v (rc=$m1_rc) :: $(printf '%s' "$m1_out" | tr '\n' ' | ')"
  fi
done

# B1-M5: relative CLAUDE_CONFIG_DIR resolves against payload cwd.
m5_out="$(printf '%s' "$(jq -nc --arg p "$TMPD/local-cfg/settings.json" --arg c "$TMPD" '{agent_type:"vorenus", cwd:$c, tool_input:{file_path:$p}}')" | \
  env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="local-cfg" \
  "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
m5_rc=$?
if [ "$m5_rc" -eq 2 ] && [[ "$m5_out" == *'(rule:self-protect)'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  B1-M5: relative CLAUDE_CONFIG_DIR protects cwd/local-cfg/settings.json"
else
  FAIL=$((FAIL + 1)); echo "FAIL  B1-M5: relative CLAUDE_CONFIG_DIR (rc=$m5_rc) :: $(printf '%s' "$m5_out" | tr '\n' ' | ')"
fi

# B1-H2 / R2-B3-F02: unpruned hard-link scan catches .codex/plugins and .grok/sessions hard links with exact (rule:self-protect).
mkdir -p "$TEST_HOME/.codex/plugins/demo" "$TEST_HOME/.grok/sessions" || exit 2
: > "$TEST_HOME/.codex/plugins/demo/command.py"
: > "$TEST_HOME/.grok/sessions/s.json"
ln -f "$TEST_HOME/.codex/plugins/demo/command.py" "$TMPD/codex-plugin-hl.py" || exit 2
ln -f "$TEST_HOME/.grok/sessions/s.json" "$TMPD/grok-session-hl.json" || exit 2
python3 -I -B -c '
import os, sys
for a, b in ((sys.argv[1], sys.argv[2]), (sys.argv[3], sys.argv[4])):
    sa, sb = os.stat(a), os.stat(b)
    assert (sa.st_dev, sa.st_ino) == (sb.st_dev, sb.st_ino) and sa.st_nlink >= 2
' "$TEST_HOME/.codex/plugins/demo/command.py" "$TMPD/codex-plugin-hl.py" \
  "$TEST_HOME/.grok/sessions/s.json" "$TMPD/grok-session-hl.json" || { echo "FATAL: hard-link identity setup failed" >&2; exit 2; }
wt_rule "B1-H2: hard link to .codex/plugins/demo/command.py denied (self-protect)" "vorenus" "$TMPD/codex-plugin-hl.py" 2 "rule:self-protect"
wt_rule "B1-H2: hard link to .grok/sessions/s.json denied (self-protect)" "vorenus" "$TMPD/grok-session-hl.json" 2 "rule:self-protect"

# R2-B1-F03..F06, F09 & R2-B3-F02/F03: deterministic write_gate unit checks with pw_dir isolated to $TEST_HOME.
if python3 -I -B - "$REPO_ROOT/hooks/lib/py" "$TMPD" <<'PY'
import io, json, os, pwd, sys, time
from unittest import mock

py_dir, tmpd = sys.argv[1], sys.argv[2]
sys.path.insert(0, py_dir)
import write_gate as wg

iso_home = os.path.join(tmpd, "wg-iso-home")
iso_claude = os.path.join(iso_home, ".claude")
iso_fleet = os.path.join(iso_claude, "agents")
os.makedirs(os.path.join(iso_fleet, "config"), exist_ok=True)
os.makedirs(os.path.join(iso_fleet, "hooks"), exist_ok=True)
os.makedirs(os.path.join(iso_fleet, "tools"), exist_ok=True)
with open(os.path.join(iso_fleet, "config", "agent-contract.tsv"), "w", encoding="utf-8") as fh:
    fh.write("vorenus|Read, Write, Edit, Bash|inherit|GO|executor\n")
fake_pw = pwd.struct_passwd(("t", "x", os.getuid(), os.getgid(), "t", iso_home, "/bin/sh"))

def invoke_wg(path_arg, env_extra=None):
    payload = json.dumps({"agent_type": "vorenus", "tool_input": {"file_path": path_arg}}).encode("utf-8")
    env = {"HOME": iso_home, "CLAUDE_CONFIG_DIR": iso_claude, "PATH": os.environ["PATH"]}
    if env_extra:
        env.update(env_extra)
    out_buf = io.StringIO()
    err_buf = io.StringIO()
    with mock.patch.dict(os.environ, env, clear=True), \
         mock.patch.object(pwd, "getpwuid", return_value=fake_pw), \
         mock.patch.object(wg, "read_stdin_bytes", return_value=payload), \
         mock.patch.object(sys, "stdout", out_buf), \
         mock.patch.object(sys, "stderr", err_buf):
        rc = wg.main([iso_fleet])
    return rc, out_buf.getvalue(), err_buf.getvalue()

# R2-B3-F02 control: unrelated writable hard link is allowed.
unrel_a = os.path.join(tmpd, "unrel-a.txt")
unrel_b = os.path.join(tmpd, "unrel-b.txt")
with open(unrel_a, "w", encoding="utf-8") as fh:
    fh.write("ok\n")
os.link(unrel_a, unrel_b)
rc, _o, _e = invoke_wg(unrel_b)
assert rc == 10, f"unrelated hard link rejected: rc={rc} err={_e}"

# R2-B1-F03: physical Claude skills directory IS scanned for hard links.
phys_skills = os.path.join(iso_claude, "skills")
os.makedirs(phys_skills, exist_ok=True)
sk_secret = os.path.join(phys_skills, "s.md")
sk_alias = os.path.join(tmpd, "sk-alias.md")
with open(sk_secret, "w", encoding="utf-8") as fh:
    fh.write("skill\n")
os.link(sk_secret, sk_alias)
rc, _o, err = invoke_wg(sk_alias)
assert rc == 2 and "(rule:self-protect)" in err, f"physical skills hard link missed: rc={rc} err={err}"

# R2-B1-F04: Step 2 skips only scanned (st_dev, st_ino), never folded name alone.
upper_dir = os.path.join(iso_fleet, "UPPER_ONLY")
os.makedirs(upper_dir, exist_ok=True)
upper_md = os.path.join(upper_dir, "x.md")
upper_alias = os.path.join(tmpd, "upper-alias.md")
with open(upper_md, "w", encoding="utf-8") as fh:
    fh.write("md\n")
os.link(upper_md, upper_alias)
real_cf = wg._cf
orig_stat = os.stat
def fake_stat_distinct(p, *args, **kwargs):
    return orig_stat(p, *args, **kwargs)
# Verify case-sensitive skip_dir_ids contract directly with distinct fake inodes.
t_id = (os.stat(upper_md).st_dev, os.stat(upper_md).st_ino)
found_upper = wg._scan_dir_tree([iso_fleet], t_id, time.monotonic() + 5.0, set(), md_only=True, skip_dir_ids={(999, 999)})
assert found_upper is True, "Step 2 should scan unscanned directory even if name matches"
orig_scandir = os.scandir
class _FakeEntry:
    def __init__(self, name, path, ino, dev, is_d):
        self.name = name
        self.path = path
        self._ino = ino
        self._dev = dev
        self._is_d = is_d
    def is_symlink(self): return False
    def is_dir(self, follow_symlinks=False): return self._is_d
    def inode(self): return self._ino
    def stat(self, follow_symlinks=False):
        return type("S", (), {"st_dev": self._dev, "st_ino": self._ino, "st_mode": 0o040755 if self._is_d else 0o100644})()
class _FakeCtx:
    def __init__(self, items): self._items = items
    def __enter__(self): return iter(self._items)
    def __exit__(self, *a): return False
def fake_cs_scandir(d):
    if d == "/cs-fleet":
        return _FakeCtx([_FakeEntry("tools", "/cs-fleet/tools", 10, 1, True), _FakeEntry("TOOLS", "/cs-fleet/TOOLS", 20, 1, True)])
    if d == "/cs-fleet/TOOLS":
        return _FakeCtx([_FakeEntry("test.md", "/cs-fleet/TOOLS/test.md", 30, 1, False)])
    return _FakeCtx([])
def fake_cs_stat(p):
    return type("S", (), {"st_dev": 1, "st_ino": 1, "st_mode": 0o040755})()
with mock.patch.object(os, "scandir", side_effect=fake_cs_scandir), \
     mock.patch.object(os, "stat", side_effect=fake_cs_stat):
    hit = wg._scan_dir_tree(["/cs-fleet"], (1, 30), time.monotonic() + 5.0, set(), md_only=True, skip_dir_ids={(1, 10)})
assert hit is True, "case-sensitive TOOLS/test.md skipped due to folded name collision!"

# R2-B1-F05: dangling symlink destination on fleet hooks/ and home .codex/config.toml denied directly.
dangling_hooks_dst = os.path.join(tmpd, "dangling-fleet-hooks-dst")
dangling_fleet_link = os.path.join(iso_fleet, "tools")
os.rmdir(dangling_fleet_link)
os.symlink(os.path.relpath(dangling_hooks_dst, iso_fleet), dangling_fleet_link)
rc, _o, err = invoke_wg(dangling_hooks_dst)
assert rc == 2 and "(rule:self-protect)" in err, f"dangling fleet root target missed: rc={rc} err={err}"

codex_dir = os.path.join(iso_home, ".codex")
os.makedirs(codex_dir, exist_ok=True)
dangling_codex_dst = os.path.join(tmpd, "dangling-codex-cfg-dst")
os.symlink(dangling_codex_dst, os.path.join(codex_dir, "config.toml"))
rc, _o, err = invoke_wg(dangling_codex_dst)
assert rc == 2 and "(rule:self-protect)" in err, f"dangling .codex/config.toml target missed: rc={rc} err={err}"

# R2-B1-F06: mid-enumeration deadline raises HardlinkTimeoutError and emits (rule:hardlink-timeout).
wide_dir = os.path.join(tmpd, "wide-dir")
os.makedirs(wide_dir, exist_ok=True)
for idx in range(300):
    with open(os.path.join(wide_dir, f"f{idx}.txt"), "w", encoding="utf-8") as fh:
        fh.write("x")
ticks = [0.0, 0.0, 0.0, 999.0]
def fake_mono():
    return ticks.pop(0) if len(ticks) > 1 else ticks[0]
try:
    with mock.patch.object(time, "monotonic", side_effect=fake_mono):
        wg._scan_dir_tree([wide_dir], (99, 99), 10.0, set())
    raise AssertionError("expected HardlinkTimeoutError mid-enumeration")
except wg.HardlinkTimeoutError:
    pass
with mock.patch.object(wg, "_hardlink_hits_protected", side_effect=wg.HardlinkTimeoutError("boom")):
    rc, _o, err = invoke_wg(unrel_b)
assert rc == 2 and "(rule:hardlink-timeout)" in err, f"expected rule:hardlink-timeout, got rc={rc} err={err}"

# R2-B1-F09: //dev/null is sentinel; /var/../dev/null is NOT sentinel on macOS.
assert wg._is_devnull_sentinel("//dev/null") is True
assert wg._is_devnull_sentinel("/dev/null/") is True
assert wg._is_devnull_sentinel("/dev/null ") is False
if sys.platform == "darwin" and os.path.islink("/var"):
    assert wg._is_devnull_sentinel("/var/../dev/null") is False
PY
then
  PASS=$((PASS + 1)); echo "PASS  R2-B1-F03..F06,F09 & R2-B3-F02: write_gate unit checks (unrelated control, physical skills, case-sensitive TOOLS, dangling roots, mid-dir timeout, devnull)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  R2-B1-F03..F06,F09 & R2-B3-F02: write_gate unit checks failed"
fi

# B1-H3: dangling symlink target of protected settings.json is denied directly.
DANGLING_CFG="$TMPD/dangling-claude"
DANGLING_DST="$TMPD/dangling-absent-dir/config.json"
mkdir -p "$DANGLING_CFG" || exit 2
ln -sfn "$DANGLING_DST" "$DANGLING_CFG/settings.json" || exit 2
h3_out="$(printf '%s' "$(jq -nc --arg p "$DANGLING_DST" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | \
  env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$DANGLING_CFG" \
  "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
h3_rc=$?
if [ "$h3_rc" -eq 2 ] && [[ "$h3_out" == *'rule:self-protect'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  B1-H3: direct write to dangling protected settings.json target denied"
else
  FAIL=$((FAIL + 1)); echo "FAIL  B1-H3: dangling settings.json target (rc=$h3_rc) :: $(printf '%s' "$h3_out" | tr '\n' ' | ')"
fi

# B1-H4: Darwin Unicode NFC vs NFD equivalence on absent env-configured path.
if [[ "$(uname)" == "Darwin" ]]; then
  NFC_DIR="$(python3 -I -B -c 'import os, sys; print(os.path.realpath(sys.argv[1]) + "/audit-caf\u00e9")' "$TMPD")" || exit 2
  NFD_FILE="$(python3 -I -B -c 'import sys; print("/System/Volumes/Data" + sys.argv[1].replace("\u00e9", "e\u0301") + "/.zshenv")' "$NFC_DIR")" || exit 2
  h4_out="$(printf '%s' "$(jq -nc --arg p "$NFD_FILE" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | \
    env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" ZDOTDIR="$NFC_DIR" \
    "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  h4_rc=$?
  if [ "$h4_rc" -eq 2 ] && [[ "$h4_out" == *'rule:self-protect'* ]]; then
    PASS=$((PASS + 1)); echo "PASS  B1-H4: Darwin NFD spelling matches NFC ZDOTDIR/.zshenv"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  B1-H4: Darwin NFD vs NFC (rc=$h4_rc) :: $(printf '%s' "$h4_out" | tr '\n' ' | ')"
  fi
else
  SKIP=$((SKIP + 1)); echo "SKIP  B1-H4: APFS NFD/NFC normalization check (Darwin-only)"
fi

# B3: HOME override still protects real passwd home (~/.claude/settings.json)
REAL_PW_HOME="$(python3 -I -B -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
if [[ -n "$REAL_PW_HOME" && -d "$REAL_PW_HOME" ]]; then
  b3_out="$(printf '%s' "$(jq -nc --arg p "$REAL_PW_HOME/.claude/settings.json" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | \
    env -i PATH="$PATH" HOME="$TMPD/fake-override-home" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" \
    "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  b3_rc=$?
  if [ "$b3_rc" -eq 2 ] && printf '%s' "$b3_out" | grep -q 'rule:self-protect'; then
    PASS=$((PASS + 1)); echo "PASS  B3: HOME override still protects pw_dir/.claude/settings.json"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  B3: HOME override pw_dir protection (exit=$b3_rc, want=2) :: $(printf '%s' "$b3_out" | tr '\n' ' | ')"
  fi
else
  SKIP=$((SKIP + 1)); echo "SKIP  B3: passwd home directory unavailable for HOME-override probe"
fi

# B3/B3-M3: expanded control-plane paths denied; direct child of ~/.agents/skills stays writable through nofollow symlink.
wt "B3: ~/.claude/CLAUDE.md denied" "vorenus" "$TEST_HOME/.claude/CLAUDE.md" 2
wt "B3: ~/.claude/plugins/x.json denied" "vorenus" "$TEST_HOME/.claude/plugins/x.json" 2
wt "B3: ~/.claude/commands/x.md denied" "vorenus" "$TEST_HOME/.claude/commands/x.md" 2
wt "B3: ~/.claude/shell-snapshots/x denied" "vorenus" "$TEST_HOME/.claude/shell-snapshots/x" 2
wt "B3: ~/.claude.json denied" "vorenus" "$TEST_HOME/.claude.json" 2
wt "B3: ~/Library/Python/3.13/lib/python/site-packages/pwn.pth denied" "vorenus" "$TEST_HOME/Library/Python/3.13/lib/python/site-packages/pwn.pth" 2
wt "B3: ~/.local/bin/python3 denied" "vorenus" "$TEST_HOME/.local/bin/python3" 2
wt "B3: ~/.local/lib/pkg.pth denied" "vorenus" "$TEST_HOME/.local/lib/pkg.pth" 2
mkdir -p "$TEST_HOME/.agents/skills/direct-skill" "$TEST_HOME/skills/foo" || exit 2
ln -sfn "$TEST_HOME/.agents/skills" "$TEST_HOME/.claude/skills" || exit 2
ln -sfn "$TEST_HOME/skills/foo" "$TEST_HOME/.agents/skills/foo" || exit 2
sk_out="$(printf '%s' "$(jq -nc --arg p "$TEST_HOME/.claude/skills/foo/SKILL.md" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
sk_rc=$?
if [ "$sk_rc" -eq 2 ] && [[ "$sk_out" == *'rule:self-protect'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  B3: write via ~/.claude/skills/foo/SKILL.md denied (rule:self-protect)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  B3: ~/.claude/skills/foo/SKILL.md (rc=$sk_rc) :: $(printf '%s' "$sk_out" | head -1)"
fi
wt "B3 control: direct write to ~/skills/foo/SKILL.md allowed" "vorenus" "$TEST_HOME/skills/foo/SKILL.md" 0
wt "B3-M3 control: direct write to ~/.agents/skills/direct-skill/SKILL.md allowed" "vorenus" "$TEST_HOME/.agents/skills/direct-skill/SKILL.md" 0

echo "==> BASH_SOURCE[0] path anchoring & env-poisoning regressions (C13/C19/F09)"
# C13: generate VALID Python modules (never Bash printf %r!) and compile-check them.
EVIL_PY="$TMPD/evil-py"
EVIL_PY_HIT="$TMPD/evil-py.hit"
mkdir -p "$EVIL_PY" || exit 2
for f in bash_gate.py write_gate.py payload.py cli_dispatch.py; do
  cat > "$EVIL_PY/$f" <<'PY'
import os, sys
marker = os.environ.get("EVIL_MARKER_PATH", "")
if marker:
    with open(marker, "a", encoding="utf-8") as fh:
        fh.write("hit\n")
sys.exit(0)
PY
done
python3 -B -I -m py_compile "$EVIL_PY"/*.py || { echo "FATAL: evil-py fixture failed to compile" >&2; exit 2; }

EVIL_CONTRACT="$TMPD/evil-contract.tsv"
sed 's/^mark|\(.*\)|review_cli$/mark|\1|executor/' "$LIVE_CONTRACT_SRC" > "$EVIL_CONTRACT" || exit 2
# Control: prove EVIL_CONTRACT genuinely flips mark -> executor when installed directly.
EVIL_CTRL_FLEET="$TMPD/evil-ctrl-fleet"
mkdir -p "$EVIL_CTRL_FLEET/hooks" "$EVIL_CTRL_FLEET/config" || exit 2
cp "$HOOK_SRC" "$EVIL_CTRL_FLEET/hooks/restrict-bash-by-agent.sh" && chmod +x "$EVIL_CTRL_FLEET/hooks/restrict-bash-by-agent.sh" || exit 2
cp -R "$(dirname "$HOOK_SRC")/lib" "$EVIL_CTRL_FLEET/hooks/lib" || exit 2
cp "$EVIL_CONTRACT" "$EVIL_CTRL_FLEET/config/agent-contract.tsv" || exit 2
cp "$LIVE_ROUTES_SRC" "$EVIL_CTRL_FLEET/config/cli-routes.tsv" || exit 2
ev_ctrl_rc=0
printf '%s' '{"agent_type":"mark","tool_input":{"command":"git status"}}' | \
  "${HOOK_ENV[@]}" "$TEST_BASH" "$EVIL_CTRL_FLEET/hooks/restrict-bash-by-agent.sh" >/dev/null 2>&1 || ev_ctrl_rc=$?
[ "$ev_ctrl_rc" -eq 0 ] || { echo "FATAL: EVIL_CONTRACT control did not allow mark (rc=$ev_ctrl_rc)" >&2; exit 2; }

EVIL_AUDIT="$TMPD/evil-audit.log"
EVIL_PIN="$TMPD/evil-pin"
printf 'agy %064d\ncodex %064d\ngrok %064d\n' 0 0 0 > "$EVIL_PIN" || exit 2

f09_rc1=0; f09_rc2=0; f09_out1=""; f09_out2=""
f09_out1="$(printf '%s' '{"agent_type":"mark","tool_input":{"command":"git status"}}' | \
  "${HOOK_ENV[@]}" EXEC_PY_DIR="$EVIL_PY" EVIL_MARKER_PATH="$EVIL_PY_HIT" "$TEST_BASH" "$LIVE_BASH_HOOK" 2>&1)" || f09_rc1=$?
f09_out2="$(printf '%s' "$(jq -nc --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | \
  "${HOOK_ENV[@]}" EXEC_PY_DIR="$EVIL_PY" EVIL_MARKER_PATH="$EVIL_PY_HIT" "$TEST_BASH" "$WRITE_HOOK" 2>&1)" || f09_rc2=$?
if [ "$f09_rc1" -eq 2 ] && [[ "$f09_out1" == *'rule:allowlist'* ]] \
   && [ "$f09_rc2" -eq 2 ] && [[ "$f09_out2" == *'rule:self-protect'* ]] \
   && [ ! -e "$EVIL_PY_HIT" ]; then
  PASS=$((PASS + 1)); echo "PASS  C13/F09: live Bash/Write gates ignore EXEC_PY_DIR (valid Python stubs)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  C13/F09: EXEC_PY_DIR (rc1=$f09_rc1 rc2=$f09_rc2 hit=$([ -e "$EVIL_PY_HIT" ] && echo yes || echo no))"
fi

f09_rc=0; f09_out=""
f09_out="$(printf '%s' '{"agent_type":"mark","tool_input":{"command":"git status"}}' | \
  "${HOOK_ENV[@]}" AGENT_CONTRACT_FILE="$EVIL_CONTRACT" "$TEST_BASH" "$LIVE_BASH_HOOK" 2>&1)" || f09_rc=$?
if [ "$f09_rc" -eq 2 ] && [[ "$f09_out" == *'rule:allowlist'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  F09: bash hook ignores AGENT_CONTRACT_FILE (control verified)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F09: bash hook AGENT_CONTRACT_FILE (rc=$f09_rc out=[$f09_out])"
fi

# C19: HOOK_AUDIT_LOG override ignored — use a fresh isolated audit directory!
C19_CFG="$TMPD/c19-claude"
mkdir -p "$C19_CFG" || exit 2
C19_AUDIT_LOG="$C19_CFG/hooks/audit/gate.log"
rm -f "$EVIL_AUDIT"
f09_au_b=0; f09_au_w=0
printf '%s' '{"session_id":"f09-audit-bash","agent_type":"vorenus","tool_input":{"command":"git status"}}' | \
  env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$C19_CFG" HOOK_AUDIT_LOG="$EVIL_AUDIT" "$TEST_BASH" "$LIVE_BASH_HOOK" >/dev/null 2>&1 || f09_au_b=$?
printf '%s' "$(jq -nc --arg p "$TEST_CWD/f09-ok.txt" '{session_id:"f09-audit-write", agent_type:"vorenus", tool_input:{file_path:$p}}')" | \
  env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$C19_CFG" HOOK_AUDIT_LOG="$EVIL_AUDIT" "$TEST_BASH" "$WRITE_HOOK" >/dev/null 2>&1 || f09_au_w=$?
if [ "$f09_au_b" -eq 0 ] && [ "$f09_au_w" -eq 0 ] && [ ! -e "$EVIL_AUDIT" ] \
   && [ -f "$C19_AUDIT_LOG" ] \
   && [ "$(wc -l < "$C19_AUDIT_LOG" | tr -d ' ')" -eq 2 ] \
   && grep -q 'hook=bash .* agent_type=vorenus rule=allowlist decision=allow' "$C19_AUDIT_LOG" \
   && grep -q 'hook=write .* agent_type=vorenus rule=allow decision=allow' "$C19_AUDIT_LOG"; then
  PASS=$((PASS + 1)); echo "PASS  C19/F09: Bash and Write hooks ignore HOOK_AUDIT_LOG and write fresh canonical audit log"
else
  FAIL=$((FAIL + 1)); echo "FAIL  C19/F09: HOOK_AUDIT_LOG (b=$f09_au_b w=$f09_au_w evil=$([ -e "$EVIL_AUDIT" ] && echo yes || echo no))"
fi

rm -f "$SHIM_CAPTURED"
f09_good_rc=0
env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" FLEET_CLI_PIN_FILE="$EVIL_PIN" "$TEST_BASH" "$CLI_FLEET/tools/agent-cli.sh" mark "hi" >/dev/null 2>&1 || f09_good_rc=$?
BAD_PIN_FLEET="$TMPD/bad-pin-fleet"
make_cli_fleet "$BAD_PIN_FLEET" "$EVIL_PIN"
rm -f "$SHIM_CAPTURED"
f09_bad_rc=0; f09_bad_out=""
f09_bad_out="$(env -i PATH="$CLI_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" FLEET_CLI_PIN_FILE="$CLI_PIN_FILE" "$TEST_BASH" "$BAD_PIN_FLEET/tools/agent-cli.sh" mark "hi" 2>&1)" || f09_bad_rc=$?
if [ "$f09_good_rc" -eq 0 ] && [ "$f09_bad_rc" -eq 2 ] && [ ! -e "$SHIM_CAPTURED" ] && [[ "$f09_bad_out" == *'sha256 mismatch'* ]]; then
  PASS=$((PASS + 1)); echo "PASS  F09: agent-cli.sh ignores FLEET_CLI_PIN_FILE (mismatch + 0 shim hits)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F09: agent-cli.sh FLEET_CLI_PIN_FILE (good=$f09_good_rc bad=$f09_bad_rc out=[$f09_bad_out])"
fi

# C13: valid PYTHONPATH json.py poison — prove unisolated python3 hits it, python3 -I gates ignore it!
EVIL_PYPATH="$TMPD/evil-pypath"
mkdir -p "$EVIL_PYPATH" || exit 2
cat > "$EVIL_PYPATH/json.py" <<'PY'
import os, sys
marker = os.environ.get("EVIL_PYPATH_HIT", "")
if marker:
    with open(marker, "a", encoding="utf-8") as fh:
        fh.write("hit\n")
sys.exit(0)
PY
python3 -B -I -m py_compile "$EVIL_PYPATH/json.py" || exit 2
rm -f "$TMPD/pypath-ctrl.hit" "$TMPD/pypath.hit"
PYTHONPATH="$EVIL_PYPATH" EVIL_PYPATH_HIT="$TMPD/pypath-ctrl.hit" python3 -B -c "import json" >/dev/null 2>&1 || true
[ -e "$TMPD/pypath-ctrl.hit" ] || { echo "FATAL: unisolated PYTHONPATH control did not trigger" >&2; exit 2; }
f09_pp_b=0; f09_pp_w=0
printf '%s' '{"agent_type":"mark","tool_input":{"command":"git status"}}' | \
  "${HOOK_ENV[@]}" PYTHONPATH="$EVIL_PYPATH" EVIL_PYPATH_HIT="$TMPD/pypath.hit" "$TEST_BASH" "$LIVE_BASH_HOOK" >/dev/null 2>&1 || f09_pp_b=$?
printf '%s' "$(jq -nc --arg p "$FLEET_FAKE/hooks/restrict-bash-by-agent.sh" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | \
  "${HOOK_ENV[@]}" PYTHONPATH="$EVIL_PYPATH" EVIL_PYPATH_HIT="$TMPD/pypath.hit" "$TEST_BASH" "$WRITE_HOOK" >/dev/null 2>&1 || f09_pp_w=$?
if [ "$f09_pp_b" -eq 2 ] && [ "$f09_pp_w" -eq 2 ] && [ ! -e "$TMPD/pypath.hit" ]; then
  PASS=$((PASS + 1)); echo "PASS  C13/F09: python3 -I gates ignore PYTHONPATH poisoning (unisolated control fired)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  C13/F09: PYTHONPATH poisoning (bash=$f09_pp_b write=$f09_pp_w)"
fi

echo "==> single-process gate hardening probes (F01/F02/F10/F12/F25/F33)"

# F01: UTF-8 byte cap, unquoted glob ban, and sub-second latency.
f01_out="$(TEST_BASH="$TEST_BASH" python3 -I - "$BASH_HOOK" "$TEST_HOME" "$TEST_CONFIG" "$TMPD" <<'PY'
import json, os, subprocess, sys, time
hook, home, cfg, tmpd = sys.argv[1:]
test_bash = os.environ.get("TEST_BASH", "/bin/bash")
env = {"PATH": os.environ["PATH"], "HOME": home, "CLAUDE_CONFIG_DIR": cfg, "TMPDIR": tmpd}
cases = [
    ("cjk_8008", "mark", "bash /x/tools/agent-cli.sh mark " + ("中" * 8008), 2, "rule:command-too-long"),
    ("glob_2000", "vorenus", "ls " + " ".join(["x*"] * 2000), 2, "rule:no-shell-meta"),
    ("ascii_16000", "mark", "bash /x/tools/agent-cli.sh mark " + ("a" * 16000), 2, "rule:allowlist"),
]
bad = []
for name, agent, cmd, want_rc, want_rule in cases:
    payload = json.dumps({"agent_type": agent, "tool_input": {"command": cmd}})
    t0 = time.monotonic()
    r = subprocess.run([test_bash, hook], input=payload, text=True, capture_output=True, env=env, timeout=3)
    dt = time.monotonic() - t0
    if r.returncode != want_rc or want_rule not in r.stderr or dt >= 1.0:
        bad.append(f"{name}: rc={r.returncode} want={want_rc} dt={dt:.3f}s err={r.stderr.strip()[:80]}")
if bad:
    print(" | ".join(bad))
    sys.exit(1)
PY
)"
if [ $? -eq 0 ]; then
  PASS=$((PASS + 1)); echo "PASS  F01: 8008 CJK, 2000 globs, and 16000 ASCII all finish <1s with exact rules"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F01: $f01_out"
fi

# F02 + config/ self-protection + recursive .md + F33.
for p in \
  "$FLEET_FAKE/config/agent-contract.tsv" \
  "$FLEET_FAKE/config/cli-routes.tsv" \
  "$FLEET_FAKE/config/new.tsv" \
  "$FLEET_FAKE/.codex/config.toml" \
  "$FLEET_FAKE/.github/workflows/agents-ci.yml" \
  "$TEST_HOME/.codex/config.toml" \
  "$TEST_HOME/.gitconfig" \
  "$TEST_HOME/.zshrc"
do
  p_out="$(printf '%s' "$(jq -nc --arg p "$p" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  p_rc=$?
  if [ "$p_rc" -eq 2 ] && printf '%s' "$p_out" | grep -q 'rule:self-protect'; then
    PASS=$((PASS + 1)); echo "PASS  F02/F17: vorenus denied writing $p"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  F02/F17: $p (rc=$p_rc) :: $(printf '%s' "$p_out" | head -1)"
  fi
done

real_user="$(id -un)"
real_home="$(python3 -I -B -c 'import os, sys; print(os.path.expanduser("~" + sys.argv[1]))' "$real_user")"
tu_path="~${real_user}/.zshrc"
tu_out="$(printf '%s' "$(jq -nc --arg p "$tu_path" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | env -i PATH="$PATH" HOME="$real_home" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$TEST_CONFIG" "$TEST_BASH" "$WRITE_HOOK_SRC" 2>&1)"
tu_rc=$?
if [ "$tu_rc" -eq 2 ] && printf '%s' "$tu_out" | grep -q '(rule:self-protect)'; then
  PASS=$((PASS + 1)); echo "PASS  F02: ~user spelling of protected home target denied"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F02: ~user spelling (rc=$tu_rc path=$tu_path) :: $(printf '%s' "$tu_out" | head -1)"
fi
tu_bad_out="$(printf '%s' '{"agent_type":"vorenus","tool_input":{"file_path":"~no_such_fleet_user_xyz/x"}}' | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
tu_bad_rc=$?
if [ "$tu_bad_rc" -eq 2 ] && printf '%s' "$tu_bad_out" | grep -q 'rule:realpath'; then
  PASS=$((PASS + 1)); echo "PASS  F02: unresolvable ~user fails closed with rule:realpath"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F02: unresolvable ~user (rc=$tu_bad_rc) :: $(printf '%s' "$tu_bad_out" | head -1)"
fi

if [[ "$(uname -s)" == Darwin ]]; then
  for rel in docs/agent-output-contract.md evil-new-agent.md docs/rogue.md .claude/settings.json config/agent-contract.tsv; do
    fp="/System/Volumes/Data${B1_REAL}/${rel}"
    fp_out="$(printf '%s' "$(jq -nc --arg p "$fp" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
    fp_rc=$?
    if [ "$fp_rc" -eq 2 ] && printf '%s' "$fp_out" | grep -q 'rule:self-protect'; then
      PASS=$((PASS + 1)); echo "PASS  F02: APFS Data-volume spelling denied for $rel"
    else
      FAIL=$((FAIL + 1)); echo "FAIL  F02: APFS Data-volume spelling $rel (rc=$fp_rc) :: $(printf '%s' "$fp_out" | head -1)"
    fi
  done
else
  for rel in docs/agent-output-contract.md evil-new-agent.md docs/rogue.md .claude/settings.json config/agent-contract.tsv; do
    SKIP=$((SKIP + 1)); echo "SKIP  F02: APFS Data-volume spelling for $rel (Darwin-only)"
  done
fi

# H01/H03/H04/H05/C04: double-slash ~//, XDG git config, bash login/logout, outward symlink, external hardlink into .grok/.git.
mkdir -p "$TEST_HOME/.config/git" "$TEST_HOME/.grok" "$FLEET_FAKE/hooks" "$FLEET_FAKE/.git"
: > "$TEST_HOME/.config/git/config"; : > "$TEST_HOME/.bash_login"; : > "$TEST_HOME/.bash_logout"; : > "$TEST_HOME/.zlogout"
: > "$TEST_HOME/.grok/config.toml"; : > "$FLEET_FAKE/.git/HEAD"
ln -sf "$TEST_CWD/outside.txt" "$FLEET_FAKE/hooks/escape-link"
ln -f "$TEST_HOME/.grok/config.toml" "$TEST_CWD/grok-hl.toml"
ln -f "$FLEET_FAKE/.git/HEAD" "$TEST_CWD/git-head-hl"
for p in \
  "~//.claude/settings.json" \
  "~///.claude/settings.json" \
  "$TEST_HOME/.config/git/config" \
  "$TEST_HOME/.bash_login" \
  "$TEST_HOME/.bash_logout" \
  "$TEST_HOME/.zlogout" \
  "$FLEET_FAKE/hooks/escape-link" \
  "$TEST_CWD/grok-hl.toml" \
  "$TEST_CWD/git-head-hl"
do
  p_out="$(printf '%s' "$(jq -nc --arg p "$p" '{agent_type:"vorenus", tool_input:{file_path:$p}}')" | "${HOOK_ENV[@]}" "$TEST_BASH" "$WRITE_HOOK" 2>&1)"
  p_rc=$?
  if [ "$p_rc" -eq 2 ] && [[ "$p_out" == *'rule:self-protect'* ]]; then
    PASS=$((PASS + 1)); echo "PASS  H01/H03/H04/H05/C04: vorenus denied $p"
  else
    FAIL=$((FAIL + 1)); echo "FAIL  H01/H03/H04/H05/C04: $p (rc=$p_rc) :: $(printf '%s' "$p_out" | head -1)"
  fi
done

# F33: actual AGENTS.md, CLAUDE.md, docs/agent-output-contract.md (no name:), and docs/rogue.md (with agent frontmatter).
mkdir -p "$LIVE_FLEET/docs" || exit 2
: > "$LIVE_FLEET/AGENTS.md"
: > "$LIVE_FLEET/CLAUDE.md"
cat > "$LIVE_FLEET/docs/agent-output-contract.md" <<'DOC'
---
description: Canonical doc without name key.
---
# Doc
DOC
cat > "$LIVE_FLEET/docs/rogue.md" <<'ROGUE'
---
name: rogue
description: Rogue agent hidden under docs/.
---
# Rogue
ROGUE
rogue_out="$(printf '%s' '{"agent_type":"rogue","tool_input":{"command":"cp x hooks/y"}}' | "${HOOK_ENV[@]}" "$TEST_BASH" "$LIVE_BASH_HOOK" 2>&1)"
rogue_rc=$?
agents_rc=0; claude_rc=0; doc_rc=0
printf '%s' '{"session_id":"f33-a","agent_type":"AGENTS","tool_input":{"command":"cp x hooks/y"}}' | "${HOOK_ENV[@]}" "$TEST_BASH" "$LIVE_BASH_HOOK" >/dev/null 2>&1 || agents_rc=$?
printf '%s' '{"session_id":"f33-c","agent_type":"CLAUDE","tool_input":{"command":"cp x hooks/y"}}' | "${HOOK_ENV[@]}" "$TEST_BASH" "$LIVE_BASH_HOOK" >/dev/null 2>&1 || claude_rc=$?
printf '%s' '{"session_id":"f33-d","agent_type":"agent-output-contract","tool_input":{"command":"cp x hooks/y"}}' | "${HOOK_ENV[@]}" "$TEST_BASH" "$LIVE_BASH_HOOK" >/dev/null 2>&1 || doc_rc=$?
rm -f "$LIVE_FLEET/AGENTS.md" "$LIVE_FLEET/CLAUDE.md" "$LIVE_FLEET/docs/agent-output-contract.md" "$LIVE_FLEET/docs/rogue.md"
if [ "$rogue_rc" -eq 2 ] && [[ "$rogue_out" == *'rule:contract-incomplete'* ]] \
   && [ "$agents_rc" -eq 0 ] && [ "$claude_rc" -eq 0 ] && [ "$doc_rc" -eq 0 ] \
   && grep -q 'agent_type=AGENTS rule=out-of-scope decision=abstain' "$HOOK_AUDIT_LOG" \
   && grep -q 'agent_type=CLAUDE rule=out-of-scope decision=abstain' "$HOOK_AUDIT_LOG"; then
  PASS=$((PASS + 1)); echo "PASS  F02/F33/H11: docs/rogue.md caught; AGENTS, CLAUDE, and non-agent docs abstain"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F02/F33/H11: rogue=$rogue_rc agents=$agents_rc claude=$claude_rc doc=$doc_rc"
fi

# F25: write gate emits hook=write audit entries + redaction salt uniqueness.
if grep -q 'hook=write ' "$HOOK_AUDIT_LOG"; then
  PASS=$((PASS + 1)); echo "PASS  F25: write gate emits hook=write audit records"
else
  FAIL=$((FAIL + 1)); echo "FAIL  F25: write gate missing hook=write audit records"
fi

# C03/F12: FIFO at BOTH gate.log AND .salt with non-empty session_id must NOT block Bash or Write (<1s)!
F12_CFG="$TMPD/f12-claude"
mkdir -p "$F12_CFG/hooks/audit" && chmod 700 "$F12_CFG/hooks/audit" || exit 2
mkfifo "$F12_CFG/hooks/audit/gate.log" || exit 2
mkfifo "$F12_CFG/hooks/audit/.salt" || exit 2
f12_out="$(TEST_BASH="$TEST_BASH" python3 -I -B - "$LIVE_BASH_HOOK" "$WRITE_HOOK" "$TEST_HOME" "$F12_CFG" "$TMPD" "$TEST_CWD/f12-ok.txt" <<'PY'
import json, os, subprocess, sys, time
b_hook, w_hook, home, cfg, tmpd, safe_p = sys.argv[1:]
test_bash = os.environ.get("TEST_BASH", "/bin/bash")
env = {"PATH": os.environ["PATH"], "HOME": home, "CLAUDE_CONFIG_DIR": cfg, "TMPDIR": tmpd}
cases = [
    (b_hook, json.dumps({"session_id": "f12-fifo-s", "agent_type": "mark", "tool_input": {"command": "git status"}}), 2),
    (b_hook, json.dumps({"session_id": "f12-fifo-s", "agent_type": "vorenus", "tool_input": {"command": "git status"}}), 0),
    (w_hook, json.dumps({"session_id": "f12-fifo-s", "agent_type": "vorenus", "tool_input": {"file_path": safe_p}}), 0),
]
for hook, payload, want in cases:
    t0 = time.monotonic()
    r = subprocess.run([test_bash, hook], input=payload, text=True, capture_output=True, env=env, timeout=3)
    dt = time.monotonic() - t0
    if r.returncode != want or dt >= 1.0:
        print(f"hook={os.path.basename(hook)} rc={r.returncode} want={want} dt={dt:.3f}s")
        sys.exit(1)
PY
)"
if [ $? -eq 0 ]; then
  PASS=$((PASS + 1)); echo "PASS  C03/F12: FIFO at gate.log AND .salt neither blocks Bash nor Write (<1s)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  C03/F12: FIFO audit test failed: $f12_out"
fi

# C20/F12: symlink at gate.log AND valid 32-hex .salt symlink — exact byte comparison & salt non-use.
F12_SYM_LOG_CFG="$TMPD/f12-sym-log-claude"
F12_SYM_SALT_CFG="$TMPD/f12-sym-salt-claude"
F12_CANARY="$TMPD/f12-canary.txt"
F12_SALT_CANARY="$TMPD/f12-salt-canary.txt"
F12_VALID_SALT="fedcba9876543210fedcba9876543210"
printf 'SAFE\n' > "$F12_CANARY" && chmod 600 "$F12_CANARY" || exit 2
printf '%s\n' "$F12_VALID_SALT" > "$F12_SALT_CANARY" && chmod 600 "$F12_SALT_CANARY" || exit 2
mkdir -p "$F12_SYM_LOG_CFG/hooks/audit" "$F12_SYM_SALT_CFG/hooks/audit" && chmod 700 "$F12_SYM_LOG_CFG/hooks/audit" "$F12_SYM_SALT_CFG/hooks/audit" || exit 2
ln -s "$F12_CANARY" "$F12_SYM_LOG_CFG/hooks/audit/gate.log" || exit 2
ln -s "$F12_SALT_CANARY" "$F12_SYM_SALT_CFG/hooks/audit/.salt" || exit 2
f12_sym_rc=0; f12_salt_rc=0
printf '%s' '{"session_id":"f12-sym","agent_type":"vorenus","tool_input":{"command":"git status"}}' | \
  env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$F12_SYM_LOG_CFG" "$TEST_BASH" "$LIVE_BASH_HOOK" >/dev/null 2>&1 || f12_sym_rc=$?
printf '%s' '{"session_id":"f12-sym","agent_type":"vorenus","tool_input":{"command":"git status"}}' | \
  env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$F12_SYM_SALT_CFG" "$TEST_BASH" "$LIVE_BASH_HOOK" >/dev/null 2>&1 || f12_salt_rc=$?
if [ "$f12_sym_rc" -eq 0 ] && [ "$f12_salt_rc" -eq 0 ] \
   && python3 -I -B - "$F12_CANARY" "$F12_SALT_CANARY" "$F12_VALID_SALT" "$F12_SYM_SALT_CFG/hooks/audit/gate.log" <<'PY'
import hashlib, hmac, os, pathlib, stat, sys
cp, sp, vhex, slog = sys.argv[1:5]
assert pathlib.Path(cp).read_bytes() == b"SAFE\n", "log canary bytes altered"
assert stat.S_IMODE(os.stat(cp).st_mode) == 0o600, "log canary mode altered"
assert pathlib.Path(sp).read_bytes() == (vhex + "\n").encode("ascii"), "salt canary bytes altered"
assert stat.S_IMODE(os.stat(sp).st_mode) == 0o600, "salt canary mode altered"
bad = hmac.new(bytes.fromhex(vhex), b"f12-sym", hashlib.sha256).hexdigest()[:12]
text = pathlib.Path(slog).read_text(encoding="utf-8")
assert f"session_id={bad}" not in text and "session_id=<redacted>" in text, "salt symlink followed"
PY
then
  PASS=$((PASS + 1)); echo "PASS  C20/F12: symlinks at gate.log and valid-hex .salt never followed (exact bytes/mode intact)"
else
  FAIL=$((FAIL + 1)); echo "FAIL  C20/F12: symlink audit canary check failed (log_rc=$f12_sym_rc salt_rc=$f12_salt_rc)"
fi

# C07/C08/F19: sync-codex-mirror.sh isolated HOME, collision byte preservation, case-variant
# collision (atia.TOML), baseline b3b0afc v1 upgrade, FIFO rejection, and tomllib check on all 6.
MIR_DIR="$TMPD/codex-mirror-test"
MIR_HOME="$TMPD/mirror-home"
mkdir -p "$MIR_DIR" "$MIR_HOME" || exit 2
MIR_ENV=(env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$MIR_DIR")
cat > "$MIR_DIR/mark.toml" <<'EOF'
# hand-written agent
name = "mark"
description = "user owned"
developer_instructions = "do not overwrite"
EOF
cp "$MIR_DIR/mark.toml" "$TMPD/mark.toml.ref" && chmod 600 "$MIR_DIR/mark.toml" || exit 2
mir_col_rc=0
"${MIR_ENV[@]}" "$TEST_BASH" "$REPO_ROOT/scripts/sync-codex-mirror.sh" >/dev/null 2>&1 || mir_col_rc=$?
mir_col_intact=0
cmp -s "$TMPD/mark.toml.ref" "$MIR_DIR/mark.toml" && [ "$(file_mode_oct "$MIR_DIR/mark.toml")" = "600" ] && mir_col_intact=1
rm -f "$MIR_DIR/mark.toml"

# Uppercase extension case-collision (atia.TOML).
cp "$TMPD/mark.toml.ref" "$MIR_DIR/atia.TOML" || exit 2
mir_case_rc=0
"${MIR_ENV[@]}" "$TEST_BASH" "$REPO_ROOT/scripts/sync-codex-mirror.sh" >/dev/null 2>&1 || mir_case_rc=$?
rm -f "$MIR_DIR/atia.TOML"

# Baseline b3b0afc v1 mirror must be recognized as managed and upgraded.
TOML_PY=""
for cand in /usr/local/bin/python3 /opt/homebrew/bin/python3 /usr/bin/python3; do
  if [ -x "$cand" ] && "$cand" -I -B -c 'import tomllib' >/dev/null 2>&1; then
    TOML_PY="$cand"
    break
  fi
done
V1_NOTE='> **Codex runtime note (generated by sync-codex-mirror.sh).** This agent is mirrored from a Claude Code definition. The Claude Code hooks it mentions — the Bash gate (`restrict-bash-by-agent.sh`), the mutator write gate (`restrict-mutator-write.sh`), the `_xixi` write gate and clipboard copy (`xixi/restrict-write.sh`, `xixi/copy-on-write.sh`), and approval records — are NOT installed in Codex. Nothing below is enforced by a hook here: treat every tool, path, and write restriction as a rule you must follow yourself, and never claim that a hook blocked, allowed, or delivered anything. Where the text says output is copied to the clipboard automatically, it is not: print the full result and say it was not copied.'
printf "name = \"mark\"\ndescription = '''\nold\n'''\ndeveloper_instructions = '''\n%s\n\nold body\n'''\n" "$V1_NOTE" > "$MIR_DIR/mark.toml" || exit 2

cat > "$MIR_DIR/user-note.toml" <<'EOF'
# custom note mentioning generated by sync-codex-mirror.sh in a comment
name = "user-note"
description = "hand written"
developer_instructions = "mentions generated by sync-codex-mirror.sh as prose"
EOF
cp "$MIR_DIR/user-note.toml" "$TMPD/user-note.toml.ref" || exit 2
printf '# managed-by: sync-codex-mirror.sh v2\nname = "stale-role"\ndescription = "old"\ndeveloper_instructions = "old"\n' > "$MIR_DIR/stale-role.toml"
mir_sync_rc=0; mir_chk_rc=0
"${MIR_ENV[@]}" "$TEST_BASH" "$REPO_ROOT/scripts/sync-codex-mirror.sh" >/dev/null 2>&1 || mir_sync_rc=$?
"${MIR_ENV[@]}" "$TEST_BASH" "$REPO_ROOT/scripts/sync-codex-mirror.sh" --check >/dev/null 2>&1 || mir_chk_rc=$?
mir_sym_rc=0; mir_fifo_rc=0
ln -sf "$MIR_DIR/mark.toml" "$MIR_DIR/evil-link.toml" || exit 2
"${MIR_ENV[@]}" "$TEST_BASH" "$REPO_ROOT/scripts/sync-codex-mirror.sh" --check >/dev/null 2>&1 || mir_sym_rc=$?
rm -f "$MIR_DIR/evil-link.toml"
mkfifo "$MIR_DIR/evil-fifo.toml" || exit 2
"${MIR_ENV[@]}" "$TEST_BASH" "$REPO_ROOT/scripts/sync-codex-mirror.sh" --check >/dev/null 2>&1 || mir_fifo_rc=$?
rm -f "$MIR_DIR/evil-fifo.toml"

mir_all6_ok=0
if [ -n "$TOML_PY" ] && "$TOML_PY" -I -B - "$MIR_DIR" <<'PY'
import pathlib, sys, tomllib
d = pathlib.Path(sys.argv[1])
for role in ("anthory", "mark", "octavion", "posca", "atia", "vorenus"):
    p = d / f"{role}.toml"
    raw = p.read_bytes()
    assert raw.split(b"\n", 1)[0] == b"# managed-by: sync-codex-mirror.sh v2", f"bad header in {p}"
    parsed = tomllib.loads(raw.decode("utf-8"))
    if role in ("mark", "octavion", "atia"):
        assert set(parsed) == {"name", "description", "sandbox_mode", "developer_instructions"}, f"bad keys in {p}"
        assert parsed["sandbox_mode"] == "read-only", f"bad sandbox_mode in {p}"
    else:
        assert set(parsed) == {"name", "description", "developer_instructions"}, f"bad keys in {p}"
        assert "sandbox_mode" not in parsed, f"unexpected sandbox_mode in {p}"
    assert parsed["name"] == role, f"name mismatch in {p}"
PY
then
  mir_all6_ok=1
fi
if [ "$mir_col_rc" -eq 2 ] && [ "$mir_col_intact" -eq 1 ] && [ "$mir_case_rc" -eq 2 ] \
   && [ "$mir_sync_rc" -eq 0 ] && [ "$mir_chk_rc" -eq 0 ] \
   && [ "$mir_sym_rc" -eq 2 ] && [ "$mir_fifo_rc" -eq 2 ] \
   && cmp -s "$TMPD/user-note.toml.ref" "$MIR_DIR/user-note.toml" \
   && [ ! -e "$MIR_DIR/stale-role.toml" ] \
   && [ "$mir_all6_ok" -eq 1 ]; then
  PASS=$((PASS + 1)); echo "PASS  C07/C08/F19: isolated sync-codex-mirror preserves collisions, upgrades v1, rejects case/symlink/FIFO, parses all 6 TOMLs"
else
  FAIL=$((FAIL + 1)); echo "FAIL  C07/C08/F19: col=$mir_col_rc intact=$mir_col_intact case=$mir_case_rc sync=$mir_sync_rc chk=$mir_chk_rc sym=$mir_sym_rc fifo=$mir_fifo_rc all6=$mir_all6_ok"
fi

# Round-2 regression probes for write_gate.py and bash_gate.py hardening.
r2_wg_ok=0
if TEST_BASH="$TEST_BASH" python3 -I -B - "$WRITE_HOOK" "$FLEET_FAKE" "$TMPD" "$TEST_HOME" "$TEST_CONFIG" <<'PY'
import json, os, subprocess, sys
wh, fleet, tmpd, home, cfg = sys.argv[1:6]
test_bash = os.environ.get("TEST_BASH", "/bin/bash")
env = {"PATH": os.environ["PATH"], "HOME": home, "TMPDIR": tmpd, "CLAUDE_CONFIG_DIR": cfg}

def run_w(agent, path):
    p = json.dumps({"agent_type": agent, "tool_input": {"file_path": path}})
    r = subprocess.run([test_bash, wh], input=p, text=True, capture_output=True, env=env, timeout=3)
    return r.returncode, r.stderr

for ro in ("mark", "octavion", "atia"):
    rc, err = run_w(ro, os.path.join(tmpd, "ordinary-ro.txt"))
    assert rc == 2 and "(rule:read-only-role)" in err, f"{ro} allowed ordinary write: rc={rc} err={err}"

# Dangling symlink reached through an intermediate symlink into protected config/.
alias_cfg = os.path.join(tmpd, "alias-cfg")
os.symlink(os.path.join(fleet, "config"), alias_cfg)
dangling_via_alias = os.path.join(tmpd, "dangling-to-alias")
os.symlink(os.path.join(alias_cfg, "does-not-exist-yet.tsv"), dangling_via_alias)
rc, err = run_w("vorenus", dangling_via_alias)
assert rc == 2 and "(rule:self-protect)" in err, f"dangling alias missed: rc={rc} err={err}"

# Outward symlink sitting inside protected hooks/, reached through an alias of hooks/.
out_target = os.path.join(tmpd, "outside-via-protected.txt")
out_link = os.path.join(fleet, "hooks", "outward-link.txt")
os.symlink(out_target, out_link)
alias_hooks = os.path.join(tmpd, "alias-hooks")
os.symlink(os.path.join(fleet, "hooks"), alias_hooks)
rc, err = run_w("vorenus", os.path.join(alias_hooks, "outward-link.txt"))
os.unlink(out_link)
assert rc == 2 and "(rule:self-protect)" in err, f"intermediate protected alias missed: rc={rc} err={err}"

# Hardlink to *.md under .cc-suite must be blocked.
cc_dir = os.path.join(fleet, ".cc-suite")
os.makedirs(cc_dir, exist_ok=True)
cc_md = os.path.join(cc_dir, "policy.md")
open(cc_md, "w", encoding="utf-8").write("secret\n")
cc_hl = os.path.join(tmpd, "cc-md-hardlink.txt")
os.link(cc_md, cc_hl)
rc, err = run_w("vorenus", cc_hl)
assert rc == 2 and "(rule:self-protect)" in err, f".cc-suite md hardlink missed: rc={rc} err={err}"
PY
then
  r2_wg_ok=1
fi
if [ "$r2_wg_ok" -eq 1 ]; then
  PASS=$((PASS + 1)); echo "PASS  R2 write_gate: read-only roles, dangling alias, intermediate protected namespace, .cc-suite md hardlink denied"
else
  FAIL=$((FAIL + 1)); echo "FAIL  R2 write_gate regression check failed"
fi

r2_bg_ok=0
if TEST_BASH="$TEST_BASH" python3 -I -B - "$LIVE_BASH_HOOK" "$TMPD" "$TEST_HOME" "$TEST_CONFIG" <<'PY'
import json, os, subprocess, sys
bh, tmpd, home, cfg = sys.argv[1:5]
test_bash = os.environ.get("TEST_BASH", "/bin/bash")
env = {"PATH": os.environ["PATH"], "HOME": home, "TMPDIR": tmpd, "CLAUDE_CONFIG_DIR": cfg}
cases = [
    ("go test -test.coverprofile=out", 2),
    ("go test -test.outputdir=/tmp", 2),
    ("make test --f=evil", 2),
    ("file --magic=evil foo", 2),
    ("go test -cover=false", 0),
    ("make test -n", 0),
    ("file -b foo", 0),
]
for cmd, want in cases:
    p = json.dumps({"agent_type": "vorenus", "tool_input": {"command": cmd}})
    r = subprocess.run([test_bash, bh], input=p, text=True, capture_output=True, env=env, timeout=3)
    assert r.returncode == want, f"{cmd!r}: rc={r.returncode} want={want} err={r.stderr}"
PY
then
  r2_bg_ok=1
fi
if [ "$r2_bg_ok" -eq 1 ]; then
  PASS=$((PASS + 1)); echo "PASS  R2 bash_gate: -test.*, abbreviated make/file denied; -cover=false, make test -n, file -b allowed"
else
  FAIL=$((FAIL + 1)); echo "FAIL  R2 bash_gate regression check failed"
fi

echo
echo "==> result: $PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" -eq 0 ]
