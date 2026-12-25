#!/usr/bin/env bash
#
# grok-hooks-registration.test.sh — asserts the Grok hook registration file
# registers both active fleet gates (PreToolUse Bash and Write|Edit) with the
# expected executable targets, command type, matchers, timeouts, and failClosed
# setting. When that file is absent and grok is installed, checks Grok's Claude
# compatibility layer via `grok inspect --json`.
#
# Runs deterministic in-memory self-tests for BOTH native and compat validators
# unconditionally before any live-file skip decision.
# Override the path with GROK_GATES for tests and alternate hosts.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2
GROK_GATES="${GROK_GATES:-$HOME/.grok/hooks/agent-gates.json}"

echo "==> Grok hook registration ($GROK_GATES)"

if ! command -v python3 >/dev/null 2>&1; then
  echo "FATAL: python3 required for grok-hooks-registration.test.sh" >&2
  exit 2
fi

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
VALIDATOR_PY="$TMPD/validate_grok.py"

cat > "$VALIDATOR_PY" <<'PY'
import json
import os
import pathlib
import shlex
import stat
import sys


def report(ok, msg):
    print(("ok" if ok else "bad") + "\t" + msg)


def names(matcher):
    return {part.strip() for part in str(matcher or "").split("|") if part.strip()}


def _is_regular_exec(path):
    try:
        st = os.stat(path)
    except OSError:
        return False
    return stat.S_ISREG(st.st_mode) and os.access(path, os.X_OK)


def _first_token(raw_cmd):
    if not isinstance(raw_cmd, str) or not raw_cmd.strip():
        return "", []
    try:
        parts = shlex.split(raw_cmd)
    except ValueError:
        parts = raw_cmd.strip().split()
    if not parts:
        return "", []
    return parts[0], parts


def _mentions_gate(raw_cmd, script_name):
    first, _parts = _first_token(raw_cmd)
    if not first:
        return False
    return os.path.basename(first) == script_name or script_name in raw_cmd


def _matches_exact_exec(raw_cmd, expected_resolved):
    first, parts = _first_token(raw_cmd)
    if len(parts) != 1 or not first:
        return False, ""
    cmd = os.path.expanduser(first)
    if not os.path.isabs(cmd):
        return False, ""
    if os.path.exists(cmd) and os.path.realpath(cmd) == str(expected_resolved):
        return True, cmd
    return False, ""


def validate_native(doc, repo_root):
    out = []
    if not isinstance(doc, dict):
        return [("bad", "registration root must be a JSON object")]
    hooks = doc.get("hooks")
    if not isinstance(hooks, dict):
        return [("bad", "registration has no top-level hooks object")]

    def entries(event):
        value = hooks.get(event, [])
        if not isinstance(value, list):
            return
        for group in value:
            if not isinstance(group, dict):
                continue
            matcher = group.get("matcher", "")
            for hook in group.get("hooks", []) or []:
                if isinstance(hook, dict):
                    yield matcher, hook

    expected_hooks = [
        ("PreToolUse", "restrict-bash-by-agent.sh", 5, {"Bash"}),
        ("PreToolUse", "restrict-mutator-write.sh", 5, {"Write", "Edit", "write"}),
    ]
    for event, script, timeout, required_matchers in expected_hooks:
        expected = (pathlib.Path(repo_root) / "hooks" / script).resolve()
        all_mentions = []
        valid_hits = []
        for matcher, hook in entries(event):
            raw_cmd = hook.get("command", "")
            if _mentions_gate(raw_cmd, script):
                all_mentions.append((matcher, hook, raw_cmd))
                ok_exact, cmd = _matches_exact_exec(raw_cmd, expected)
                if ok_exact:
                    valid_hits.append((matcher, hook, cmd))
        out.append((
            "ok" if len(all_mentions) == 1 and len(valid_hits) == 1 else "bad",
            f"{event} registers executable {script} exactly once (mentions={len(all_mentions)}, valid={len(valid_hits)})",
        ))
        if len(all_mentions) != 1 or len(valid_hits) != 1:
            continue
        matcher, hook, cmd = valid_hits[0]
        out.append(("ok" if hook.get("type") == "command" else "bad", f"{script} type is command (got {hook.get('type')!r})"))
        out.append(("ok" if _is_regular_exec(cmd) else "bad", f"{script} resolved target is regular executable file"))
        out.append(("ok" if hook.get("timeout") == timeout else "bad", f"{script} timeout is {timeout} (got {hook.get('timeout')!r})"))
        out.append(("ok" if hook.get("failClosed") is True else "bad", f"{script} sets failClosed true"))
        out.append(("ok" if required_matchers <= names(matcher) else "bad", f"{script} matcher {matcher!r} covers {sorted(required_matchers)}"))

    for event, retired in (
        ("PreToolUse", "xixi/restrict-write.sh"),
        ("PostToolUse", "xixi/copy-on-write.sh"),
    ):
        retired_base = os.path.basename(retired)
        hits = [
            hook for _m, hook in entries(event)
            if isinstance(hook.get("command"), str) and (
                retired in hook["command"] or _mentions_gate(hook["command"], retired_base)
            )
        ]
        out.append(("ok" if len(hits) == 0 else "bad", f"retired {event} {retired} is not registered"))
    return out


