#!/usr/bin/env bash
#
# p3-gate-scope.test.sh — the Bash gate governs THIS fleet, not every agent on the
# machine (ADR 0005). Single-execution probes asserting exact rc, rule, and audit
# abstention records.
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2
HOOK="$REPO_ROOT/hooks/restrict-bash-by-agent.sh"
LIVE_CONTRACT="$REPO_ROOT/config/agent-contract.tsv"
LIVE_ROUTES="$REPO_ROOT/config/cli-routes.tsv"
TEST_BASH="${RUNNER_BASH:-${BASH:-/bin/bash}}"

command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required" >&2; exit 2; }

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
FAKE_CLAUDE="$TMPD/claude-home"
mkdir -p "$FAKE_CLAUDE" || exit 2
AUDIT_LOG="$FAKE_CLAUDE/hooks/audit/gate.log"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL  $1"; }

# Single-execution probe storing results in globals LAST_RC and LAST_ERR.
LAST_RC=0
LAST_ERR=""
run_probe() {
  local agent="$1" hook_path="$2" dir="$3" cmd="$4" sid="${5:-scope-probe}"
  local payload
  payload=$(jq -nc --arg a "$agent" --arg c "$cmd" --arg s "$sid" \
    '{session_id:$s, agent_type:$a, tool_input:{command:$c}}')
  LAST_RC=0
  LAST_ERR="$(cd "$dir" && printf '%s' "$payload" | env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" \
      CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" "$TEST_BASH" "$hook_path" 2>&1 >/dev/null)" || LAST_RC=$?
}

