#!/usr/bin/env bash
# agent-cli.sh — thin pinned external-CLI dispatcher wrapper (ADR 0008/0016/0018, F06/F15).
#
# All route lookup (config/cli-routes.tsv + cross-table check against config/agent-contract.tsv),
# prompt validation, APFS-safe binary resolution, per-attempt O_NOFOLLOW SHA-256 verification
# (tools/cli-sha256), access_mode-scoped flags, clean-tree fallback guards, and process-group
# supervision live in isolated `python3 -I -B hooks/lib/py/cli_dispatch.py`.
#
# Exit: 0 CLI ran · 2 bad invocation / untrusted binary / pin drift · 127 CLI missing
set -uo pipefail
unset CDPATH
trap 'exit 130' INT
trap 'exit 143' TERM

_src="${BASH_SOURCE[0]:-}"
if [[ -z "$_src" ]]; then
  echo "agent-cli: cannot locate wrapper script" >&2
  exit 2
fi
case "$_src" in
  */*) _dir="${_src%/*}"; [[ -z "$_dir" ]] && _dir="/" ;;
  *) _dir="." ;;
esac
SCRIPT_DIR="$(CDPATH='' cd -- "$_dir" 2>/dev/null && pwd -P)" || { echo "agent-cli: cannot resolve wrapper directory" >&2; exit 2; }
FLEET_ROOT="$(CDPATH='' cd -- "${SCRIPT_DIR}/.." 2>/dev/null && pwd -P)" || { echo "agent-cli: cannot resolve fleet root" >&2; exit 2; }
DISPATCH_PY="${FLEET_ROOT}/hooks/lib/py/cli_dispatch.py"

PY_BIN=""
for cand in /usr/local/bin/python3 /opt/homebrew/bin/python3 /usr/bin/python3; do
  if [[ -x "$cand" ]]; then
    PY_BIN="$cand"
    break
  fi
done
if [[ -z "$PY_BIN" ]]; then
  echo "agent-cli: trusted python3 is required (/usr/local/bin, /opt/homebrew/bin, or /usr/bin)" >&2
  exit 2
fi
if [[ ! -f "$DISPATCH_PY" ]]; then
  echo "agent-cli: required dispatcher helper missing: $DISPATCH_PY" >&2
  exit 2
fi

exec "$PY_BIN" -I -B "$DISPATCH_PY" "$FLEET_ROOT" "$@"