def validate_compat(doc, repo_root):
    if not isinstance(doc, dict):
        return [("bad", "inspect output root must be a JSON object")]
    hooks = doc.get("hooks")
    if not isinstance(hooks, list):
        return [("bad", "inspect output has no hooks list")]

    out = []
    checks = [
        ("pre_tool_use", "restrict-bash-by-agent.sh", {"Bash"}),
        ("pre_tool_use", "restrict-mutator-write.sh", {"Write", "Edit"}),
    ]
    for event, script, req in checks:
        expected = (pathlib.Path(repo_root) / "hooks" / script).resolve()
        all_mentions = []
        valid_hits = []
        for hook in hooks:
            if not isinstance(hook, dict) or hook.get("event") != event:
                continue
            target = hook.get("target") or ""
            if _mentions_gate(target, script):
                all_mentions.append(hook)
                ok_exact, cmd = _matches_exact_exec(target, expected)
                if ok_exact and _is_regular_exec(cmd):
                    valid_hits.append(hook)
        out.append((
            "ok" if len(all_mentions) == 1 and len(valid_hits) == 1 else "bad",
            f"{script} loaded under {event} exactly once (mentions={len(all_mentions)}, valid={len(valid_hits)})",
        ))
        if len(all_mentions) != 1 or len(valid_hits) != 1:
            continue
        hit = valid_hits[0]
        if "type" in hit:
            out.append(("ok" if hit.get("type") == "command" else "bad", f"{script} type is command (got {hit.get('type')!r})"))
        if "timeout" in hit:
            out.append(("ok" if hit.get("timeout") == 5 else "bad", f"{script} timeout is 5 (got {hit.get('timeout')!r})"))
        if "failClosed" in hit:
            out.append(("ok" if hit.get("failClosed") is True else "bad", f"{script} sets failClosed true (got {hit.get('failClosed')!r})"))
        matcher = hit.get("matcher")
        out.append(("ok" if req <= names(matcher) else "bad", f"{script} matcher {matcher!r} covers {sorted(req)}"))

    for event, retired in (("pre_tool_use", "restrict-write.sh"), ("post_tool_use", "copy-on-write.sh")):
        hits = []
        for h in hooks:
            if not isinstance(h, dict) or h.get("event") != event:
                continue
            first, _parts = _first_token(h.get("target") or "")
            if first and os.path.basename(first) == retired:
                hits.append(h)
        out.append(("ok" if len(hits) == 0 else "bad", f"retired {retired} is not loaded under {event}"))

    errors = doc.get("load_errors") or []
    out.append(("ok" if not errors else "bad", "no Grok hook load errors"))
    return out


def has_bad(res):
    return any(v == "bad" for v, _ in res)


