#!/bin/bash -p
# restrict-mutator-write.sh — thin PreToolUse Write|Edit self-protection gate shell
# (C01/C02/F02/F08/F09/F10/F12/F23/F24/F25).
# Delegates all parsing, path/inode/hardlink enforcement, and protected audit logging
# to isolated `python3 -I -B -S hooks/lib/py/write_gate.py`.
# Fails closed whenever python3 or write_gate.py is unavailable (no permissive jq fallback).
# Invocation contract: execute directly (as registered) or via `/bin/bash -p`.
# Plain `bash <script>` ignores the `-p` shebang and cannot resist inherited SHELLOPTS/BASH_ENV.
#
# Exit: 0 allow · 2 BLOCK (stderr + JSON to host)
set -uo pipefail
unset CDPATH BASH_ENV ENV GLOBIGNORE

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
  local reason="$1" esc
  echo "$reason" >&2
  esc="${reason//\\/\\\\}"
  esc="${esc//\"/\\\"}"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$esc"
  _GATE_DECIDED=1
  exit 2
}

_src="${BASH_SOURCE[0]:-}"
[[ -n "$_src" ]] || deny_plain "[write-hook] BLOCKED: cannot locate hook script (rule:internal-error)."
case "$_src" in
  */*) _dir="${_src%/*}"; [[ -z "$_dir" ]] && _dir="/" ;;
  *) _dir="." ;;
esac
HOOKS_DIR="$(CDPATH='' cd -- "$_dir" 2>/dev/null && pwd -P)" || deny_plain "[write-hook] BLOCKED: cannot resolve hook directory (rule:internal-error)."
FLEET_ROOT="$(CDPATH='' cd -- "${HOOKS_DIR}/.." 2>/dev/null && pwd -P)" || deny_plain "[write-hook] BLOCKED: cannot resolve fleet root (rule:internal-error)."
[[ -n "$HOOKS_DIR" && "$HOOKS_DIR" == /* && -n "$FLEET_ROOT" && "$FLEET_ROOT" == /* ]] \
  || deny_plain "[write-hook] BLOCKED: invalid hook root (rule:internal-error)."
GATE_PY="${HOOKS_DIR}/lib/py/write_gate.py"

# Trusted system-path policy (R2-B1-F08): prefer OS-managed /usr/bin/python3 and
# require root ownership with no group/world write bits across the symlink chain,
# resolved regular executable, and every ancestor directory up to '/'.
_STAT_BIN=""
for _s in /usr/bin/stat /bin/stat; do
  if [[ -x "$_s" ]]; then _STAT_BIN="$_s"; break; fi
done
_READLINK_BIN=""
for _r in /usr/bin/readlink /bin/readlink; do
  if [[ -x "$_r" ]]; then _READLINK_BIN="$_r"; break; fi
done
_STAT_STYLE=""
if [[ -n "$_STAT_BIN" ]]; then
  if "$_STAT_BIN" -c '%u %a' -- / >/dev/null 2>&1; then
    _STAT_STYLE="gnu"
  elif "$_STAT_BIN" -f '%u %Lp' -- / >/dev/null 2>&1; then
    _STAT_STYLE="bsd"
  fi
fi

_stat_uid_mode() {
  local p="$1"
  [[ -n "$_STAT_BIN" && -n "$_STAT_STYLE" ]] || return 1
  if [[ "$_STAT_STYLE" == "gnu" ]]; then
    "$_STAT_BIN" -c '%u %a' -- "$p" 2>/dev/null
  else
    "$_STAT_BIN" -f '%u %Lp' -- "$p" 2>/dev/null
  fi
}

_mode_root_locked() {
  local uid="$1" mode="$2"
  [[ "$uid" == "0" && "$mode" =~ ^[0-7]+$ ]] || return 1
  (( (8#$mode & 022) == 0 ))
}

_norm_path() {
  local p="$1" part out="" old_ifs="$IFS"
  IFS=/
  set -f
  for part in $p; do
    case "$part" in
      ""|".") ;;
      "..")
        if [[ -n "$out" ]]; then
          out="${out%/*}"
        fi
        ;;
      *) out="${out}/${part}" ;;
    esac
  done
  set +f
  IFS="$old_ifs"
  [[ -z "$out" ]] && out="/"
  printf '%s' "$out"
}

_is_trusted_python() {
  local cur="$1" hops=0 info uid mode target parent anc
  [[ -n "$cur" && "$cur" == /* && -n "$_STAT_BIN" && -n "$_STAT_STYLE" && -n "$_READLINK_BIN" ]] || return 1
  while [[ -L "$cur" ]]; do
    hops=$((hops + 1))
    [[ "$hops" -le 40 ]] || return 1
    info="$(_stat_uid_mode "$cur")" || return 1
    uid="${info%% *}"
    [[ "$uid" == "0" ]] || return 1
    parent="${cur%/*}"; [[ -z "$parent" ]] && parent="/"
    [[ -d "$parent" && ! -L "$parent" ]] || return 1
    info="$(_stat_uid_mode "$parent")" || return 1
    uid="${info%% *}"; mode="${info#* }"
    _mode_root_locked "$uid" "$mode" || return 1
    target="$("$_READLINK_BIN" -- "$cur" 2>/dev/null)" || return 1
    [[ -n "$target" ]] || return 1
    if [[ "$target" == /* ]]; then
      cur="$(_norm_path "$target")"
    else
      cur="$(_norm_path "${parent}/${target}")"
    fi
  done
  [[ -f "$cur" && -x "$cur" && ! -L "$cur" ]] || return 1
  info="$(_stat_uid_mode "$cur")" || return 1
  uid="${info%% *}"; mode="${info#* }"
  _mode_root_locked "$uid" "$mode" || return 1
  anc="${cur%/*}"; [[ -z "$anc" ]] && anc="/"
  while :; do
    [[ -d "$anc" && ! -L "$anc" ]] || return 1
    info="$(_stat_uid_mode "$anc")" || return 1
    uid="${info%% *}"; mode="${info#* }"
    _mode_root_locked "$uid" "$mode" || return 1
    [[ "$anc" == "/" ]] && break
    anc="${anc%/*}"; [[ -z "$anc" ]] && anc="/"
  done
  return 0
}

PY_BIN=""
for cand in /usr/bin/python3 /usr/local/bin/python3 /opt/homebrew/bin/python3; do
  if _is_trusted_python "$cand"; then
    PY_BIN="$cand"
    break
  fi
done
if [[ -z "$PY_BIN" || ! -f "$GATE_PY" ]]; then
  deny_plain "[write-hook] BLOCKED: required trusted python3 or write_gate.py missing (rule:lib)."
fi

rc=0
"$PY_BIN" -I -B -S "$GATE_PY" "$FLEET_ROOT" || rc=$?
if [[ "$rc" -eq 10 ]]; then
  _GATE_DECIDED=1
  exit 0
fi
if [[ "$rc" -eq 2 ]]; then
  _GATE_DECIDED=1
  exit 2
fi
deny_plain "[write-hook] BLOCKED: write gate exited unexpectedly (rc=$rc) (rule:internal-error)."
