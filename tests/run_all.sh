#!/usr/bin/env bash
# run_all.sh — Unified Test Runner for Claude Code Agent Fleet
# Default mode is deterministic checkout mode (tests repo hooks and fixture settings).
# Set FLEET_TEST_INSTALLED=1 to verify the live host installation (~/.claude/settings.json).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2
RUNNER_BASH="${BASH:-/bin/bash}"
export RUNNER_BASH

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
SKIPPED_SUITES=0
TOTAL_SKIPS=0

RUN_TMP="$(mktemp -d)" || { echo "FATAL: mktemp -d failed" >&2; exit 2; }
[[ -n "$RUN_TMP" && -d "$RUN_TMP" ]] || { echo "FATAL: invalid RUN_TMP" >&2; exit 2; }
cleanup_run() { rm -rf -- "$RUN_TMP"; }
trap cleanup_run EXIT
trap 'cleanup_run; exit 130' INT
trap 'cleanup_run; exit 143' TERM

run_suite() {
  local name="$1"
  shift
  TOTAL_SUITES=$((TOTAL_SUITES + 1))
  local suite_log="$RUN_TMP/suite-${TOTAL_SUITES}.log"
  local rc=0 tee_rc=0 grep_rc=0 suite_skips=0
  local ps=()
  echo ">>> [SUITE $TOTAL_SUITES] $name"
  "$@" 2>&1 | tee "$suite_log"
  ps=("${PIPESTATUS[@]}")
  rc="${ps[0]:-1}"
  tee_rc="${ps[1]:-1}"
  if [[ "$tee_rc" -ne 0 || ! -r "$suite_log" ]]; then
    FAILED_SUITES=$((FAILED_SUITES + 1))
    echo ">>> [FAIL] $name (tee_rc=$tee_rc log unreadable/write failed)" >&2
    echo "--------------------------------------------------------------------------------"
    return
  fi
  suite_skips="$(grep -c '^SKIP  ' "$suite_log")" || grep_rc=$?
  if [[ "$grep_rc" -gt 1 ]]; then
    FAILED_SUITES=$((FAILED_SUITES + 1))
    echo ">>> [FAIL] $name (skip scan grep failed rc=$grep_rc)" >&2
    echo "--------------------------------------------------------------------------------"
    return
  fi
  suite_skips="${suite_skips// /}"
  [[ -z "$suite_skips" ]] && suite_skips=0
  TOTAL_SKIPS=$((TOTAL_SKIPS + suite_skips))
  if [[ "$rc" -eq 0 ]]; then
    PASSED_SUITES=$((PASSED_SUITES + 1))
    if [[ "$suite_skips" -gt 0 ]]; then
      echo ">>> [PASS] $name (with $suite_skips SKIP)"
    else
      echo ">>> [PASS] $name"
    fi
  elif [[ "$rc" -eq 77 ]]; then
    SKIPPED_SUITES=$((SKIPPED_SUITES + 1))
    echo ">>> [SKIP] $name"
  else
    FAILED_SUITES=$((FAILED_SUITES + 1))
    echo ">>> [FAIL] $name (rc=$rc)" >&2
  fi
  echo "--------------------------------------------------------------------------------"
}

cd "$REPO_ROOT" || exit 2

SETTINGS_SET=0
RAW_SETTINGS=""
if [[ -n "${SETTINGS+x}" ]]; then
  SETTINGS_SET=1
  RAW_SETTINGS="$SETTINGS"
fi

