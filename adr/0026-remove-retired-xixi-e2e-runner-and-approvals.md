---
status: accepted
date: 2026-12-21
supersedes: 0012 (historical-compatibility hooks retention), 0013 (_xixi Grok hook entries only)
---

# Remove retired _xixi hooks, e2e-runner branch, and approval tokens

## Context and Problem Statement

ADR 0012 retired `_xixi` from the roster while leaving `hooks/xixi/restrict-write.sh`
and `hooks/xixi/copy-on-write.sh` in the repository and registered in host settings as
an inert compatibility surface; ADR 0013 also registered both in
`~/.grok/hooks/agent-gates.json`. Separately, after ADR 0002 stripped `Bash` from
`e2e-runner` and the role was retired, its Bash-gate branch, `hooks/approvals/`,
`scripts/create-approval.sh`, and `hooks/lib/fs.sh` remained in the repository.

The 2026-12-21 Grill review (`F16`, plus `F04`, `F08`, `F20`, `F23`, `F29`) found these
retired subsystems totaled ~1,967 LOC (~18% of the repository), harbored multiple
defects (unisolated `python3` without `-I`, `set -euo pipefail` fail-open in PreToolUse,
`0644` approval-token race, and `stat`/clipboard/URL bugs), and ran on every host
`Write` event across all repos (costing 11+ wasted `jq` forks in `_xixi` hooks and
preventing main-session fast-exit in `restrict-mutator-write.sh`).

The number `0026` preserves the identifier assigned during the 2026-12-21 Grill review
(`F16`) and already cited by `docs/fleet-handbook.md` and `tests/hooks.test.sh`.

Should the retired `_xixi`, `e2e-runner`, and `approvals` code and host hook
registrations be patched and kept, or removed cleanly from the repository and host
configs?

## Decision Drivers

* Neither `_xixi` nor `e2e-runner` is active, and `hooks/approvals/` has no live
  consumer.
* Dead PreToolUse hooks add fork latency and timeout risk to every main-session
  `Write|Edit` across the machine.
* Deleting dead subsystems retires `F20`, `F29`, and legacy `F04`/`F08`/`F23` outright
  rather than carrying maintenance tax on unused code.
* Removal had to be ordered safely: detaching startup dependencies
  (`sec_url_extract_host` in the legacy Bash gate, `fs.sh` sourcing) and migrating
  applicable no-Bash-tool and missing-dependency tests before deleting old files.

## Considered Options

* **Keep `_xixi`, `e2e-runner`, and `approvals` and patch every defect (`F04`, `F08`,
  `F20`, `F23`, `F29`).** Rejected: ongoing maintenance burden and per-Write fork
  overhead for retired capabilities.
* **Unregister host hooks only while keeping the files in the repository.** Rejected:
  leaves ~1,967 LOC of dead code and scripts inviting accidental edits and drift.
* **Unregister `_xixi` from Claude and Grok host configs and delete `_xixi`,
  `e2e-runner` dead branches, and `hooks/approvals/` from the repository (retained in
  git history), migrating applicable security tests.** Chosen (approved
  by SUIMU on 2026-12-21).

## Decision Outcome

Chosen option: **"Remove retired `_xixi`, `e2e-runner`, and `approvals` subsystems from
repo and host configs"**, implemented in `eeeeb3b`.

* Deleted from the repo: `hooks/xixi/*`, `hooks/lib/xixi.sh`, `hooks/lib/fs.sh`,
  `hooks/approvals/README.md`, `scripts/copy-prompt.sh`, `scripts/create-approval.sh`,
  `tests/xixi-hooks.test.sh`, `tests/p3-approval-binding.test.sh`, and legacy
  `e2e-runner`/approval branches.
* Updated `tests/fixtures/settings.json`, host `~/.claude/settings.json`, and host
  `~/.grok/hooks/agent-gates.json` to keep only the two active PreToolUse gates
  (`restrict-bash-by-agent.sh` and `restrict-mutator-write.sh`).
