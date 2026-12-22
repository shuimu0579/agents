#!/usr/bin/env bash
#
# p3-guardrails-quality.test.sh — meta-probes for the contract gate itself
# (audit findings #26, #27, #28, #29, plus C09/#30/#31/#32).
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL  $1"; }

TMPD="$(mktemp -d)" || { echo "FATAL: mktemp -d failed" >&2; exit 2; }
[[ -n "$TMPD" && -d "$TMPD" ]] || { echo "FATAL: invalid TMPD" >&2; exit 2; }
cleanup() { rm -rf -- "$TMPD"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

WORK="$TMPD/repo"
FAKE_HOME="$TMPD/home"
BACKUP="$TMPD/backup"
mkdir -p "$WORK" "$FAKE_HOME" "$BACKUP" || exit 2

# Copy working-tree files needed by guardrails.sh so probes never mutate $REPO_ROOT.
for f in "$REPO_ROOT"/*.md; do
  if [[ -e "$f" ]]; then
    cp "$f" "$WORK/" || exit 2
  fi
done
for d in config docs hooks tests scripts tools archive; do
  if [[ -d "$REPO_ROOT/$d" ]]; then
    cp -R "$REPO_ROOT/$d" "$WORK/$d" || exit 2
  fi
done
rm -rf -- "$WORK/.git" "$WORK/.tokenize" "$WORK/.cc-suite" "$WORK/.claude" "$WORK/docs/_probe_sneaky"
# Reject any symlinked files or directories copied into WORK so mutations stay strictly isolated.
if [[ -n "$(find "$WORK" -type l -print -quit)" ]]; then
  echo "FATAL: unexpected symlink found inside isolated WORK tree" >&2
  exit 2
fi

cd "$WORK" || { echo "FATAL: cd to WORK failed" >&2; exit 2; }
WORK_REAL="$(cd "$WORK" && pwd -P)" || exit 2
[[ "$(pwd -P)" == "$WORK_REAL" ]] || { echo "FATAL: pwd does not match isolated WORK" >&2; exit 2; }

protect() { cp "$1" "$BACKUP/$(basename "$1")" || exit 2; }
restore() {
  python3 -I -B - "$BACKUP/$(basename "$1")" "$1" "$WORK_REAL" <<'PY' || exit 2
import os, stat, sys
src, dst, work_real = sys.argv[1:4]
dst_abs = os.path.abspath(dst)
assert dst_abs.startswith(work_real + os.sep), f"restore target outside WORK: {dst_abs}"
assert not os.path.islink(dst_abs), f"refusing symlink restore target: {dst_abs}"
data = open(src, "rb").read()
fd = os.open(dst_abs, os.O_WRONLY | os.O_TRUNC | os.O_NOFOLLOW)
try:
    st = os.fstat(fd)
    assert stat.S_ISREG(st.st_mode), f"non-regular restore target: {dst_abs}"
    os.write(fd, data)
finally:
    os.close(fd)
PY
}

safe_mutate() {
  local target="$1"
  local script="$2"
  python3 -I -B - "$target" "$WORK_REAL" "$script" <<'PY' || exit 2
import os, stat, sys
path, work_real, code = sys.argv[1:4]
abs_p = os.path.abspath(path)
assert abs_p.startswith(work_real + os.sep), f"mutation outside WORK: {abs_p}"
cur = work_real
for seg in os.path.relpath(abs_p, work_real).split(os.sep):
    cur = os.path.join(cur, seg)
    assert not os.path.islink(cur), f"refusing symlink mutation path: {cur}"
rfd = os.open(abs_p, os.O_RDONLY | os.O_NOFOLLOW)
try:
    st = os.fstat(rfd)
    assert stat.S_ISREG(st.st_mode), f"non-regular mutation target: {abs_p}"
    text = os.read(rfd, 1024 * 1024).decode("utf-8")
finally:
    os.close(rfd)
ns = {"s": text}
exec(code, ns)
new_text = ns["s"]
wfd = os.open(abs_p, os.O_WRONLY | os.O_TRUNC | os.O_NOFOLLOW)
try:
    os.write(wfd, new_text.encode("utf-8"))
finally:
    os.close(wfd)
PY
}

TEST_BASH="${RUNNER_BASH:-${BASH:-/bin/bash}}"

run_isolated_gate() {
  env -i PATH="$PATH" HOME="$FAKE_HOME" TMPDIR="$TMPD" \
    OUTPUT_CONTRACT="${1:-$WORK/docs/agent-output-contract.md}" \
    "$TEST_BASH" "$WORK/tests/guardrails.sh" --strict 2>&1
}

assert_gate_rejects() {
  local label="$1" expected="$2" contract_override="${3:-$WORK/docs/agent-output-contract.md}" expected2="${4:-}"
  local out rc=0
  out="$(run_isolated_gate "$contract_override")" || rc=$?
  if [[ "$rc" -eq 1 ]] && python3 -I -B - "$out" "$expected" "$expected2" <<'PY'
import sys
out, exp1, exp2 = sys.argv[1:4]
for line in out.splitlines():
    if line.startswith("FAIL") and exp1 in line and (not exp2 or exp2 in line):
        sys.exit(0)
sys.exit(1)
PY
  then
    ok "$label"
  else
    bad "$label (rc=$rc want=1 expected='$expected'${expected2:+, expected2='$expected2'}) :: $(printf '%s' "$out" | grep '^FAIL' | head -n 3 | tr '\n' ' | ')"
  fi
}

echo "==> contract-gate meta-probes (isolated WORK=$WORK_REAL)"

# --- #26: duplicate frontmatter key (duplicate complete original tools line) ---
protect mark.md
safe_mutate mark.md '
import re
m = re.search(r"^tools: .*$", s, re.M)
assert m, "expected tools declaration in mark.md"
line = m.group(0)
s = s.replace(line, line + "\n" + line, 1)
'
assert_gate_rejects "#26 duplicate frontmatter key is rejected" "mark.md" "$WORK/docs/agent-output-contract.md" "duplicate frontmatter key: tools"
restore mark.md

# --- #26b: missing frontmatter delimiters ---
protect mark.md
safe_mutate mark.md '
assert s.count("---\n") >= 2, "expected leading frontmatter delimiters"
s = s.replace("---\n", "", 2)
'
assert_gate_rejects "#26b missing frontmatter delimiters are rejected" "missing leading --- frontmatter block"
restore mark.md

# --- #27: non-canonical verdict vocabulary ---
protect mark.md
safe_mutate mark.md '
import re
s, n = re.subn(r"^\*\*Verdict:\*\* .*", "**Verdict:** SHIP_IT | YOLO", s, count=1, flags=re.M)
assert n == 1, "expected **Verdict:** line in mark.md"
'
assert_gate_rejects "#27 non-canonical verdict vocabulary is rejected" "non-canonical **Verdict:**"
restore mark.md

# --- #27b: trailing prose after verdict ---
protect mark.md
safe_mutate mark.md '
i = s.rindex("**Verdict:**")
j = s.index("\n", i)
s = s[:j+1] + "\nTrailing prose after the verdict line.\n" + s[j+1:]
'
assert_gate_rejects "#27b content after the verdict line is rejected" "non-blank content after **Verdict:**"
restore mark.md

# --- #28: rogue agent in subdirectory ---
mkdir -p docs/_probe_sneaky || exit 2
cat > docs/_probe_sneaky/rogue.md <<'ROGUE' || exit 2
---
name: rogue
description: A definition planted where recursive discovery does not look.
tools: Read, Write, Edit, Bash, Grep, Glob
model: sonnet
---
No untrusted-content preamble. No Verdict line. Absent from the fleet contract.
ROGUE
assert_gate_rejects "#28 an agent definition in a subdirectory is caught" "docs/_probe_sneaky/rogue.md not in CONTRACT table"
rm -rf -- docs/_probe_sneaky

# --- #29: output contract status drift without installed copy ---
protect docs/agent-output-contract.md
safe_mutate docs/agent-output-contract.md '
assert "| mark | ACCURATE | GO |" in s, "expected mark/ACCURATE row"
s = s.replace("| mark | ACCURATE | GO |", "| mark | BOGUS | GO |", 1)
'
assert_gate_rejects "#29 output contract status drift is caught without installed copy" \
  "missing verdict mapping row for mark/ACCURATE" "/nonexistent/agent-output-contract.md"
restore docs/agent-output-contract.md

# --- #30: verdict mapping semantic flip (F34: FAIL -> GO must fail) ---
protect docs/agent-output-contract.md
safe_mutate docs/agent-output-contract.md '
assert "| posca | FAIL | BLOCK |" in s, "expected posca/FAIL/BLOCK row"
s = s.replace("| posca | FAIL | BLOCK |", "| posca | FAIL | GO |", 1)
'
assert_gate_rejects "#30 verdict mapping flip (posca FAIL -> GO) is caught" \
  "verdict mapping drift for posca/FAIL"
restore docs/agent-output-contract.md

# --- #31: F06 / C09 route access_mode mismatch (review_cli set to full) ---
protect config/cli-routes.tsv
safe_mutate config/cli-routes.tsv '
assert "mark|readonly|" in s, "expected mark readonly route"
s = s.replace("mark|readonly|", "mark|full|", 1)
'
assert_gate_rejects "#31 review_cli assigned full access_mode is caught by policy cross-check" \
  "policy-mismatch" "$WORK/docs/agent-output-contract.md" "mark"
restore config/cli-routes.tsv

# --- #31b: missing required route row is caught by policy cross-check ---
protect config/cli-routes.tsv
safe_mutate config/cli-routes.tsv '
lines = s.splitlines(True)
new_lines = [ln for ln in lines if not ln.startswith("mark|")]
assert len(new_lines) == len(lines) - 1, "expected exactly one mark route row"
s = "".join(new_lines)
'
assert_gate_rejects "#31b missing mark route is caught by policy cross-check" \
  "missing an entry in cli-routes.tsv" "$WORK/docs/agent-output-contract.md" "mark"
restore config/cli-routes.tsv

# --- #32: empty folded description block ---
protect mark.md
safe_mutate mark.md '
import re
s, n = re.subn(r"description:\s*>\n(?:\s+.*\n)+", "description: >\n", s, count=1)
assert n == 1, "expected folded description block in mark.md"
'
assert_gate_rejects "#32 empty folded description block is rejected" \
  "missing or empty required frontmatter field 'description'"
restore mark.md

# --- #33a: F31 wrong bound role in fenced wrapper invocation ---
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark \""
assert old in s, "expected canonical mark wrapper invocation"
s = s.replace(old, "bash ~/.claude/agents/tools/agent-cli.sh atia \"", 1)
'
assert_gate_rejects "#33a wrong fenced wrapper role is rejected by prompt-route cross-check" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md

# --- #33a2: F31 commented-out canonical wrapper invocation ---
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark \""
assert old in s, "expected canonical mark wrapper invocation"
s = s.replace(old, "# " + old, 1)
'
assert_gate_rejects "#33a2 commented-out wrapper invocation is rejected by prompt-route cross-check" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md

# --- #33b: F31 conflicting plain-text access_mode while keeping valid backtick declaration ---
protect mark.md
safe_mutate mark.md '
assert "`access_mode: readonly`" in s, "expected access_mode: readonly in mark.md"
s = s + "\naccess_mode: full\n"
'
assert_gate_rejects "#33b conflicting plain-text access_mode is rejected (valid declaration kept)" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "conflicting access_mode"
restore mark.md

# --- #33c: F31 hardcoded external vendor model ID in active role markdown ---
protect mark.md
safe_mutate mark.md '
s = s + "\nNote: hardcoded gemini-helium-xhigh must fail.\n"
'
assert_gate_rejects "#33c hardcoded external model ID in mark.md is rejected by prompt-route cross-check" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "gemini-helium-xhigh"
restore mark.md

# --- #33c2: F31 vendor model ID directly surrounded by Chinese characters ---
protect mark.md
safe_mutate mark.md '
s = s + "\n使用gemini-helium-xhigh执行\n"
'
assert_gate_rejects "#33c2 Chinese-adjacent external model ID is rejected by prompt-route cross-check" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "gemini-helium-xhigh"
restore mark.md

# --- #33a3: F31 HTML-comment-wrapped canonical wrapper fence ---
protect mark.md
safe_mutate mark.md '
old = "```bash\nbash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected fenced mark wrapper call"
s = s.replace(old, "<!--\n" + old, 1) + "\n-->\n"
'
assert_gate_rejects "#33a3 HTML-comment-wrapped canonical fence is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md

# --- #33a4: F31 heredoc-wrapped canonical wrapper call ---
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "cat <<EOF\n" + old, 1).replace("\"\n```", "\"\nEOF\n```", 1)
'
assert_gate_rejects "#33a4 heredoc-wrapped canonical call is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md

# --- #33a5: F31 whitespace-only prompt in canonical call ---
protect mark.md
safe_mutate mark.md '
import re
s, n = re.subn(r"(bash ~/\.claude/agents/tools/agent-cli\.sh mark )\"[^\"]+\"", "\\1\"   \"", s, count=1)
assert n == 1, "expected canonical mark prompt"
assert "bash ~/.claude/agents/tools/agent-cli.sh mark \"   \"" in s, "mutation did not produce literal quotes"
'
assert_gate_rejects "#33a5 whitespace-only canonical prompt is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md

# --- #33a6: F31 shell line-continuation wrong role ---
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\nbash ~/.claude/agents/tools/agent-cli.sh \\\n  atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a6 shell line-continuation wrong role is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md

# --- #33a7: F31 env X=1 sh wrapper invocation ---
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\nenv X=1 sh ~/.claude/agents/tools/agent-cli.sh mark \"hi\"\n```\n"
'
assert_gate_rejects "#33a7 env X=1 sh wrapper invocation is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "instead of 'bash'"
restore mark.md

# --- #33a8: M1 quoted hyphenated heredoc & indented false terminator ---
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "cat <<\x27END-TEXT\x27\n" + old, 1).replace("\"\n```", "\"\nEND-TEXT\n```", 1)
'
assert_gate_rejects "#33a8a quoted hyphenated heredoc canonical call is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "cat <<EOF\n  EOF\n" + old, 1).replace("\"\n```", "\"\nEOF\n```", 1)
'
assert_gate_rejects "#33a8b indented false heredoc terminator is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md

# --- #33a9: M2 --require-readonly wrong role, split filename continuation, sh -e ---
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\nbash ~/.claude/agents/tools/agent-cli.sh --require-readonly atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a9a --require-readonly wrong role is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\nbash ~/.claude/agents/tools/agent-\\\ncli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a9b split wrapper filename across continuation is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\nsh -e ~/.claude/agents/tools/agent-cli.sh mark \"hi\"\n```\n"
'
assert_gate_rejects "#33a9c sh -e wrapper invocation is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "instead of 'bash'"
restore mark.md

# --- #33a10: R2-6/M1/M2 command --, /usr/bin/env, prose, comment/quoted heredocs, multiple heredocs ---
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\ncommand -- sh ~/.claude/agents/tools/agent-cli.sh mark \"hi\"\n```\n"
'
assert_gate_rejects "#33a10a command -- sh wrapper invocation is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "instead of 'bash'"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\n/usr/bin/env X=1 bash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10b /usr/bin/env wrapper wrong role is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\nRun bash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n"
'
assert_gate_rejects "#33a10c prose wrapper wrong role is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\n# <<EOF\nbash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10d commented <<EOF does not suppress following wrapper check" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\necho \"<<EOF\"\nbash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10e quoted <<EOF does not suppress following wrapper check" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "cat <<EOF1; cat <<EOF2\nbody\nEOF1\n" + old, 1).replace("\"\n```", "\"\nEOF2\n```", 1)
'
assert_gate_rejects "#33a10f second of two heredocs hides canonical call" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\n# comment \\\nbash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10g comment ending in backslash does not swallow wrong-role call" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\necho ok \\\\\nbash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10h even trailing backslashes do not join wrong-role call" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "echo \"<<EOF\"\n" + old, 1)
'
if run_isolated_gate >/dev/null; then
  ok "#33a10i quoted <<EOF does not reject following valid canonical call"
else
  bad "#33a10i quoted <<EOF falsely rejected following valid canonical call"
fi
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "cat <<\x27\x27\n" + old, 1).replace("\"\n```", "\"\n\n```", 1)
'
assert_gate_rejects "#33a10j empty quoted heredoc hides canonical call" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "echo $((1 << 2))\n" + old, 1)
'
if run_isolated_gate >/dev/null; then
  ok "#33a10k arithmetic left shift does not create phantom heredoc"
else
  bad "#33a10k arithmetic left shift falsely rejected valid canonical call"
fi
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\nUse the command below: bash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n"
'
assert_gate_rejects "#33a10l introductory prose command below does not bypass wrapper check" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\nenv -uHOME bash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10m1 env -uHOME attached flag wrong role is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\nenv --unset=HOME bash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10m2 env --unset=HOME attached flag wrong role is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\nRun bash ~/.claude/agents/tools/agent-cli.sh mark \"Compare with bash ~/.claude/agents/tools/agent-cli.sh atia\"\n"
'
if run_isolated_gate >/dev/null; then
  ok "#33a10n quoted prompt mentioning another wrapper is accepted"
else
  bad "#33a10n quoted prompt mentioning another wrapper was falsely rejected"
fi
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\necho $((\n  1 << 2\n))\nbash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10o multiline arithmetic shift does not swallow wrong-role call" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "echo $(( ((1 + 2) + 3) )) && cat <<EOF\n" + old, 1).replace("\"\n```", "\"\nEOF\n```", 1)
'
assert_gate_rejects "#33a10p nested arithmetic parens do not suppress following real heredoc" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\nRun bash ~/.claude/agents/tools/agent-cli.sh mark \"ok\";bash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n"
'
assert_gate_rejects "#33a10q1 no-space semicolon prose wrong-role call is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\nRun bash ~/.claude/agents/tools/agent-cli.sh mark \"ok\"&&bash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n"
'
assert_gate_rejects "#33a10q2 no-space && prose wrong-role call is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\nRun bash ~/.claude/agents/tools/agent-cli.sh mark \"see bash ~/.claude/agents/tools/agent-cli.sh atia\";bash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n"
'
assert_gate_rejects "#33a10r quoted mention followed by ;wrong-role call is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\necho \"$((\n  1 << 2\n))\"\nbash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10s1 double-quoted multiline arithmetic shift does not swallow wrong-role call" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\necho \"line1\n1 << 2\"\nbash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10s2 multiline double-quoted string containing shift does not swallow wrong-role call" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "cat <<EOF\nhello \\\nEOF\n" + old, 1).replace("\"\n```", "\"\nEOF\n```", 1)
'
assert_gate_rejects "#33a10t1 unquoted heredoc continuation prevents premature delimiter termination" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "cat <<\x27EOF\x27\nhello \\\nEOF\n" + old, 1)
'
if run_isolated_gate >/dev/null; then
  ok "#33a10t2 quoted heredoc ignores trailing backslash before delimiter"
else
  bad "#33a10t2 quoted heredoc was falsely rejected"
fi
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\ncat <<EOF\nEO\\\nF\nbash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10t3 unquoted heredoc continued delimiter terminates heredoc" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "echo \x27data\n" + old, 1).replace("\"\n```", "\"\nend\x27\n```", 1)
'
assert_gate_rejects "#33a10u1 wrapper inside multiline single-quoted string cannot satisfy canonical call" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\necho \x27data\nend\x27; bash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10u2 command after multiline single-quoted string close is checked" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "echo \"data\nend\" " + old, 1)
'
assert_gate_rejects "#33a10u3 trailing arg without separator after multiline quote cannot satisfy canonical call" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "echo \"data\nend\" 2>&1 " + old, 1)
'
assert_gate_rejects "#33a10u4 redirection after multiline quote is not treated as command separator" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md
protect mark.md
safe_mutate mark.md '
old = "bash ~/.claude/agents/tools/agent-cli.sh mark"
assert old in s, "expected canonical mark wrapper call"
s = s.replace(old, "echo \"data\nend\" >| " + old, 1)
'
assert_gate_rejects "#33a10u5 clobber redirection >| after multiline quote is not treated as command separator" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "missing fenced canonical wrapper invocation"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\necho \"data\nend\" >| /dev/null | bash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10u6 real pipe after >| redirection is still checked" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\ncat <<\"E\\\"OF\"\ndata\nE\"OF\nbash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10v1 escaped quote in double-quoted heredoc delimiter terminates properly" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n```bash\ncat <<\"E\\\\OF\"\ndata\nE\\OF\nbash ~/.claude/agents/tools/agent-cli.sh atia \"hi\"\n```\n"
'
assert_gate_rejects "#33a10v2 escaped backslash in double-quoted heredoc delimiter terminates properly" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "binds wrong role"
restore mark.md

# --- #33b2: F31 Chinese-adjacent quoted & backtick access_mode conflict ---
protect mark.md
safe_mutate mark.md '
s = s + "\n设置access_mode: \"full\"\n"
'
assert_gate_rejects "#33b2 Chinese-adjacent quoted access_mode conflict is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "conflicting access_mode"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\naccess_mode: `full`\n"
'
assert_gate_rejects "#33b3 backtick-quoted access_mode conflict is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "conflicting access_mode"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n\"access_mode\": \"full\"\n"
'
assert_gate_rejects "#33b4a quoted access_mode key conflict is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "conflicting access_mode"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n`access_mode`: `full`\n"
'
assert_gate_rejects "#33b4b markdown-formatted access_mode key conflict is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "conflicting access_mode"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\n**access_mode:** full\n"
'
assert_gate_rejects "#33b5 bold access_mode with trailing colon conflict is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "conflicting access_mode"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\naccess_mode: _readonly_\n"
'
if run_isolated_gate >/dev/null; then
  ok "#33b6a italic _readonly_ is normalized and accepted"
else
  bad "#33b6a italic _readonly_ was falsely rejected"
fi
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\naccess_mode: __readonly__\n"
'
if run_isolated_gate >/dev/null; then
  ok "#33b6b bold __readonly__ is normalized and accepted"
else
  bad "#33b6b bold __readonly__ was falsely rejected"
fi
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\naccess_mode: _full_\n"
'
assert_gate_rejects "#33b6c italic _full_ conflict is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "conflicting access_mode"
restore mark.md

# --- #33c3: F31 claude-3-5-sonnet model ID rejected; gemini-project/gemini-cli allowed ---
protect mark.md
safe_mutate mark.md '
s = s + "\nUse claude-3-5-sonnet-20241022\n"
'
assert_gate_rejects "#33c3 claude-3-5-sonnet model ID is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "claude-3-5-sonnet-20241022"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\nSee gemini-project and gemini-cli docs.\n"
'
if run_isolated_gate >/dev/null; then
  ok "#33c4 non-model gemini-project and gemini-cli terms are accepted"
else
  bad "#33c4 non-model gemini-project/gemini-cli terms were falsely rejected"
fi
restore mark.md

# --- #33c5: M5 grok-code-fast-1 & gpt-oss-120b rejected; R2-6 prompt mentioning agent-cli.sh accepted ---
protect mark.md
safe_mutate mark.md '
s = s + "\nUse grok-code-fast-1\n"
'
assert_gate_rejects "#33c5a grok-code-fast-1 model ID is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "grok-code-fast-1"
restore mark.md
protect mark.md
safe_mutate mark.md '
s = s + "\nUse gpt-oss-120b\n"
'
assert_gate_rejects "#33c5b gpt-oss-120b model ID is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "gpt-oss-120b"
restore mark.md
protect mark.md
safe_mutate mark.md '
import re
s, n = re.subn(r"(bash ~/\.claude/agents/tools/agent-cli\.sh mark )\"[^\"]+\"", "\\1\"Please review agent-cli.sh examples\"", s, count=1)
assert n == 1, "expected canonical mark prompt"
'
if run_isolated_gate >/dev/null; then
  ok "#33c6 prompt mentioning agent-cli.sh is accepted (R2-6)"
else
  bad "#33c6 prompt mentioning agent-cli.sh was falsely rejected"
fi
restore mark.md

# --- #34: merge conflict marker detection ---
protect mark.md
safe_mutate mark.md '
s = s + "\n<<<<<<< HEAD\nconflict\n=======\n>>>>>>> main\n"
'
assert_gate_rejects "#34 merge conflict marker in mark.md is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "merge conflict marker"
restore mark.md

# --- #34b: 8-char merge conflict marker detection ---
protect mark.md
safe_mutate mark.md '
s = s + "\n<<<<<<<< HEAD\nconflict\n========\n>>>>>>>> main\n"
'
assert_gate_rejects "#34b 8-char merge conflict marker in mark.md is rejected" \
  "prompt-route: mark.md" "$WORK/docs/agent-output-contract.md" "merge conflict marker"
restore mark.md

# --- #34c: symlinked file in scripts/ rejected without dereferencing (N1) ---
ln -s /dev/null "$WORK/scripts/_probe_link.sh" || exit 2
assert_gate_rejects "#34c symlinked file in scripts/ is rejected without dereferencing" \
  "scripts/_probe_link.sh" "$WORK/docs/agent-output-contract.md" "symlink not allowed"
rm -f -- "$WORK/scripts/_probe_link.sh"

# --- positive control: both isolated copy and real tree must pass ---
pos_iso_rc=0; pos_real_rc=0
run_isolated_gate >/dev/null || pos_iso_rc=$?
"$TEST_BASH" "$REPO_ROOT/tests/guardrails.sh" --strict >/dev/null 2>&1 || pos_real_rc=$?
if [[ "$pos_iso_rc" -eq 0 && "$pos_real_rc" -eq 0 ]]; then
  ok "positive control: isolated copy and real tree pass the gate"
else
  bad "positive control: isolated_rc=$pos_iso_rc real_rc=$pos_real_rc"
fi

echo
echo "==> result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