if [[ "${FLEET_TEST_INSTALLED:-0}" == "1" ]]; then
  export HOOK_SRC="${HOME}/.claude/agents/hooks/restrict-bash-by-agent.sh"
  export BASH_HOOK_SRC="$HOOK_SRC"
  export HOOK_PATH="$HOOK_SRC"
  export WRITE_HOOK_SRC="${HOME}/.claude/agents/hooks/restrict-mutator-write.sh"
  export WRITE_HOOK_PATH="$WRITE_HOOK_SRC"
  if [[ "$SETTINGS_SET" -eq 1 ]]; then
    if [[ -z "$RAW_SETTINGS" ]]; then
      echo "FATAL: FLEET_TEST_INSTALLED=1 received empty SETTINGS override" >&2
      exit 1
    elif [[ -e "${HOME}/.claude/settings.json" ]]; then
      if ! [[ "$RAW_SETTINGS" -ef "${HOME}/.claude/settings.json" ]]; then
        echo "FATAL: FLEET_TEST_INSTALLED=1 requires live host ${HOME}/.claude/settings.json (refusing override $RAW_SETTINGS)" >&2
        exit 1
      fi
    elif [[ "$RAW_SETTINGS" != "${HOME}/.claude/settings.json" ]]; then
      echo "FATAL: FLEET_TEST_INSTALLED=1 requires live host ${HOME}/.claude/settings.json (refusing override $RAW_SETTINGS)" >&2
      exit 1
    fi
  fi
  if [[ ! -f "${HOME}/.claude/settings.json" ]]; then
    echo "FATAL: FLEET_TEST_INSTALLED=1 requires ${HOME}/.claude/settings.json" >&2
    exit 2
  fi
  export SETTINGS="${HOME}/.claude/settings.json"
else
  if [[ "$SETTINGS_SET" -eq 1 && -z "$RAW_SETTINGS" ]]; then
    echo "FATAL: explicit SETTINGS override is empty" >&2
    exit 1
  fi
  export HOOK_SRC="$REPO_ROOT/hooks/restrict-bash-by-agent.sh"
  export BASH_HOOK_SRC="$HOOK_SRC"
  export HOOK_PATH="$HOOK_SRC"
  export WRITE_HOOK_SRC="$REPO_ROOT/hooks/restrict-mutator-write.sh"
  export WRITE_HOOK_PATH="$WRITE_HOOK_SRC"
  export SETTINGS="$REPO_ROOT/tests/fixtures/settings.json"
fi

run_suite "Guardrails (Strict Mode)" "$RUNNER_BASH" tests/guardrails.sh --strict
run_suite "Bash Gate Tests (hooks.test.sh)" "$RUNNER_BASH" tests/hooks.test.sh
run_suite "Grok Hook Registration (grok-hooks-registration.test.sh)" "$RUNNER_BASH" tests/grok-hooks-registration.test.sh
run_suite "Hook Registration & E2E Tests (hook-e2e.test.sh)" "$RUNNER_BASH" tests/hook-e2e.test.sh
run_suite "P1 Bypass Probes (p1-bypass.test.sh)" "$RUNNER_BASH" tests/p1-bypass.test.sh
run_suite "P3 Lib Hardening Probes (p3-lib-hardening.test.sh)" "$RUNNER_BASH" tests/p3-lib-hardening.test.sh
run_suite "P3 Contract-Gate Meta Probes (p3-guardrails-quality.test.sh)" "$RUNNER_BASH" tests/p3-guardrails-quality.test.sh
run_suite "Gate Scope Probes (p3-gate-scope.test.sh)" "$RUNNER_BASH" tests/p3-gate-scope.test.sh
run_suite "CLI Dispatch Unit Tests (cli_dispatch_test.py)" python3 -I -B tests/cli_dispatch_test.py
run_suite "Agent CLI E2E Tests (agent-cli.test.sh)" "$RUNNER_BASH" tests/agent-cli.test.sh
run_suite "Scripts E2E Tests (scripts.test.sh)" "$RUNNER_BASH" tests/scripts.test.sh

echo
echo "================================================================================"
echo "TEST SUITE SUMMARY: $PASSED_SUITES/$TOTAL_SUITES passed, $FAILED_SUITES failed, $SKIPPED_SUITES suites skipped ($TOTAL_SKIPS individual check(s) skipped)"
echo "================================================================================"

if [[ "$FAILED_SUITES" -eq 0 ]]; then
  echo "✅ ALL TEST SUITES PASSED SUCCESSFULLY."
  exit 0
else
  echo "❌ TEST SUITE FAILURES DETECTED." >&2
  exit 1
fi