* `hooks/restrict-mutator-write.sh` and `hooks/lib/py/write_gate.py` fast-exit for
  main-session `Write|Edit` events (after `HOME` and JSON schema checks) without
  scanning `hooks/approvals/`.
* Applicable security and robustness coverage was retained: no-Bash-tool denial is
  tested using the synthetic `probe-mutator` fixture (`tests/hooks.test.sh`, since all
  six active roles declare `Bash`), and dependency-missing fail-closed plus active-role
  boundaries are tested in `tests/hooks.test.sh` and `tests/p3-lib-hardening.test.sh`.
  The legacy concurrent single-use approval-token race test
  (`b3b0afc:tests/hooks.test.sh`) was retired together with `hooks/approvals/` because
  no shared mutable approval-token file remains.
* Supersedes ADR 0012's hook-retention outcome (while keeping `_xixi` retired) and
  partially supersedes ADR 0013 (Grok drops from four handlers — three `PreToolUse`
  plus one `PostToolUse` — to two active `PreToolUse` handlers).

### Consequences

* Good, because it removes ~1,967 LOC of dead code and tests, closing `F20`/`F29` and
  legacy `F04`/`F08`/`F23` outright, and eliminates per-Write dead hook overhead across
  the machine.
* Bad, because host settings (`~/.claude/settings.json`,
  `~/.grok/hooks/agent-gates.json`) live outside git and must be unregistered separately
  on each machine (e.g., secondary Mac mini).
* Bad, because reviving `_xixi` or approval tokens later requires restoring from git
  history (`b3b0afc`) and addressing the 2026-12-21 findings before re-enabling.
* Neutral, because `mutator` stays recognized as a legacy flag in `policy.py` and
  `guardrails.sh` (with zero live roles and no admitted Bash commands), and
  `scripts/sync-codex-mirror.sh` retains recognition of legacy v1 Codex runtime notes
  solely to verify ownership of older mirrors during sync.

### Confirmation

* `hooks/xixi/`, `hooks/approvals/`, `scripts/copy-prompt.sh`,
  `scripts/create-approval.sh`, `tests/xixi-hooks.test.sh`, and
  `tests/p3-approval-binding.test.sh` are absent.
* `tests/fixtures/settings.json` registers only the two active PreToolUse hooks.
* `tests/grok-hooks-registration.test.sh` asserts the two active gates and asserts
  retired `_xixi` hooks are absent.
* `tests/hook-e2e.test.sh` (including `FLEET_TEST_INSTALLED=1`) and `tests/run_all.sh`
  pass all 11 suites.

## Links

* Supersedes: [0012](0012-retire-xixi-as-a-fleet-agent.md) (removes
  historical-compatibility hooks while `_xixi` stays retired)
* Partially supersedes: [0013](0013-register-fleet-gates-as-grok-hooks.md) (removes the
  two `_xixi` entries; this host's native `~/.grok/hooks/agent-gates.json` keeps the
  two active `PreToolUse` gates, while Grok's Claude compatibility layer via
  `~/.claude/settings.json` is also permitted per `docs/fleet-handbook.md` and validated by
  `tests/grok-hooks-registration.test.sh`)
* Related: [0002](0002-remove-bash-from-e2e-runner.md),
  [0005](0005-the-gate-governs-this-fleet-not-every-agent.md),
  [0006](0006-7-role-bash-authorization.md)
* Implementation: `eeeeb3b`, `hooks/restrict-bash-by-agent.sh`,
  `hooks/restrict-mutator-write.sh`, `hooks/lib/py/write_gate.py`,
  `tests/fixtures/settings.json`, `tests/grok-hooks-registration.test.sh`,
  `tests/hook-e2e.test.sh`, `tests/hooks.test.sh`, `docs/fleet-handbook.md`
