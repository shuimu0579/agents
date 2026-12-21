#!/usr/bin/env bash
# restrict-mutator-write.sh — thin PreToolUse Write|Edit self-protection gate shell
# (C01/C02/F02/F08/F09/F10/F12/F23/F24/F25).
# Delegates all parsing, path/inode/hardlink enforcement, and protected audit logging
# to isolated `python3 -I -B hooks/lib/py/write_gate.py`.
# Fails closed whenever python3 or write_gate.py is unavailable (no permissive jq fallback).
#
# Exit: 0 allow · 2 BLOCK (stderr + JSON to host)
set -uo pipefail
unset CDPATH

_GATE_DECIDED=0
_fail_closed_trap() {
  local rc=$?
  if [[ "$_GATE_DECIDED" -ne 1 && "$rc" -ne 2 ]]; then
    echo "[write-hook] BLOCKED: unexpected hook failure (rc=$rc) (rule:internal-error)." >&2
    exit 2
  fi
}
trap _fail_closed_trap EXIT

deny_plain() {
  local reason="$1"
  echo "$reason" >&2
  if command -v jq >/dev/null 2>&1; then
    jq -nc --arg reason "$reason" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$reason}}' \
      2>/dev/null || true
  fi
  _GATE_DECIDED=1
  exit 2
}

_src="${BASH_SOURCE[0]:-}"
[[ -n "$_src" ]] || deny_plain "[write-hook] BLOCKED: cannot locate hook script (rule:internal-error)."
_dir="$(dirname -- "$_src")" || deny_plain "[write-hook] BLOCKED: cannot resolve hook directory (rule:internal-error)."
HOOKS_DIR="$(CDPATH='' cd -- "$_dir" 2>/dev/null && pwd -P)" || deny_plain "[write-hook] BLOCKED: cannot resolve hook directory (rule:internal-error)."
FLEET_ROOT="$(CDPATH='' cd -- "${HOOKS_DIR}/.." 2>/dev/null && pwd -P)" || deny_plain "[write-hook] BLOCKED: cannot resolve fleet root (rule:internal-error)."
[[ -n "$HOOKS_DIR" && "$HOOKS_DIR" == /* && -n "$FLEET_ROOT" && "$FLEET_ROOT" == /* ]] \
  || deny_plain "[write-hook] BLOCKED: invalid hook root (rule:internal-error)."
GATE_PY="${HOOKS_DIR}/lib/py/write_gate.py"

if ! command -v python3 >/dev/null 2>&1 || [[ ! -f "$GATE_PY" ]]; then
  deny_plain "[write-hook] BLOCKED: required interpreter or write_gate.py missing (rule:lib)."
fi

rc=0
python3 -I -B "$GATE_PY" "$FLEET_ROOT" || rc=$?
if [[ "$rc" -eq 10 ]]; then
  _GATE_DECIDED=1
  exit 0
fi
if [[ "$rc" -eq 2 ]]; then
  _GATE_DECIDED=1
  exit 2
fi
deny_plain "[write-hook] BLOCKED: write gate exited unexpectedly (rc=$rc) (rule:internal-error)."
