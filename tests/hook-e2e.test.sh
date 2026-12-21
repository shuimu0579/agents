#!/usr/bin/env bash
#
# hook-e2e.test.sh — registration + executable + realistic PreToolUse payload chain.
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2
HOOK="${HOOK_PATH:-${HOOK_SRC:-$REPO_ROOT/hooks/restrict-bash-by-agent.sh}}"
WRITE_HOOK="${WRITE_HOOK_PATH:-${WRITE_HOOK_SRC:-$REPO_ROOT/hooks/restrict-mutator-write.sh}}"
SETTINGS="${SETTINGS:-$REPO_ROOT/tests/fixtures/settings.json}"

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1" >&2; }

echo "==> hook E2E: settings registration + executable payload chain"

TMP_ROOT="$(mktemp -d)" || { echo "FATAL: mktemp -d failed" >&2; exit 2; }
[[ -n "$TMP_ROOT" && -d "$TMP_ROOT" ]] || { echo "FATAL: invalid TMP_ROOT" >&2; exit 2; }
trap 'chmod -R u+rwx "$TMP_ROOT" 2>/dev/null; rm -rf -- "$TMP_ROOT"' EXIT
mkdir -p "$TMP_ROOT/home/.claude" "$TMP_ROOT/cwd" || exit 2

# In deterministic checkout mode, install the checkout fleet into an isolated
# $TMP_ROOT/home/.claude/agents so fixture ~/.claude/agents/... paths never
# depend on the real host HOME. Keep real HOME strictly for installed mode.
if [[ "${FLEET_TEST_INSTALLED:-0}" == "1" ]]; then
  REG_HOME="$HOME"
  CHECK_HOOK="$HOOK"
  CHECK_WRITE_HOOK="$WRITE_HOOK"
else
  REG_HOME="$TMP_ROOT/home"
  ISO_FLEET="$REG_HOME/.claude/agents"
  mkdir -p "$ISO_FLEET" || exit 2
  cp -R "$REPO_ROOT/hooks" "$ISO_FLEET/hooks" || exit 2
  cp -R "$REPO_ROOT/config" "$ISO_FLEET/config" || exit 2
  cp -R "$REPO_ROOT/tools" "$ISO_FLEET/tools" || exit 2
  chmod +x "$ISO_FLEET/hooks/restrict-bash-by-agent.sh" "$ISO_FLEET/hooks/restrict-mutator-write.sh" || exit 2
  CHECK_HOOK="$ISO_FLEET/hooks/restrict-bash-by-agent.sh"
  CHECK_WRITE_HOOK="$ISO_FLEET/hooks/restrict-mutator-write.sh"
fi

# Validate standalone absolute executable registration (no relative-path fallback)
# and run both Bash and Write/Edit events directly through the registered command
# from an unrelated cwd ($TMP_ROOT/cwd).
check_registration() {
  HOME="$REG_HOME" python3 -I -B - "$SETTINGS" "$1" "$2" "$TMP_ROOT" <<'REGISTRATION'
import json, os, pathlib, re, shlex, subprocess, sys
settings_file, expected, mode, temp = sys.argv[1:]
expected = pathlib.Path(expected).resolve()
try:
    settings = json.loads(pathlib.Path(settings_file).read_text(encoding="utf-8"))
    entries = settings.get("hooks", {}).get("PreToolUse", [])
    tools = ("Bash",) if mode == "bash" else ("Write", "Edit")
    commands = {tool: [] for tool in tools}
    for entry in entries:
        matcher = entry.get("matcher", "")
        if mode == "bash" and matcher != "Bash":
            continue
        if not all(re.fullmatch(matcher, tool) for tool in tools):
            continue
        for hook in entry.get("hooks", []):
            if hook.get("type") != "command":
                continue
            raw_command = hook.get("command", "")
            words = shlex.split(raw_command)
            if len(words) != 1:
                continue
            if words[0].startswith("~") and not raw_command.lstrip().startswith("~"):
                continue
            command = os.path.expanduser(words[0])
            if not os.path.isabs(command):
                raise ValueError(f"relative hook command is unsupported: {raw_command!r}")
            if pathlib.Path(command).name != expected.name:
                continue
            if not os.path.exists(command) or pathlib.Path(command).resolve() != expected:
                continue
            if not os.access(command, os.X_OK):
                continue
            if hook.get("timeout") != 5:
                raise ValueError(f"{expected.name} timeout is {hook.get('timeout')!r}, want 5")
            for tool in tools:
                commands[tool].append(command)
    if not all(commands.values()):
        raise ValueError("missing executable registration covering " + " and ".join(tools))

    env = {
        "PATH": os.environ["PATH"],
        "HOME": temp + "/home",
        "CLAUDE_CONFIG_DIR": temp + "/home/.claude",
        "TMPDIR": temp,
    }
    if mode == "write":
        for tool, registered in commands.items():
            for command in registered:
                for protected in (True, False):
                    payload = {
                        "agent_type": "vorenus",
                        "tool_name": tool,
                        "hook_event_name": "PreToolUse",
                        "cwd": temp + "/cwd",
                        "tool_input": {
                            "file_path": temp + (
                                "/home/.claude/settings.json" if protected else "/cwd/test.txt"
                            )
                        },
                    }
                    result = subprocess.run(
                        [command], input=json.dumps(payload), text=True,
                        capture_output=True, cwd=temp + "/cwd", env=env, timeout=5,
                    )
                    if result.returncode != (2 if protected else 0):
                        raise ValueError(f"{tool} registered chain: exit={result.returncode}: {result.stderr}")
                    if protected:
                        response = json.loads(result.stdout)["hookSpecificOutput"]
                        if (response.get("permissionDecision") != "deny"
                                or "rule:self-protect" not in response.get("permissionDecisionReason", "")):
                            raise ValueError(f"{tool} denied for wrong reason: {result.stdout}")
    else:
        for command in commands["Bash"]:
            for cmd_str, want_rc, want_rule in (
                ("git status", 0, None),
                ("cp x hooks/y", 2, "rule:allowlist"),
                ("git status\necho bad", 2, "rule:no-shell-meta"),
            ):
                payload = {
                    "agent_type": "vorenus",
                    "tool_name": "Bash",
                    "hook_event_name": "PreToolUse",
                    "cwd": temp + "/cwd",
                    "tool_input": {"command": cmd_str},
                }
                result = subprocess.run(
                    [command], input=json.dumps(payload), text=True,
                    capture_output=True, cwd=temp + "/cwd", env=env, timeout=5,
                )
                if result.returncode != want_rc:
                    raise ValueError(f"Bash registered chain ({cmd_str!r}): exit={result.returncode} want={want_rc}")
                if want_rule:
                    response = json.loads(result.stdout)["hookSpecificOutput"]
                    if (response.get("permissionDecision") != "deny"
                            or want_rule not in response.get("permissionDecisionReason", "")):
                        raise ValueError(f"Bash denied for wrong reason: {result.stdout}")
except (OSError, ValueError, TypeError, AttributeError, KeyError, re.error, subprocess.TimeoutExpired) as exc:
    print(f"registration FAIL: {exc}", file=sys.stderr)
    sys.exit(1)
REGISTRATION
}

