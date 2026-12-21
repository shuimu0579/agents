#!/usr/bin/env bash
# pin-clis.sh — refresh or verify tools/cli-sha256 (ADR 0008, F14).
#
# Resolves and hashes each vendor CLI from a single O_NOFOLLOW descriptor inside
# `cli_dispatch.py --hash-pin` (eliminating two-process resolution-to-open TOCTOU).
# Main-session-only — the fleet Bash gate admits agents only to tools/agent-cli.sh.
#
# usage:
#   bash tools/pin-clis.sh           # rewrite the pin from the installed CLIs
#   bash tools/pin-clis.sh --check   # exit 1 if the pin is stale, write nothing
set -uo pipefail
unset CDPATH

_src="${BASH_SOURCE[0]:-}"
[[ -n "$_src" ]] || { echo "pin-clis: cannot locate script" >&2; exit 2; }
case "$_src" in
  */*) _dir="${_src%/*}"; [[ -z "$_dir" ]] && _dir="/" ;;
  *) _dir="." ;;
esac
SCRIPT_DIR="$(CDPATH='' cd -- "$_dir" 2>/dev/null && pwd -P)" || { echo "pin-clis: cannot resolve script directory" >&2; exit 2; }
FLEET_ROOT="$(CDPATH='' cd -- "${SCRIPT_DIR}/.." 2>/dev/null && pwd -P)" || { echo "pin-clis: cannot resolve fleet root" >&2; exit 2; }
RESOLVE_HELPER="${FLEET_ROOT}/hooks/lib/py/cli_dispatch.py"
PIN="${SCRIPT_DIR}/cli-sha256"

if [[ "$#" -gt 1 ]]; then
  echo "usage: pin-clis.sh [--check]" >&2
  exit 2
fi
mode="${1:-}"
case "$mode" in
  ""|--check) ;;
  *) echo "usage: pin-clis.sh [--check]" >&2; exit 2 ;;
esac

PY_BIN=""
for cand in /usr/local/bin/python3 /opt/homebrew/bin/python3 /usr/bin/python3; do
  if [[ -x "$cand" ]]; then
    PY_BIN="$cand"
    break
  fi
done
if [[ -z "$PY_BIN" ]]; then
  echo "pin-clis: trusted python3 is required (/usr/local/bin, /opt/homebrew/bin, or /usr/bin)" >&2
  exit 2
fi
if [[ ! -f "$RESOLVE_HELPER" ]]; then
  echo "pin-clis: resolver helper missing: $RESOLVE_HELPER" >&2
  exit 2
fi

tmp=""
cleanup() { [[ -n "${tmp:-}" ]] && rm -f -- "$tmp"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

if [[ "$mode" == "--check" ]]; then
  tmp="$(mktemp "${TMPDIR:-/tmp}/cli-sha256.XXXXXX")" || exit 2
else
  tmp="$(mktemp "${SCRIPT_DIR}/.cli-sha256.XXXXXX")" || exit 2
  chmod 644 "$tmp" || exit 2
fi

: > "$tmp" || exit 2
for backend in agy codex grok; do
  hrc=0
  row="$("$PY_BIN" -I -B "$RESOLVE_HELPER" --hash-pin "$FLEET_ROOT" "$backend")" || hrc=$?
  if [[ "$hrc" -eq 127 ]]; then
    echo "pin-clis: $backend not found on PATH" >&2
    exit 127
  elif [[ "$hrc" -ne 0 || -z "$row" ]]; then
    echo "pin-clis: refusing untrusted or unhashable executable for $backend" >&2
    exit 2
  fi
  if [[ ! "$row" =~ ^${backend}\ [0-9a-f]{64}$ ]]; then
    echo "pin-clis: invalid pin output for $backend" >&2
    exit 2
  fi
  printf '%s\n' "$row" >> "$tmp" || exit 2
done

# Sanity check exact output shape before comparing or atomically replacing $PIN.
line_count=0
valid_lines=0
while IFS= read -r pin_line || [[ -n "$pin_line" ]]; do
  line_count=$((line_count + 1))
  if [[ "$pin_line" =~ ^(agy|codex|grok)\ [0-9a-f]{64}$ ]]; then
    valid_lines=$((valid_lines + 1))
  fi
done < "$tmp"
if [[ "$line_count" -ne 3 || "$valid_lines" -ne 3 ]]; then
  echo "pin-clis: generated pin file failed validation (lines=$line_count, valid=$valid_lines)" >&2
  exit 2
fi

if [[ "$mode" == "--check" ]]; then
  if [[ ! -f "$PIN" ]]; then
    echo "pin-clis: pin file missing: $PIN" >&2
    exit 1
  fi
  if ! diff -q "$PIN" "$tmp" >/dev/null 2>&1; then
    echo "pin-clis: pin is stale — installed CLIs no longer match ${PIN}" >&2
    diff -u "$PIN" "$tmp" >&2 || true
    exit 1
  fi
  echo "pin-clis: ${PIN} matches the installed CLIs"
  exit 0
fi

mv -f -- "$tmp" "$PIN" || exit 2
tmp=""
echo "pin-clis: wrote ${PIN}"
cat "$PIN"