def run_selftests(repo_root):
    bash_path = str((pathlib.Path(repo_root) / "hooks" / "restrict-bash-by-agent.sh").resolve())
    write_path = str((pathlib.Path(repo_root) / "hooks" / "restrict-mutator-write.sh").resolve())
    st_out = []

    def expect(ok_cond, msg):
        st_out.append(("ok" if ok_cond else "bad", msg))

    good_native = {
        "hooks": {"PreToolUse": [
            {"matcher": "Bash", "hooks": [{"type": "command", "command": bash_path, "timeout": 5, "failClosed": True}]},
            {"matcher": "Write|Edit|write", "hooks": [{"type": "command", "command": write_path, "timeout": 5, "failClosed": True}]},
        ]}
    }
    expect(not has_bad(validate_native(good_native, repo_root)), "selftest: native accepts valid registration")
    expect(has_bad(validate_native([], repo_root)), "selftest: native rejects [] root")
    expect(has_bad(validate_native({"hooks": {"PreToolUse": [
        {"matcher": "Bash", "hooks": [{"type": "command", "command": "/nonexistent/restrict-bash-by-agent.sh", "timeout": 5, "failClosed": True}]},
        {"matcher": "Write|Edit|write", "hooks": [{"type": "command", "command": "/nonexistent/restrict-mutator-write.sh", "timeout": 5, "failClosed": True}]},
    ]}}, repo_root)), "selftest: native rejects nonexistent targets")
    expect(has_bad(validate_native({"hooks": {"PreToolUse": [
        {"matcher": "Bash", "hooks": [{"type": "command", "command": bash_path, "timeout": 5, "failClosed": True}]},
        {"matcher": "Write|write", "hooks": [{"type": "command", "command": write_path, "timeout": 5, "failClosed": True}]},
    ]}}, repo_root)), "selftest: native rejects missing Edit matcher")
    expect(has_bad(validate_native({"hooks": {"PreToolUse": [
        {"matcher": "Bash", "hooks": [{"type": "prompt", "command": bash_path, "timeout": 5, "failClosed": True}]},
        {"matcher": "Write|Edit|write", "hooks": [{"type": "command", "command": write_path, "timeout": 5, "failClosed": True}]},
    ]}}, repo_root)), "selftest: native rejects type=prompt")
    expect(has_bad(validate_native({"hooks": {"PreToolUse": [
        {"matcher": "Bash", "hooks": [
            {"type": "command", "command": bash_path, "timeout": 5, "failClosed": True},
            {"type": "command", "command": bash_path + " --extra", "timeout": 5, "failClosed": True},
        ]},
        {"matcher": "Write|Edit|write", "hooks": [{"type": "command", "command": write_path, "timeout": 5, "failClosed": True}]},
    ]}}, repo_root)), "selftest: native rejects extra malformed duplicate gate")

    good_compat = {"hooks": [
        {"event": "pre_tool_use", "matcher": "Bash", "target": bash_path, "type": "command", "timeout": 5, "failClosed": True},
        {"event": "pre_tool_use", "matcher": "Write|Edit", "target": write_path, "type": "command", "timeout": 5, "failClosed": True},
    ]}
    expect(not has_bad(validate_compat(good_compat, repo_root)), "selftest: compat accepts valid inspect payload")
    expect(has_bad(validate_compat([], repo_root)), "selftest: compat rejects [] root")
    expect(has_bad(validate_compat({"hooks": [
        {"event": "pre_tool_use", "matcher": "Bash", "target": "/nonexistent/restrict-bash-by-agent.sh"},
        {"event": "pre_tool_use", "matcher": "Write|Edit", "target": "/nonexistent/restrict-mutator-write.sh"},
    ]}, repo_root)), "selftest: compat rejects nonexistent targets")
    expect(has_bad(validate_compat({"hooks": [
        {"event": "pre_tool_use", "matcher": "Bash", "target": bash_path, "type": "prompt"},
        {"event": "pre_tool_use", "matcher": "Write|Edit", "target": write_path, "type": "command"},
    ]}, repo_root)), "selftest: compat rejects type=prompt")
    expect(has_bad(validate_compat({"hooks": [
        {"event": "pre_tool_use", "matcher": "Bash", "target": bash_path, "type": "command"},
        {"event": "pre_tool_use", "matcher": "Bash", "target": bash_path + " --extra", "type": "command"},
        {"event": "pre_tool_use", "matcher": "Write|Edit", "target": write_path, "type": "command"},
    ]}, repo_root)), "selftest: compat rejects extra malformed duplicate gate")
    expect(has_bad(validate_compat({"hooks": [
        {"event": "pre_tool_use", "matcher": "Bash", "target": bash_path, "type": "command"},
        {"event": "pre_tool_use", "matcher": "Write|Edit", "target": write_path, "type": "command"},
        {"event": "pre_tool_use", "matcher": "Write", "target": "/x/restrict-write.sh --arg", "type": "command"},
    ]}, repo_root)), "selftest: compat rejects retired script with trailing arguments")
    return st_out