if [[ -f "$SETTINGS" ]] && command -v python3 >/dev/null 2>&1 \
   && check_registration "$CHECK_HOOK" bash; then
  pass "settings registers restrict-bash-by-agent.sh under PreToolUse matcher Bash and chain works"
else
  fail "restrict-bash-by-agent.sh registration or Bash E2E chain failed in $SETTINGS"
fi

[[ -x "$HOOK" ]] && pass "hook is executable: $HOOK" || fail "hook is missing or not executable: $HOOK"
[[ -x "$WRITE_HOOK" ]] && pass "write self-protect hook is executable: $WRITE_HOOK" || fail "write self-protect hook is missing or not executable: $WRITE_HOOK"

if [[ -f "$SETTINGS" ]] && command -v python3 >/dev/null 2>&1 \
   && check_registration "$CHECK_WRITE_HOOK" write; then
  pass "settings registers restrict-mutator-write.sh and its Write/Edit chain allows safe paths and denies protected paths"
else
  fail "restrict-mutator-write.sh registration or registered Write/Edit chain failed in $SETTINGS"
fi

# Exercise the live 6-role contract directly.
SAFE_CWD="$TMP_ROOT/cwd"
TMP_HOME="$TMP_ROOT/home"
mkdir -p "$SAFE_CWD" "$TMP_HOME" || exit 2
AUDIT_LOG="$TMP_HOME/.claude/hooks/audit/gate.log"

run_case() {
  local desc="$1" payload="$2" expected="$3" want_rule="$4" output rc=0
  if [[ ! -x "$HOOK" ]]; then
    fail "$desc (hook is not executable)"
    return
  fi
  output="$(cd "$SAFE_CWD" && printf '%s' "$payload" | env -i PATH="$PATH" TMPDIR="$TMP_ROOT" CLAUDE_CONFIG_DIR="$TMP_HOME/.claude" HOME="$TMP_HOME" "$HOOK" 2>&1)" || rc=$?
  if [[ "$rc" -eq "$expected" ]] && { [[ -z "$want_rule" ]] || [[ "$output" == *"$want_rule"* ]]; }; then
    pass "$desc"
  else
    fail "$desc (exit=$rc want=$expected rule='$want_rule'; output: $(printf '%s' "$output" | tr '\n' ' | '))"
  fi
}

