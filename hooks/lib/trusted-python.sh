# shellcheck shell=bash
# trusted-python.sh — shared hardened system Python selector for fleet wrappers (#18, #36).
# Mirrors the trust policy in hooks/restrict-bash-by-agent.sh and hooks/restrict-mutator-write.sh:
# prefer OS-managed /usr/bin/python3 and require root ownership with no group/world write bits
# across every intermediate symlink hop, every ancestor directory up to '/', and the final
# resolved regular executable. Returns the verified resolved physical path.
# Compatible with macOS /bin/bash 3.2 (sourced by tools/agent-cli.sh and tools/pin-clis.sh).

_TP_STAT_BIN=""
for _tp_s in /usr/bin/stat /bin/stat; do
  if [[ -x "$_tp_s" ]]; then _TP_STAT_BIN="$_tp_s"; break; fi
done
_TP_READLINK_BIN=""
for _tp_r in /usr/bin/readlink /bin/readlink; do
  if [[ -x "$_tp_r" ]]; then _TP_READLINK_BIN="$_tp_r"; break; fi
done
_TP_STAT_STYLE=""
if [[ -n "$_TP_STAT_BIN" ]]; then
  if "$_TP_STAT_BIN" -c '%u %a' -- / >/dev/null 2>&1; then
    _TP_STAT_STYLE="gnu"
  elif "$_TP_STAT_BIN" -f '%u %Lp' -- / >/dev/null 2>&1; then
    _TP_STAT_STYLE="bsd"
  fi
fi

_tp_stat_uid_mode() {
  local p="$1"
  [[ -n "$_TP_STAT_BIN" && -n "$_TP_STAT_STYLE" ]] || return 1
  if [[ "$_TP_STAT_STYLE" == "gnu" ]]; then
    "$_TP_STAT_BIN" -c '%u %a' -- "$p" 2>/dev/null
  else
    "$_TP_STAT_BIN" -f '%u %Lp' -- "$p" 2>/dev/null
  fi
}

_tp_mode_root_locked() {
  local uid="$1" mode="$2"
  [[ "$uid" == "0" && "$mode" =~ ^[0-7]+$ ]] || return 1
  (( (8#$mode & 022) == 0 ))
}

_tp_norm_path() {
  local p="$1" part out="" old_ifs="$IFS"
  IFS=/
  set -f
  # shellcheck disable=SC2086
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

_tp_ancestors_trusted() {
  local anc="$1" info uid mode
  [[ -n "$anc" && "$anc" == /* ]] || return 1
  while :; do
    [[ -d "$anc" && ! -L "$anc" ]] || return 1
    info="$(_tp_stat_uid_mode "$anc")" || return 1
    uid="${info%% *}"; mode="${info#* }"
    _tp_mode_root_locked "$uid" "$mode" || return 1
    [[ "$anc" == "/" ]] && break
    anc="${anc%/*}"; [[ -z "$anc" ]] && anc="/"
  done
  return 0
}

_tp_resolve_trusted_python() {
  local cur="$1" hops=0 info uid mode target parent
  [[ -n "$cur" && "$cur" == /* && -n "$_TP_STAT_BIN" && -n "$_TP_STAT_STYLE" && -n "$_TP_READLINK_BIN" ]] || return 1
  cur="$(_tp_norm_path "$cur")"
  while [[ -L "$cur" ]]; do
    hops=$((hops + 1))
    [[ "$hops" -le 40 ]] || return 1
    info="$(_tp_stat_uid_mode "$cur")" || return 1
    uid="${info%% *}"
    [[ "$uid" == "0" ]] || return 1
    parent="${cur%/*}"; [[ -z "$parent" ]] && parent="/"
    _tp_ancestors_trusted "$parent" || return 1
    target="$("$_TP_READLINK_BIN" -- "$cur" 2>/dev/null)" || return 1
    [[ -n "$target" ]] || return 1
    if [[ "$target" == /* ]]; then
      cur="$(_tp_norm_path "$target")"
    else
      cur="$(_tp_norm_path "${parent}/${target}")"
    fi
  done
  [[ -f "$cur" && -x "$cur" && ! -L "$cur" ]] || return 1
  info="$(_tp_stat_uid_mode "$cur")" || return 1
  uid="${info%% *}"; mode="${info#* }"
  _tp_mode_root_locked "$uid" "$mode" || return 1
  parent="${cur%/*}"; [[ -z "$parent" ]] && parent="/"
  _tp_ancestors_trusted "$parent" || return 1
  printf '%s\n' "$cur"
  return 0
}

select_trusted_python() {
  local cand resolved
  for cand in /usr/bin/python3 /usr/local/bin/python3 /opt/homebrew/bin/python3; do
    if resolved="$(_tp_resolve_trusted_python "$cand")"; then
      printf '%s\n' "$resolved"
      return 0
    fi
  done
  return 1
}
