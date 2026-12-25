---
status: accepted
date: 2026-12-21
supersedes: 0017 (review_cli roles mark, octavion, atia only)
---

# Role-scoped read-only sandboxes for review_cli external CLI routes

## Context and Problem Statement

ADR 0017 granted full host access uniformly across all external CLI routes. The
2026-12-21 Grill review (`F06`) surfaced a trust-boundary contradiction: `mark`,
`octavion`, and `atia` are `review_cli` roles forbidden from `Write`/`Edit` and general
`Bash` by Claude/Grok PreToolUse hooks, yet their ADR 0016 external CLI turns ran
outside those hooks with unrestricted host permissions (`--dangerously-skip-permissions`,
`--dangerously-bypass-approvals-and-sandbox`,
`--always-approve --permission-mode bypassPermissions`). Prompt injection embedded in
reviewed code, diffs, or web content could therefore modify hooks or host settings.

The number `0022` preserves the identifier assigned during the 2026-12-21 Grill review
(`F06`) and already cited by `docs/fleet-handbook.md`, role definitions, and tests (`0020`–`0021`
remain unallocated).

Should `review_cli` roles retain ADR 0017 full host access, or be scoped to backend
read-only sandboxes while write roles keep full access?

## Decision Drivers

* `review_cli` roles only analyze untrusted inputs and return reports; they never need
  filesystem writes or arbitrary shell execution.
* Write roles (`posca`, `vorenus`, `anthory`) still rely on ADR 0017 full host access
  for editing and running project toolchains.
* Permission tiering must be enforced mechanically in the dispatcher and cross-checked
  against `config/agent-contract.tsv`, not left to prompt instructions.

## Considered Options

* **Keep ADR 0017 full-host access for all roles.** Rejected: leaves untrusted review
  turns able to rewrite host settings and fleet hooks outside PreToolUse enforcement.
* **Revert all roles to ADR 0010 workspace-write sandboxes.** Rejected: re-imposes the
  toolchain and filesystem limits SUIMU explicitly removed for write roles in ADR 0017.
* **Scope external CLI flags by `access_mode` in `config/cli-routes.tsv`: enforce
  `readonly` sandboxes for `review_cli` roles (`mark`, `octavion`, `atia`) and keep
  `full` for write roles (`posca`, `vorenus`, `anthory`).** Chosen (approved by SUIMU
  on 2026-12-21).

## Decision Outcome

Chosen option: **"Role-scoped `access_mode` (`readonly` for `review_cli`, `full` for
write roles)"**, implemented in `eeeeb3b` (`config/cli-routes.tsv`,
`hooks/lib/py/policy.py`, `hooks/lib/py/cli_dispatch.py`).

* `hooks/lib/py/cli_dispatch.py` (`build_backend_cmd`) emits these exact `readonly`
  flags for `review_cli` roles:
  * `agy` (`mark`): `--sandbox --disable-slash-commands --model <model> --settings
    '{"permissions":{"deny":["write_file(*)","edit_file(*)","command(*)"]}}'
    --print=<prompt>` (merged into a copy so `MODEL_SETTINGS` is never mutated).
  * `codex` (`octavion`): `exec --ignore-user-config -s read-only -m <model> -c
    model_reasoning_effort=xhigh -` (prompt delivered via stdin).
  * `grok` (`atia`): `--sandbox read-only --tools read_file,grep,list_dir --model
    <model> -p <prompt>`.
* `full` roles (`posca`, `vorenus`, `anthory`) retain ADR 0017 full-host flags (plus
  ADR 0019's `orchestrator` `--settings` block for `gemini-pro-orchestrator-neon`).
* `hooks/lib/py/policy.py` enforces cross-table invariants so assigning
  `access_mode != readonly` to a `review_cli` role fails closed in both the Bash gate
  and `cli_dispatch.py`.
* `scripts/sync-codex-mirror.sh` complements this on the Codex side by emitting
  Codex-native `sandbox_mode = "read-only"` for `review_only`/`review_cli` roles
  (`0d613d3`, `F27`).
* This partially supersedes ADR 0017 for `review_cli` roles only; ADR 0017 remains in
  force for `executor` and `orchestrator` roles.

### Consequences

* Good, because it compresses the prompt-injection blast radius for untrusted review
  inputs while keeping write-role efficiency intact.
* Good, because `policy.py` mechanically catches privilege drift between
  `config/agent-contract.tsv` and `config/cli-routes.tsv`.
* Bad, because enforcement relies on vendor CLIs honoring their read-only sandbox flags
  across upgrades. `scripts/live-cli-smoke.sh` is an opt-in connectivity and
  no-unintended-side-effect smoke check (it asks `Reply with exactly: SMOKE_OK` and
  checks exact output plus an unchanged git snapshot); it does **not** prove write
  refusal, because a writable CLI that merely replies `SMOKE_OK` also passes. Actual
  write-refusal verification requires a separate live probe attempting write/edit/command
  calls. On 2026-12-21, `agy` was live-tested denying `write_file`/`edit_file`/`command`
  attempts and `codex -s read-only` was live-tested blocking workspace writes; `grok`
  only had its read-only argv/flags verified offline because host `grok` was
  unauthenticated, and still requires a live write-refusal probe once authenticated.
* Neutral, because write roles keep ADR 0017 full-host execution and its accepted
  residual risk (ADR 0003).

### Confirmation

* `config/cli-routes.tsv` assigns `readonly` to `mark`, `octavion`, and `atia`, and
  `full` to `posca`, `vorenus`, and `anthory`.
* `python3 -I -B hooks/lib/py/policy.py --check .` exits 0.
* `tests/hooks.test.sh` (exact `readonly` argv assertions plus mutated `mark|full|...`
  rejection), `tests/cli_dispatch_test.py` (`build_backend_cmd` and
  `--require-readonly`), `tests/agent-cli.test.sh`, and `tests/guardrails.sh --strict`
  (prompt-route `access_mode` cross-check) all pass.

## Links

* Partially supersedes: [0017](0017-full-host-access-for-external-cli-routes.md)
  (`review_cli` roles only)
* Related: [0003](0003-enforcement-boundary-and-accepted-residual-risk.md),
  [0008](0008-default-external-cli-routes.md),
  [0010](0010-cli-routes-workspace-write.md),
  [0016](0016-external-cli-first-for-all-roles.md),
  [0019](0019-pin-orchestrator-effort-in-wrapper.md)
* Implementation: `config/cli-routes.tsv`, `hooks/lib/py/policy.py`,
  `hooks/lib/py/cli_dispatch.py`, `scripts/sync-codex-mirror.sh`, `mark.md`,
  `octavion.md`, `atia.md`, `tests/hooks.test.sh`, `tests/cli_dispatch_test.py`,
  `tests/agent-cli.test.sh`, `tests/guardrails.sh`