allowed_payload='{"session_id":"e2e-session","transcript_path":"/tmp/e2e-transcript.jsonl","hook_event_name":"PreToolUse","tool_name":"Bash","agent_type":"vorenus","tool_input":{"command":"git status"}}'
blocked_payload='{"session_id":"e2e-session","transcript_path":"/tmp/e2e-transcript.jsonl","hook_event_name":"PreToolUse","tool_name":"Bash","agent_type":"vorenus","tool_input":{"command":"cp x hooks/y"}}'
newline_payload='{"session_id":"e2e-session","transcript_path":"/tmp/e2e-transcript.jsonl","hook_event_name":"PreToolUse","tool_name":"Bash","agent_type":"vorenus","tool_input":{"command":"git status\necho unexpected"}}'
main_payload='{"session_id":"main-session","transcript_path":"/tmp/main-transcript.jsonl","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"cp x hooks/y"}}'

run_case "full payload: allowlisted vorenus command exits 0" "$allowed_payload" 0 ""
run_case "full payload: disallowed vorenus write command exits 2 (rule:allowlist)" "$blocked_payload" 2 "rule:allowlist"
run_case "full payload: newline-containing command exits 2 (rule:no-shell-meta)" "$newline_payload" 2 "rule:no-shell-meta"
run_case "main-session payload: absent agent_type passes through" "$main_payload" 0 ""

attribution_output="$(cd "$SAFE_CWD" && printf '%s' "$main_payload" | env -i PATH="$PATH" TMPDIR="$TMP_ROOT" CLAUDE_CONFIG_DIR="$TMP_HOME/.claude" HOME="$TMP_HOME" "$HOOK" 2>&1)"
attribution_rc=$?
if [[ "$attribution_rc" -eq 0 && "$attribution_output" == *'agent_type=<absent>'* ]]; then
  pass "missing agent_type is observable without constraining main-session Bash"
else
  fail "missing agent_type attribution mismatch (exit=$attribution_rc)"
fi

if grep -Eq '^[0-9]+ hook=bash session_id=[0-9a-f]{12} agent_type=vorenus rule=allowlist decision=allow$' "$AUDIT_LOG" \
   && grep -Eq '^[0-9]+ hook=bash session_id=[0-9a-f]{12} agent_type=<absent> rule=main-session decision=allow$' "$AUDIT_LOG" \
   && ! grep -q 'e2e-session' "$AUDIT_LOG" \
   && ! grep -q 'cp x hooks/y' "$AUDIT_LOG"; then
  pass "audit log records hook, redacted session_id, agent_type, rule, decision (no command body)"
else
  fail "audit log content mismatch"
fi

# Real append-failure test inside an otherwise valid audit directory (non-writable gate.log).
FAIL_CFG="$TMP_ROOT/fail-audit-claude"
mkdir -p "$FAIL_CFG/hooks/audit" && chmod 700 "$FAIL_CFG/hooks/audit" || exit 2
touch "$FAIL_CFG/hooks/audit/gate.log" && chmod 400 "$FAIL_CFG/hooks/audit/gate.log" || exit 2
chmod 500 "$FAIL_CFG/hooks/audit" || exit 2
fo_allow_rc=0; fo_deny_rc=0
fo_deny_out=""
printf '%s' "$allowed_payload" | env -i PATH="$PATH" TMPDIR="$TMP_ROOT" CLAUDE_CONFIG_DIR="$FAIL_CFG" HOME="$TMP_HOME" "$HOOK" >/dev/null 2>&1 || fo_allow_rc=$?
fo_deny_out="$(printf '%s' "$blocked_payload" | env -i PATH="$PATH" TMPDIR="$TMP_ROOT" CLAUDE_CONFIG_DIR="$FAIL_CFG" HOME="$TMP_HOME" "$HOOK" 2>&1)" || fo_deny_rc=$?
chmod 700 "$FAIL_CFG/hooks/audit" && chmod 600 "$FAIL_CFG/hooks/audit/gate.log" || true
if [[ "$fo_allow_rc" -eq 0 && "$fo_deny_rc" -eq 2 && "$fo_deny_out" == *'(rule:allowlist)'* && ! -s "$FAIL_CFG/hooks/audit/gate.log" ]]; then
  pass "audit append failure leaves both allow and deny decisions unchanged"
else
  fail "audit append failure altered decisions or wrote log (allow=$fo_allow_rc deny=$fo_deny_rc)"
fi

echo
# --- live 6-role policy: a review role gets no general shell (ADR 0008) ---
live_payload='{"session_id":"e2e-session","transcript_path":"/tmp/e2e-transcript.jsonl","hook_event_name":"PreToolUse","tool_name":"Bash","agent_type":"mark","tool_input":{"command":"git status"}}'
live_rc=0
live_denied="$(cd "$SAFE_CWD" && printf '%s' "$live_payload" | env -i PATH="$PATH" TMPDIR="$TMP_ROOT" CLAUDE_CONFIG_DIR="$TMP_HOME/.claude" HOME="$TMP_HOME" "$HOOK" 2>&1)" || live_rc=$?
if [[ "$live_rc" -eq 2 && "$live_denied" == *'rule:allowlist'* ]]; then
  pass "live contract: a review role gets no general shell"
else
  fail "live contract did not deny generic command (exit=$live_rc; output: $(printf '%s' "$live_denied" | tr '\n' ' | '))"
fi

echo "==> result: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
