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

run_isolated_gate() {
  env -i PATH="$PATH" HOME="$FAKE_HOME" TMPDIR="$TMPD" \
    OUTPUT_CONTRACT="${1:-$WORK/docs/agent-output-contract.md}" \
    bash "$WORK/tests/guardrails.sh" --strict 2>&1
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

# --- positive control: both isolated copy and real tree must pass ---
pos_iso_rc=0; pos_real_rc=0
run_isolated_gate >/dev/null || pos_iso_rc=$?
bash "$REPO_ROOT/tests/guardrails.sh" --strict >/dev/null 2>&1 || pos_real_rc=$?
if [[ "$pos_iso_rc" -eq 0 && "$pos_real_rc" -eq 0 ]]; then
  ok "positive control: isolated copy and real tree pass the gate"
else
  bad "positive control: isolated_rc=$pos_iso_rc real_rc=$pos_real_rc"
fi

echo
echo "==> result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