mode = sys.argv[1]
repo_root = sys.argv[2]

if mode == "selftest":
    res = run_selftests(repo_root)
elif mode == "native":
    target_path = sys.argv[3]
    try:
        with open(target_path, encoding="utf-8") as fh:
            doc = json.load(fh)
    except Exception as exc:
        report(False, f"registration is not valid JSON: {exc}")
        sys.exit(0)
    res = validate_native(doc, repo_root)
elif mode == "compat":
    try:
        doc = json.load(sys.stdin)
    except Exception as exc:
        report(False, f"inspect output is not valid JSON: {exc}")
        sys.exit(0)
    res = validate_compat(doc, repo_root)
else:
    sys.stderr.write(f"unknown mode: {mode}\n")
    sys.exit(2)

for verdict, msg in res:
    report(verdict == "ok", msg)
PY

TOTAL_PASS=0
TOTAL_FAIL=0
TOTAL_SKIP=0

consume_results() {
  local results="$1"
  local seen=0 verdict message
  while IFS=$'\t' read -r verdict message; do
    [[ -z "$verdict" && -z "$message" ]] && continue
    seen=$((seen + 1))
    case "$verdict" in
      ok)  TOTAL_PASS=$((TOTAL_PASS + 1)); echo "PASS  $message" ;;
      bad) TOTAL_FAIL=$((TOTAL_FAIL + 1)); echo "FAIL  $message" >&2 ;;
      *)   TOTAL_FAIL=$((TOTAL_FAIL + 1)); echo "FAIL  unknown validator verdict: $verdict $message" >&2 ;;
    esac
  done <<< "$results"
  if [[ "$seen" -eq 0 ]]; then
    echo "FATAL: registration validator emitted zero assertions" >&2
    exit 2
  fi
}

# Always run deterministic validator self-tests regardless of host registration.
st_rc=0
st_out="$(python3 -I -B "$VALIDATOR_PY" selftest "$REPO_ROOT")" || st_rc=$?
if [[ "$st_rc" -ne 0 ]]; then
  echo "FATAL: validator self-tests crashed (rc=$st_rc)" >&2
  exit 2
fi
consume_results "$st_out"

if [[ -f "$GROK_GATES" ]]; then
  vrc=0
  vout="$(python3 -I -B "$VALIDATOR_PY" native "$REPO_ROOT" "$GROK_GATES")" || vrc=$?
  if [[ "$vrc" -ne 0 ]]; then
    echo "FATAL: native validator crashed (rc=$vrc)" >&2
    exit 2
  fi
  consume_results "$vout"
elif command -v grok >/dev/null 2>&1; then
  echo "    no native registration file; checking Grok's Claude compatibility layer"
  INSPECT="$(grok inspect --json 2>/dev/null)" || {
    echo "FATAL: grok inspect --json failed" >&2
    exit 2
  }
  vrc=0
  vout="$(printf '%s' "$INSPECT" | python3 -I -B "$VALIDATOR_PY" compat "$REPO_ROOT")" || vrc=$?
  if [[ "$vrc" -ne 0 ]]; then
    echo "FATAL: compat validator crashed (rc=$vrc)" >&2
    exit 2
  fi
  consume_results "$vout"
else
  TOTAL_SKIP=$((TOTAL_SKIP + 1))
  echo "SKIP  live Grok registration inspection (no native file and no grok binary)"
fi

echo
echo "==> result: $TOTAL_PASS passed, $TOTAL_FAIL failed, $TOTAL_SKIP skipped"
[[ "$TOTAL_FAIL" -eq 0 ]]
