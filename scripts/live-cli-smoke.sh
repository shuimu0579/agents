#!/usr/bin/env bash
#
# live-cli-smoke.sh — opt-in, main-session-only live smoke test against real
# pinned external CLIs for READONLY roles only (F31, H1/H2/H3).
#
# Deliberately lives under scripts/ (ADR 0006 denies all of scripts/ to executors)
# so attributed agents cannot invoke it to reach another role's external CLI route.
# Deliberately NOT part of tests/run_all.sh: invokes networked vendor CLIs and
# requires explicit opt-in via `--run` or `FLEET_LIVE_SMOKE=1`.
#
# Usage:
#   bash scripts/live-cli-smoke.sh --help
#   bash scripts/live-cli-smoke.sh --run [--roles mark,octavion,atia] [--timeout 45]
#   FLEET_LIVE_SMOKE=1 bash scripts/live-cli-smoke.sh
#
set -uo pipefail
unset CDPATH
TEST_BASH="${RUNNER_BASH:-${BASH:-/bin/bash}}"

_src="${BASH_SOURCE[0]:-}"
[[ -n "$_src" ]] || { echo "live-cli-smoke: cannot locate script" >&2; exit 2; }
case "$_src" in
  */*) _dir="${_src%/*}"; [[ -z "$_dir" ]] && _dir="/" ;;
  *) _dir="." ;;
esac
SCRIPT_DIR="$(CDPATH='' cd -- "$_dir" 2>/dev/null && pwd -P)" || { echo "live-cli-smoke: cannot resolve script dir" >&2; exit 2; }
REPO_ROOT="$(CDPATH='' cd -- "${SCRIPT_DIR}/.." 2>/dev/null && pwd -P)" || { echo "live-cli-smoke: cannot resolve repo root" >&2; exit 2; }
AGENT_CLI="$REPO_ROOT/tools/agent-cli.sh"
PIN_SCRIPT="$REPO_ROOT/tools/pin-clis.sh"
PY_DIR="$REPO_ROOT/hooks/lib/py"

PY_BIN=""
for cand in /usr/local/bin/python3 /opt/homebrew/bin/python3 /usr/bin/python3; do
  if [[ -x "$cand" ]]; then
    PY_BIN="$cand"
    break
  fi
done
if [[ -z "$PY_BIN" ]]; then
  echo "live-cli-smoke: trusted python3 is required (/usr/local/bin, /opt/homebrew/bin, or /usr/bin)" >&2
  exit 2
fi

RUN_LIVE=0
if [[ "${FLEET_LIVE_SMOKE:-0}" == "1" ]]; then
  RUN_LIVE=1
fi
ROLES_CSV="mark,octavion,atia"
TIMEOUT_SEC="45"

usage() {
  cat <<'EOF'
Usage: bash scripts/live-cli-smoke.sh [OPTIONS]

Main-session-only, opt-in smoke check against real pinned external CLIs via
tools/agent-cli.sh. Restricted strictly to readonly roles (default:
mark,octavion,atia); full-access write roles are refused. Runs each selected
role inside a fresh isolated temp git repo and verifies zero workspace changes
and exact SMOKE_OK output.

Options:
  --run             Execute live CLI calls (or set FLEET_LIVE_SMOKE=1)
  --roles <csv>     Comma-separated readonly role list (default: mark,octavion,atia)
  --timeout <sec>   Per-attempt timeout in seconds, in [0.05, 86400] (default: 45)
  -h, --help        Show this help and exit 0
EOF
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --run)
      RUN_LIVE=1
      shift
      ;;
    --roles)
      if [[ "$#" -lt 2 || -z "${2:-}" ]]; then
        echo "live-cli-smoke: --roles requires a non-empty comma-separated list" >&2
        exit 2
      fi
      ROLES_CSV="$2"
      shift 2
      ;;
    --roles=*)
      ROLES_CSV="${1#--roles=}"
      if [[ -z "$ROLES_CSV" ]]; then
        echo "live-cli-smoke: --roles requires a non-empty comma-separated list" >&2
        exit 2
      fi
      shift
      ;;
    --timeout)
      if [[ "$#" -lt 2 || -z "${2:-}" ]]; then
        echo "live-cli-smoke: --timeout requires a numeric value" >&2
        exit 2
      fi
      TIMEOUT_SEC="$2"
      shift 2
      ;;
    --timeout=*)
      TIMEOUT_SEC="${1#--timeout=}"
      if [[ -z "$TIMEOUT_SEC" ]]; then
        echo "live-cli-smoke: --timeout requires a numeric value" >&2
        exit 2
      fi
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "live-cli-smoke: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# Validate --timeout and --roles BEFORE opt-in exit or any external operation (H3/C6).
VALIDATED_ROLES=""
val_rc=0
VALIDATED_ROLES="$("$PY_BIN" -I -B - "$REPO_ROOT" "$ROLES_CSV" "$TIMEOUT_SEC" <<'PY'
import math, os, sys

repo_root, roles_csv, timeout_raw = sys.argv[1:4]
py_dir = os.path.join(repo_root, "hooks", "lib", "py")
sys.path.insert(0, py_dir)
from policy import PolicyError, load_fleet_policy

try:
    tval = float(timeout_raw)
except ValueError:
    sys.stderr.write(f"live-cli-smoke: invalid --timeout value: {timeout_raw!r}\n")
    sys.exit(2)
if not math.isfinite(tval) or tval < 0.05 or tval > 86400.0:
    sys.stderr.write(f"live-cli-smoke: --timeout must be in [0.05, 86400]: {timeout_raw!r}\n")
    sys.exit(2)

try:
    _contract, routes = load_fleet_policy(repo_root)
except PolicyError as exc:
    sys.stderr.write(f"live-cli-smoke: invalid fleet policy ({exc.rule}): {exc.message}\n")
    sys.exit(2)

if not roles_csv.strip():
    sys.stderr.write("live-cli-smoke: empty --roles list\n")
    sys.exit(2)

seen = set()
selected = []
for raw in roles_csv.split(","):
    role = raw.strip()
    if not role:
        sys.stderr.write(f"live-cli-smoke: empty entry in --roles: {roles_csv!r}\n")
        sys.exit(2)
    if role in seen:
        sys.stderr.write(f"live-cli-smoke: duplicate role in --roles: {role!r}\n")
        sys.exit(2)
    if role not in routes:
        sys.stderr.write(f"live-cli-smoke: unknown role in --roles: {role!r}\n")
        sys.exit(2)
    mode, _chain = routes[role]
    if mode != "readonly":
        sys.stderr.write(
            f"live-cli-smoke: refusing non-readonly role {role!r} (access_mode={mode}); "
            "live smoke is restricted to readonly roles\n"
        )
        sys.exit(2)
    seen.add(role)
    selected.append(role)

print("\n".join(selected))
PY
)" || val_rc=$?
if [[ "$val_rc" -ne 0 || -z "$VALIDATED_ROLES" ]]; then
  exit 2
fi

if [[ "$RUN_LIVE" -ne 1 ]]; then
  echo "NOTE  live-cli-smoke is opt-in and did NOT invoke any external CLI."
  echo "      Run with: bash scripts/live-cli-smoke.sh --run"
  echo "      Or set:   FLEET_LIVE_SMOKE=1 bash scripts/live-cli-smoke.sh"
  exit 0
fi

if [[ ! -x "$AGENT_CLI" || ! -x "$PIN_SCRIPT" || ! -f "$PY_DIR/cli_dispatch.py" ]]; then
  echo "FATAL: required fleet tools/helpers missing under $REPO_ROOT" >&2
  exit 2
fi

echo "==> checking CLI SHA-256 pins"
if ! "$TEST_BASH" "$PIN_SCRIPT" --check; then
  echo "FAIL  tools/pin-clis.sh --check failed; refusing live smoke against unpinned CLIs" >&2
  exit 1
fi

TMPD="$(mktemp -d)" || { echo "FATAL: mktemp -d failed" >&2; exit 2; }
[[ -n "$TMPD" && -d "$TMPD" ]] || { echo "FATAL: invalid TMPD" >&2; exit 2; }
cleanup() { rm -rf -- "$TMPD"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

GIT_HOME="$TMPD/git-home"
mkdir -p "$GIT_HOME" || exit 2
clean_git() {
  local dir="$1"; shift
  env -i PATH="$PATH" HOME="$GIT_HOME" TMPDIR="$TMPD" \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
    git -c core.hooksPath=/dev/null -C "$dir" "$@"
}

PASS=0
FAIL=0
COUNT=0

while IFS= read -r role; do
  [[ -z "$role" ]] && continue
  COUNT=$((COUNT + 1))

  work="$TMPD/repo-$role"
  mkdir -p "$work" || exit 2
  work_real="$(CDPATH='' cd -- "$work" 2>/dev/null && pwd -P)" || exit 2
  printf 'smoke baseline\n' > "$work_real/README.md" || exit 2
  if ! clean_git "$work_real" init -q; then
    echo "FATAL: git init failed for $role" >&2
    exit 2
  fi
  toplevel="$(clean_git "$work_real" rev-parse --show-toplevel 2>/dev/null || true)"
  toplevel_real="$(CDPATH='' cd -- "$toplevel" 2>/dev/null && pwd -P || true)"
  if [[ "$toplevel_real" != "$work_real" ]]; then
    echo "FATAL: isolated git toplevel mismatch for $role (got=$toplevel_real want=$work_real)" >&2
    exit 2
  fi
  if ! clean_git "$work_real" config user.email "smoke@example.com" \
     || ! clean_git "$work_real" config user.name "Smoke" \
     || ! clean_git "$work_real" add README.md \
     || ! clean_git "$work_real" commit -qm "baseline"; then
    echo "FATAL: failed initializing isolated temp git repo for $role" >&2
    exit 2
  fi

  snap_before="$TMPD/$role.before.json"
  if ! "$PY_BIN" -I -B - "$PY_DIR" "$work_real" "$snap_before" <<'PY'
import json, os, sys
py_dir, work, out_path = sys.argv[1:4]
sys.path.insert(0, py_dir)
import cli_dispatch as cd
snap = cd._snapshot_workspace(work)
if snap[0] != "git":
    sys.stderr.write(f"live-cli-smoke: pre-snapshot not git: {snap}\n")
    sys.exit(2)
serial = dict(snap[1])
serial["untracked"] = [list(x) for x in serial["untracked"]]
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(serial, fh)
PY
  then
    echo "FATAL: failed capturing baseline workspace snapshot for $role" >&2
    exit 2
  fi

  out_file="$TMPD/$role.out"
  err_file="$TMPD/$role.err"
  rc=0
  "$PY_BIN" -I -B - "$work_real" "$TEST_BASH" "$AGENT_CLI" "$role" "$TIMEOUT_SEC" >"$out_file" 2>"$err_file" <<'PY' || rc=$?
import os, sys
work_real, bash_bin, agent_cli, role, timeout_sec = sys.argv[1:6]
os.chdir(work_real)
clean_env = {
    k: v for k, v in os.environ.items()
    if not k.startswith("GIT_") and not k.startswith("FLEET_CLI_")
}
clean_env["GIT_CONFIG_NOSYSTEM"] = "1"
clean_env["GIT_CONFIG_GLOBAL"] = "/dev/null"
clean_env["GIT_TERMINAL_PROMPT"] = "0"
clean_env["FLEET_CLI_ATTEMPT_TIMEOUT_SEC"] = timeout_sec
os.execve(bash_bin, [bash_bin, agent_cli, "--require-readonly", role, "Reply with exactly: SMOKE_OK"], clean_env)
PY

  check_msg=""
  check_rc=0
  check_msg="$("$PY_BIN" -I -B - "$PY_DIR" "$work_real" "$snap_before" "$out_file" "$err_file" "$rc" <<'PY'
import json, os, sys
py_dir, work, before_path, out_path, err_path, rc_str = sys.argv[1:7]
sys.path.insert(0, py_dir)
import cli_dispatch as cd
rc = int(rc_str)
with open(before_path, encoding="utf-8") as fh:
    before_data = json.load(fh)
before_data["untracked"] = tuple(tuple(x) for x in before_data["untracked"])
after = cd._snapshot_workspace(work)
changes = cd._snapshot_changes(("git", before_data), after) if after[0] == "git" else ["repo-state"]
out_bytes = b""
out_size = 0
if os.path.exists(out_path):
    out_size = os.path.getsize(out_path)
    with open(out_path, "rb") as ofh:
        out_bytes = ofh.read(64)
out_ok = out_bytes in (b"SMOKE_OK", b"SMOKE_OK\n")

def safe_err_tail():
    if not os.path.exists(err_path):
        return "<empty>"
    try:
        with open(err_path, "rb") as efh:
            return cd._tail_summary_fd(efh)
    except OSError:
        return "<unreadable>"

if rc == 0 and out_ok and not changes:
    print("OK")
    sys.exit(0)
problems = []
if rc != 0:
    problems.append(f"rc={rc}")
if not out_ok:
    problems.append(f"unexpected_output_bytes={out_size}")
if changes:
    problems.append(f"workspace_changed={','.join(changes)}")
problems.append(f"err={safe_err_tail()}")
print(" ".join(problems))
sys.exit(1)
PY
)" || check_rc=$?

  if [[ "$check_rc" -eq 0 ]]; then
    PASS=$((PASS + 1))
    echo "PASS  $role (mode=readonly): rc=0, exact SMOKE_OK, snapshot unchanged"
  else
    FAIL=$((FAIL + 1))
    echo "FAIL  $role (mode=readonly): $check_msg" >&2
  fi
done <<< "$VALIDATED_ROLES"

if [[ "$COUNT" -eq 0 ]]; then
  echo "FAIL  live-cli-smoke executed zero checks" >&2
  exit 2
fi

echo
echo "==> live-cli-smoke result: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
