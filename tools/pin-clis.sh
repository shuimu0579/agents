#!/usr/bin/env bash
# pin-clis.sh — refresh or verify tools/cli-sha256 (ADR 0008, F14).
#
# Thin wrapper over `cli_dispatch.py --pin-clis` using the shared hardened Python
# bootstrap (hooks/lib/trusted-python.sh). Resolves and validates each vendor CLI's
# ancestry before opening one O_RDONLY|O_NOFOLLOW|O_NONBLOCK descriptor, checking
# fstat, and hashing bytes from that descriptor. Updates run under a directory flock
# on tools/ with atomic os.replace and post-publish verification.
# Main-session-only — the fleet Bash gate admits agents only to tools/agent-cli.sh.
#
# usage:
#   bash tools/pin-clis.sh                                   # rewrite all pins from installed CLIs
#   bash tools/pin-clis.sh --force-replace                   # recover from an invalid/untrusted manifest
#   bash tools/pin-clis.sh --backend NAME [--backend NAME]...  # selectively refresh named backend(s)
#                                                            # e.g. --backend agy --backend codex
#   bash tools/pin-clis.sh --check                           # exit 0 ok, 1 missing/stale,
#                                                            # 2 invalid/untrusted/error, 127 CLI missing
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
TRUSTED_PY_LIB="${FLEET_ROOT}/hooks/lib/trusted-python.sh"
RESOLVE_HELPER="${FLEET_ROOT}/hooks/lib/py/cli_dispatch.py"

if [[ ! -f "$TRUSTED_PY_LIB" || -L "$TRUSTED_PY_LIB" ]]; then
  echo "pin-clis: required trusted python bootstrap missing or symlinked: $TRUSTED_PY_LIB" >&2
  exit 2
fi
# shellcheck disable=SC1090
. "$TRUSTED_PY_LIB"
PY_BIN=""
PY_BIN="$(select_trusted_python)" || {
  echo "pin-clis: trusted python3 is required (/usr/bin, /usr/local/bin, or /opt/homebrew/bin; root-owned, non-group/world-writable)" >&2
  exit 2
}
if [[ ! -f "$RESOLVE_HELPER" ]]; then
  echo "pin-clis: resolver helper missing: $RESOLVE_HELPER" >&2
  exit 2
fi

exec "$PY_BIN" -I -B "$RESOLVE_HELPER" --pin-clis "$FLEET_ROOT" "$@"