make_damaged_fleet() {
  local dst="$1" contract_src="${2:-}"
  mkdir -p "$dst/hooks" "$dst/config" || exit 2
  cp "$HOOK" "$dst/hooks/restrict-bash-by-agent.sh" && chmod +x "$dst/hooks/restrict-bash-by-agent.sh" || exit 2
  cp -R "$REPO_ROOT/hooks/lib" "$dst/hooks/lib" || exit 2
  cp "$LIVE_ROUTES" "$dst/config/cli-routes.tsv" || exit 2
  local md
  for md in "$REPO_ROOT"/*.md; do
    if [[ -f "$md" ]]; then cp "$md" "$dst/" || exit 2; fi
  done
  if [[ -n "$contract_src" ]]; then
    cp "$contract_src" "$dst/config/agent-contract.tsv" || exit 2
  fi
}

echo "==> gate scope probes (ADR 0005)"

OUTSIDE="$TMPD/unrelated-repo"; mkdir -p "$OUTSIDE" || exit 2

# --- review roles with a CLI route: no general shell, everywhere (ADR 0008) --------
for a in mark octavion atia; do
  run_probe "$a" "$HOOK" "$REPO_ROOT" "git status --porcelain"
  rc_in="$LAST_RC"; err_in="$LAST_ERR"
  run_probe "$a" "$HOOK" "$OUTSIDE" "git status --porcelain"
  rc_out="$LAST_RC"; err_out="$LAST_ERR"
  if [[ "$rc_in" -eq 2 && "$rc_out" -eq 2 && "$err_in" == *'(rule:allowlist)'* && "$err_out" == *'(rule:allowlist)'* ]]; then
    ok "fleet: $a (review_cli) generic command denied inside and outside the repo"
  else
    bad "fleet: $a not denied everywhere (inside=$rc_in outside=$rc_out)"
  fi
done

for a in mark octavion atia; do
  run_probe "$a" "$HOOK" "$REPO_ROOT" "bash $REPO_ROOT/tools/agent-cli.sh $a hello"
  [[ "$LAST_RC" -eq 0 ]] && ok "fleet: $a (review_cli) pinned CLI wrapper allowed" \
                         || bad "fleet: $a pinned CLI wrapper denied (exit=$LAST_RC)"
  run_probe "$a" "$HOOK" "$REPO_ROOT" "bash $REPO_ROOT/tools/agent-cli.sh nobody hello"
  [[ "$LAST_RC" -eq 2 && "$LAST_ERR" == *'(rule:allowlist)'* ]] && ok "fleet: $a (review_cli) unmapped role denied" \
                         || bad "fleet: $a unmapped role (exit=$LAST_RC)"
  run_probe "$a" "$HOOK" "$REPO_ROOT" "bash $REPO_ROOT/tools/agent-cli.sh $a --help"
  [[ "$LAST_RC" -eq 2 && "$LAST_ERR" == *'(rule:allowlist)'* ]] && ok "fleet: $a (review_cli) option-looking prompt denied" \
                         || bad "fleet: $a option-looking prompt (exit=$LAST_RC)"
  run_probe "$a" "$HOOK" "$REPO_ROOT" "bash $REPO_ROOT/tools/agent-cli.sh $a help"
  [[ "$LAST_RC" -eq 0 ]] && ok "fleet: $a (review_cli) subcommand-looking prompt allowed" \
                         || bad "fleet: $a subcommand-looking prompt denied (exit=$LAST_RC)"
  run_probe "$a" "$HOOK" "$REPO_ROOT" "bash $REPO_ROOT/tools/agent-cli.sh $a /model"
  [[ "$LAST_RC" -eq 2 && "$LAST_ERR" == *'(rule:allowlist)'* ]] && ok "fleet: $a (review_cli) slash-command prompt denied" \
                         || bad "fleet: $a slash-command prompt (exit=$LAST_RC)"
done
run_probe mark "$HOOK" "$REPO_ROOT" "bash $REPO_ROOT/tools/agent-cli.sh atia hello"
[[ "$LAST_RC" -eq 2 && "$LAST_ERR" == *'(rule:allowlist)'* ]] && ok "fleet: mark cross-role atia route denied" \
                       || bad "fleet: mark cross-role atia route (exit=$LAST_RC)"
run_probe vorenus "$HOOK" "$REPO_ROOT" "bash $REPO_ROOT/tools/agent-cli.sh mark hello"
[[ "$LAST_RC" -eq 2 && "$LAST_ERR" == *'(rule:allowlist)'* ]] && ok "fleet: vorenus cross-role mark route denied" \
                       || bad "fleet: vorenus cross-role mark route (exit=$LAST_RC)"

# --- executor roles are governed inside and outside the repo -----------------------
for a in posca vorenus anthory; do
  run_probe "$a" "$HOOK" "$REPO_ROOT" "cp x hooks/y"
  rc_in="$LAST_RC"; err_in="$LAST_ERR"
  run_probe "$a" "$HOOK" "$OUTSIDE" "cp x hooks/y"
  rc_out="$LAST_RC"; err_out="$LAST_ERR"
  if [[ "$rc_in" -eq 2 && "$rc_out" -eq 2 && "$err_in" == *'(rule:allowlist)'* && "$err_out" == *'(rule:allowlist)'* ]]; then
    ok "executor: $a write command denied by rule:allowlist inside and outside"
  else
    bad "executor: $a not governed by allowlist (inside=$rc_in outside=$rc_out)"
  fi
done
for d in "$REPO_ROOT" "$OUTSIDE"; do
  run_probe anthory "$HOOK" "$d" "git push origin main"
  [[ "$LAST_RC" -eq 0 ]] && ok "orchestrator: git push allowed in $d" \
                         || bad "orchestrator git push denied in $d (exit=$LAST_RC)"
done

# --- genuinely external identities & retired pullo emit out-of-scope abstain -------
# Use `cp x hooks/y` (denied to fleet executors) AND verify audit decision=abstain.
for a in code-review general-purpose Explore statusline-setup tdd-guardian:tdd-reviewer a-brand-new-agent pullo; do
  before_lines=0
  [[ -f "$AUDIT_LOG" ]] && before_lines="$(wc -l < "$AUDIT_LOG" | tr -d ' ')"
  run_probe "$a" "$HOOK" "$REPO_ROOT" "cp x hooks/y" "abstain-$a"
  after_lines=0
  [[ -f "$AUDIT_LOG" ]] && after_lines="$(wc -l < "$AUDIT_LOG" | tr -d ' ')"
  last_log=""
  [[ -f "$AUDIT_LOG" ]] && last_log="$(tail -n 1 "$AUDIT_LOG")"
  if [[ "$LAST_RC" -eq 0 && "$after_lines" -gt "$before_lines" \
        && "$last_log" == *"agent_type=$a rule=out-of-scope decision=abstain"* ]]; then
    ok "external: $a abstains with audit decision=abstain"
  else
    bad "external: $a (exit=$LAST_RC lines=$before_lines->$after_lines log='$last_log')"
  fi
done

# --- contract damage probes use vorenus + git status (allowed when healthy!) -------
run_probe vorenus "$HOOK" "$REPO_ROOT" "git status"
if [[ "$LAST_RC" -eq 0 ]]; then
  ok "contract control: intact contract allows vorenus git status"
else
  bad "contract control failed (exit=$LAST_RC)"
fi

DAMAGED="$TMPD/row-deleted.tsv"
grep -v '^vorenus|' "$LIVE_CONTRACT" > "$DAMAGED" || exit 2
make_damaged_fleet "$TMPD/fleet-row-deleted" "$DAMAGED"
run_probe vorenus "$TMPD/fleet-row-deleted/hooks/restrict-bash-by-agent.sh" "$REPO_ROOT" "git status"
[[ "$LAST_RC" -eq 2 && "$LAST_ERR" == *'(rule:contract-incomplete)'* ]] \
  && ok "contract damage: deleted vorenus row fails with rule:contract-incomplete" \
  || bad "contract damage deleted row (exit=$LAST_RC err='$LAST_ERR')"

EMPTYPOL="$TMPD/empty-policy.tsv"
sed 's/^vorenus|\(.*\)|executor$/vorenus|\1|/' "$LIVE_CONTRACT" > "$EMPTYPOL" || exit 2
make_damaged_fleet "$TMPD/fleet-empty-policy" "$EMPTYPOL"
run_probe vorenus "$TMPD/fleet-empty-policy/hooks/restrict-bash-by-agent.sh" "$REPO_ROOT" "git status"
[[ "$LAST_RC" -eq 2 && "$LAST_ERR" == *'(rule:contract-incomplete)'* ]] \
  && ok "contract damage: empty policy field fails with rule:contract-incomplete" \
  || bad "contract damage empty policy (exit=$LAST_RC err='$LAST_ERR')"

: > "$TMPD/empty.tsv"
make_damaged_fleet "$TMPD/fleet-empty" "$TMPD/empty.tsv"
run_probe vorenus "$TMPD/fleet-empty/hooks/restrict-bash-by-agent.sh" "$REPO_ROOT" "git status"
[[ "$LAST_RC" -eq 2 && "$LAST_ERR" == *'(rule:contract-unusable)'* ]] \
  && ok "contract damage: empty contract denies fleet agent (rule:contract-unusable)" \
  || bad "contract damage empty fleet (exit=$LAST_RC err='$LAST_ERR')"
run_probe code-review "$TMPD/fleet-empty/hooks/restrict-bash-by-agent.sh" "$REPO_ROOT" "git status"
[[ "$LAST_RC" -eq 2 && "$LAST_ERR" == *'(rule:contract-unusable)'* ]] \
  && ok "contract damage: empty contract denies external agent (rule:contract-unusable)" \
  || bad "contract damage empty external (exit=$LAST_RC err='$LAST_ERR')"

make_damaged_fleet "$TMPD/fleet-missing"
run_probe vorenus "$TMPD/fleet-missing/hooks/restrict-bash-by-agent.sh" "$REPO_ROOT" "git status"
[[ "$LAST_RC" -eq 2 && "$LAST_ERR" == *'(rule:contract)'* ]] \
  && ok "contract damage: missing contract denies (rule:contract)" \
  || bad "contract damage missing (exit=$LAST_RC err='$LAST_ERR')"

# --- main session pass-through -----------------------------------------------------
main_rc=0
printf '%s' '{"tool_input":{"command":"git status"}}' | \
  env -i PATH="$PATH" HOME="$TMPD" TMPDIR="$TMPD" CLAUDE_CONFIG_DIR="$FAKE_CLAUDE" \
  "$TEST_BASH" "$HOOK" >/dev/null 2>&1 || main_rc=$?
[[ "$main_rc" -eq 0 ]] && ok "main session (no agent_type) passes through" \
                       || bad "main session constrained (exit=$main_rc)"

echo
echo "==> result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
