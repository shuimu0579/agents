# Agent Fleet (6 agents)

Lean sub-agent definitions for Claude Code and Codex. Checkout: `~/.claude/agents/` (`github.com/shuimu0579/agents`). Codex loads the generated `~/.codex/agents/*.toml` mirror. Search long details by heading: `rg -n '^#' docs/fleet-handbook.md`.

## Roles

| Agent | Role | Flag |
|-------|------|------|
| `anthory` | Coordination, planning, summary | orchestrator |
| `mark` | Intent check against the user's original wording | review_cli |
| `octavion` | Research, plan, risks, acceptance criteria | review_cli |
| `posca` | Independent review + ledger | executor |
| `atia` | Process spot check (on demand) | review_cli |
| `vorenus` | Sole implementation; cross-vendor fallback in `config/cli-routes.tsv` | executor |

All six pin `model: inherit`. External models are reached only through `config/cli-routes.tsv`.

## Preflight

```bash
for bin in jq python3 bash; do command -v "$bin" >/dev/null 2>&1 || echo "MISSING: $bin"; done
ls -l hooks/*.sh tools/*.sh scripts/*.sh | grep -v '^-rwx' && echo "MISSING: executable bit"
bash tests/hook-e2e.test.sh
bash scripts/sync-codex-mirror.sh --check
bash tools/pin-clis.sh --check
bash tests/run_all.sh
```

`pin-clis.sh --check` is not part of `run_all.sh`. Run it when a route is in use, after any CLI upgrade, and after pulling `tools/cli-sha256` changes from another host.

## Silent pitfalls

- Dropping these `.md` files into `~/.claude/agents/` does not install hooks. Unregistered gates constrain nothing.
- `~/.codex/agents/*.toml` is a generated mirror. Do not hand-edit it. Re-run `bash scripts/sync-codex-mirror.sh` after any role `.md` change.
- Any repo-root `*.md` other than `AGENTS.md` / `CLAUDE.md` is loaded as a live agent. Keep `docs/grill-report-2026-12-21.md` untracked. `docs/` and `adr/` frontmatter must not contain both `name:` and `description:`.
- `scripts/` is denied to executors (ADR 0006). `pin-clis.sh` is main-session-only.
- A chained route defaults to 10 min per attempt (~20 min for 2-attempt chains, ~30 min for 3-attempt chains). Call it first; judge completion by exit status, not heartbeat.
- Running a project's tests executes repository code. Hook success is not a sandbox (ADR 0006).
- Standalone checkouts skip host `~/.claude/settings.json` unless `FLEET_TEST_INSTALLED=1`.
- `.codex/config.toml` launches `npx -y claude-octopus@<version>`. The pin is exact; transitive integrity is not. Do not hand-edit that entry; `cc-suite:update` owns it.
- Search skills with `rg -L` under `~/.agents/skills/`, or search `~/skills/` and `~/engineering-skills/` directly.
- `posca` must re-run the relevant suite without cache and inspect `git diff` for weakened assertions or skipped checks.

## Where to read more

| Topic | Path |
|-------|------|
| Prerequisites, contract flags, Bash policy, mirror sync, testing, adding a role | `docs/fleet-handbook.md` |
| Severity, verdicts, report skeleton | `docs/agent-output-contract.md` |
| Routes and access modes | `config/cli-routes.tsv` |
| Role tools and domain statuses | `config/agent-contract.tsv` |
| Architecture decisions | `adr/` |
