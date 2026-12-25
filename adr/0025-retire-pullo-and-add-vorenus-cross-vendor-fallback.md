---
status: accepted
date: 2026-12-21
supersedes: 0006 (7-role roster count), 0008 (pullo/vorenus routes), 0016 (pullo route), 0018 (single-backend chain assumption)
---

# Retire pullo and add cross-vendor quota fallback to vorenus

## Context and Problem Statement

Under the 7-role fleet (ADR 0006 / ADR 0016), `pullo` existed solely to take over when
`vorenus` reported `BLOCKED_QUOTA`. The 2026-12-21 Grill review (`F15`) showed that both
`vorenus` and `pullo` mapped to the identical `agy|gemini-pro-orchestrator-neon` model
and `--settings` payload, collapsing both roles into one shared quota pool.

Meanwhile, unifying external dispatch into `hooks/lib/py/cli_dispatch.py` (`F18`)
enabled per-attempt `<backend>:<model>` chains in `config/cli-routes.tsv`.

The number `0025` preserves the identifier assigned during the 2026-12-21 Grill review
(`F15`) and already cited by `docs/fleet-handbook.md`, `docs/agent-output-contract.md`, role
definitions, and tests (`0023`–`0024` remain unallocated).

Should `pullo` be re-routed to an independent vendor quota pool, or retired with
cross-vendor fallback placed directly on `vorenus`?

## Decision Drivers

* Quota failover must span independent vendor quota pools to recover from `agy` quota
  exhaustion.
* Only one repo mutator runs at a time; keeping two near-identical executor definitions
  adds duplication across contracts, mirrors, and handoff prose.
* Automatic fallback on a write-capable (`full`) role must not blindly replay after
  partial disk mutations (`F07`).

## Considered Options

* **Keep `pullo` on the same `agy` model as `vorenus`.** Rejected: shared failure
  domain leaves `BLOCKED_QUOTA` failover broken.
* **Keep `pullo` as a 7th role routed to a different vendor (e.g., `codex:gpt-6.2-sol`
  or `grok:grok-4.7`).** Rejected: keeps duplicated mutator definitions, manual
  role-switch handoff, and extra mirror/contract upkeep.
* **Retire `pullo` (7-role → 6-role fleet) and attach a cross-vendor fallback chain
  directly to `vorenus` (`agy:gemini-pro-orchestrator-neon,codex:gpt-6.2-sol`) in
  `config/cli-routes.tsv`.** Chosen (approved by SUIMU on 2026-12-21).

## Decision Outcome

Chosen option: **"Retire `pullo` and add cross-vendor quota fallback to `vorenus`"**,
implemented in `eeeeb3b`.

* `pullo.md` and its contract/route entries are deleted; `scripts/sync-codex-mirror.sh`
  prunes the orphan `~/.codex/agents/pullo.toml`.
* The active fleet shrinks to 6 roles (`anthory`, `mark`, `octavion`, `posca`, `atia`,
  `vorenus`), with `vorenus` as the sole implementation/mutator role.
* `config/cli-routes.tsv` sets
  `vorenus|full|agy:gemini-pro-orchestrator-neon,codex:gpt-6.2-sol`.
* `hooks/lib/py/cli_dispatch.py` resolves and re-verifies the pinned binary per attempt
  across backends (`agy` → `codex`). Extending ADR 0018, automatic fallback is triggered
  by any retryable non-zero exit code (excluding permanent exits `2`/`126`/`127`, spawn
  errors, and signal exits `>= 128`) — the wrapper has **no** vendor quota-exhaustion
  classifier. For `full`-mode chains, it snapshots git state (`HEAD`, `head_ref`,
  tracked diff, staged index, and untracked/ignored files with modes) before attempt 1
  and aborts automatic fallback in non-git directories or if any observable workspace
  mutation is detected (`F07`).
* By contrast, `vorenus.md`'s `BLOCKED_QUOTA` reporting rule is an instruction-level
  status emitted only when the whole cross-vendor chain genuinely exhausts quota;
  ordinary timeouts, tool errors, or test failures are not `BLOCKED_QUOTA`. Retired
  `pullo` is out-of-scope (`abstain`) in the Bash gate (ADR 0005) and rejected with
  exit 2 by `tools/agent-cli.sh`.

### Consequences

* Good, because quota failover genuinely crosses vendor pools (`agy` → `codex`)
  automatically in one dispatch, while removing a redundant mutator definition and
  mirror.
* Bad, because automatic fallback is triggered by eligible non-zero exit codes without
  identifying quota exhaustion. Git snapshots detect observable repository changes,
  but cannot guarantee the absence of external side effects (files modified outside the
  repository, host config changes, network/API requests, or remote jobs). A
  `full`-access fallback may therefore repeat non-idempotent external operations or
  submit the same task to another vendor; callers must account for this residual risk
  on non-idempotent tasks.
* Bad, because cross-vendor failover can exhibit different coding/editing style between
  `agy` and `codex`, and requires both CLIs installed, authenticated, and pinned in
  `tools/cli-sha256`.
* Bad, because if the workspace changes during attempt 1 (including further changes to
  already-dirty files), if attempt 1 runs outside git, or if snapshots cannot establish
  safety, fallback aborts by design (`F07`) and returns control to the caller.
* Neutral, because historical references to `pullo` remain intact in git history and
  earlier ADRs.

### Confirmation

* `pullo.md` is absent; `config/agent-contract.tsv` has 6 roles; `config/cli-routes.tsv`
  maps `vorenus` to `agy:gemini-pro-orchestrator-neon,codex:gpt-6.2-sol`.
* `tests/guardrails.sh --strict` reports `0 FAIL, 0 WARN (6 agent files)`.
* `tests/hooks.test.sh` confirms `agent-cli.sh pullo ...` exits 2, `pullo` abstains in
  the Bash gate, `vorenus` cross-vendor `agy` → `codex` fallback passes full Codex
  argv and stdin, and `f07_case` plus non-git probes abort fallback when the workspace
  changes during an attempt (including changes to already-dirty files) or when
  snapshots cannot establish safety.
* `tests/p3-gate-scope.test.sh` verifies retired `pullo` abstains.
* `tests/agent-cli.test.sh` verifies clean-git cross-vendor `agy` → `codex` ordered
  fallback plus permanent/signal abort codes.
* `tests/cli_dispatch_test.py` tests `_snapshot_workspace` / `_snapshot_changes` edge
  cases (unborn/detached HEAD, branch switch, submodule/nested-git/FIFO rejection, and
  symlink tracking).

## Links

* Partially supersedes: [0006](0006-7-role-bash-authorization.md) (roster count),
  [0008](0008-default-external-cli-routes.md) (`vorenus`/`pullo` routes),
  [0016](0016-external-cli-first-for-all-roles.md) (`pullo` route),
  [0018](0018-model-fallback-chains.md) (single-backend chain assumption)
* Still in force: [0005](0005-the-gate-governs-this-fleet-not-every-agent.md),
  [0017](0017-full-host-access-for-external-cli-routes.md) (for write roles),
  [0019](0019-pin-orchestrator-effort-in-wrapper.md)
* Implementation: `config/agent-contract.tsv`, `config/cli-routes.tsv`,
  `hooks/lib/py/cli_dispatch.py`, `vorenus.md`, `docs/agent-output-contract.md`,
  `docs/fleet-handbook.md`, `tests/hooks.test.sh`, `tests/p3-gate-scope.test.sh`,
  `tests/cli_dispatch_test.py`, `tests/agent-cli.test.sh`
