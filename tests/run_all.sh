#!/usr/bin/env bash
# run_all.sh — Unified Test Runner for Claude Code Agent Fleet
# Default mode is deterministic checkout mode (tests repo hooks and fixture settings).
# Set FLEET_TEST_INSTALLED=1 to verify the live host installation (~/.claude/settings.json).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2

echo "================================================================================"
echo "          CLAUDE CODE AGENT FLEET — UNIFIED TEST SUITE RUNNER"
echo "================================================================================"
echo "Working directory: $REPO_ROOT"
if [[ "${FLEET_TEST_INSTALLED:-0}" == "1" ]]; then
  echo "Mode: installed-registration (FLEET_TEST_INSTALLED=1)"
else
  echo "Mode: deterministic checkout"
fi
echo

TOTAL_SUITES=0
PASSED_SUITES=0
FAILED_SUITES=0

run_suite() {
  local name="$1"
  shift
  TOTAL_SUITES=$((TOTAL_SUITES + 1))
  echo ">>> [SUITE $TOTAL_SUITES] $name"
  if "$@"; then
    PASSED_SUITES=$((PASSED_SUITES + 1))
    echo ">>> [PASS] $name"
  else
    FAILED_SUITES=$((FAILED_SUITES + 1))
    echo ">>> [FAIL] $name" >&2
  fi
  echo "--------------------------------------------------------------------------------"
}

cd "$REPO_ROOT" || exit 2

if [[ "${FLEET_TEST_INSTALLED:-0}" == "1" ]]; then
  export HOOK_SRC="${HOME}/.claude/agents/hooks/restrict-bash-by-agent.sh"
  export BASH_HOOK_SRC="$HOOK_SRC"
  export HOOK_PATH="$HOOK_SRC"
  export WRITE_HOOK_SRC="${HOME}/.claude/agents/hooks/restrict-mutator-write.sh"
  export WRITE_HOOK_PATH="$WRITE_HOOK_SRC"
  if [[ ! -f "${HOME}/.claude/settings.json" ]]; then
    echo "FATAL: FLEET_TEST_INSTALLED=1 requires ${HOME}/.claude/settings.json" >&2
    exit 2
  fi
  export SETTINGS="${HOME}/.claude/settings.json"
else
  export HOOK_SRC="$REPO_ROOT/hooks/restrict-bash-by-agent.sh"
  export BASH_HOOK_SRC="$HOOK_SRC"
  export HOOK_PATH="$HOOK_SRC"
  export WRITE_HOOK_SRC="$REPO_ROOT/hooks/restrict-mutator-write.sh"
  export WRITE_HOOK_PATH="$WRITE_HOOK_SRC"
  export SETTINGS="$REPO_ROOT/tests/fixtures/settings.json"
fi

run_suite "Guardrails (Strict Mode)" bash tests/guardrails.sh --strict
run_suite "Bash Gate Tests (hooks.test.sh)" bash tests/hooks.test.sh
run_suite "Grok Hook Registration (grok-hooks-registration.test.sh)" bash tests/grok-hooks-registration.test.sh
run_suite "Hook Registration & E2E Tests (hook-e2e.test.sh)" bash tests/hook-e2e.test.sh
run_suite "P1 Bypass Probes (p1-bypass.test.sh)" bash tests/p1-bypass.test.sh
run_suite "P3 Lib Hardening Probes (p3-lib-hardening.test.sh)" bash tests/p3-lib-hardening.test.sh
run_suite "P3 Contract-Gate Meta Probes (p3-guardrails-quality.test.sh)" bash tests/p3-guardrails-quality.test.sh
run_suite "Gate Scope Probes (p3-gate-scope.test.sh)" bash tests/p3-gate-scope.test.sh

echo
echo "================================================================================"
echo "TEST SUITE SUMMARY: $PASSED_SUITES/$TOTAL_SUITES passed, $FAILED_SUITES failed"
echo "================================================================================"

if [[ "$FAILED_SUITES" -eq 0 ]]; then
  echo "✅ ALL TEST SUITES PASSED SUCCESSFULLY."
  exit 0
else
  echo "❌ TEST SUITE FAILURES DETECTED." >&2
  exit 1
fi
