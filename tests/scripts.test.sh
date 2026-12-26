#!/usr/bin/env bash
#
# scripts.test.sh — end-to-end tests for scripts/sync-codex-mirror.sh,
# tools/pin-clis.sh, and scripts/live-cli-smoke.sh offline & isolated-fleet contract (F14/F19/F21/F27/F31).
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2
SYNC_SCRIPT="$REPO_ROOT/scripts/sync-codex-mirror.sh"
PIN_SCRIPT="$REPO_ROOT/tools/pin-clis.sh"
SMOKE_SCRIPT="$REPO_ROOT/scripts/live-cli-smoke.sh"
TEST_BASH="${RUNNER_BASH:-${BASH:-/bin/bash}}"

TMPD="$(mktemp -d)" || { echo "FATAL: mktemp -d failed" >&2; exit 2; }
[[ -n "$TMPD" && -d "$TMPD" ]] || { echo "FATAL: invalid TMPD" >&2; exit 2; }
mkdir -p "${HOME}/.cache" || exit 2
SHIM_ROOT="$(mktemp -d "${HOME}/.cache/fleet-scripts-test.XXXXXX")" || exit 2
chmod 700 "$SHIM_ROOT" || exit 2
UNTRUSTED_TMP=""
CONC_PIDS=""
_CLEANUP_DONE=0

cleanup() {
  local pid
  [[ "$_CLEANUP_DONE" -eq 1 ]] && return 0
  _CLEANUP_DONE=1
  for pid in $CONC_PIDS; do
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  CONC_PIDS=""
  chmod -R u+rwx "$TMPD" "$SHIM_ROOT" 2>/dev/null || true
  rm -rf -- "$TMPD" "$SHIM_ROOT"
  if [[ -n "$UNTRUSTED_TMP" ]]; then
    rm -rf -- "$UNTRUSTED_TMP"
  fi
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

PASS=0
FAIL=0
SKIP=0
ok()   { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1" >&2; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP  %s\n' "$1"; }

TOML_PY=""
for cand in /usr/local/bin/python3 /opt/homebrew/bin/python3 /usr/bin/python3; do
  if [[ -x "$cand" ]] && "$cand" -I -B -c 'import tomllib' >/dev/null 2>&1; then
    TOML_PY="$cand"
    break
  fi
done
if [[ -z "$TOML_PY" ]]; then
  echo "FATAL: Python 3.11+ with tomllib required for scripts.test.sh" >&2
  exit 2
fi

file_mode() {
  python3 -I -B -c 'import os, stat, sys; print(f"{stat.S_IMODE(os.stat(sys.argv[1]).st_mode):o}")' "$1"
}

count_matches() {
  local dir="$1" pat="$2" out rc=0
  out="$(find "$dir" -name "$pat")" || rc=$?
  [[ "$rc" -eq 0 ]] || return 1
  if [[ -z "$out" ]]; then
    printf '0\n'
  else
    printf '%s\n' "$out" | wc -l | tr -d ' '
  fi
}

echo "==> scripts/sync-codex-mirror.sh tests"

MIR_HOME="$TMPD/mir-home"
MIR_DIR="$TMPD/codex-agents"
mkdir -p "$MIR_HOME" || exit 2
MIR_ENV=(env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$MIR_DIR")

# Invalid arguments must exit 2 without creating or mutating mirror dir.
bad_args_ok=1
for pair in "--help" "--chek" "--check extra"; do
  rc=0
  if [[ "$pair" == "--check extra" ]]; then
    "${MIR_ENV[@]}" "$TEST_BASH" "$SYNC_SCRIPT" --check extra >/dev/null 2>&1 || rc=$?
  else
    "${MIR_ENV[@]}" "$TEST_BASH" "$SYNC_SCRIPT" "$pair" >/dev/null 2>&1 || rc=$?
  fi
  if [[ "$rc" -ne 2 || -e "$MIR_DIR" ]]; then
    bad_args_ok=0
  fi
done
[[ "$bad_args_ok" -eq 1 ]] && ok "sync-codex-mirror rejects invalid args without touching mirror dir" \
                           || bad "sync-codex-mirror invalid args check failed"

# Missing mirror dir: --check exits 1 (not false green).
rc=0
"${MIR_ENV[@]}" "$TEST_BASH" "$SYNC_SCRIPT" --check >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 ]] && ok "sync-codex-mirror --check exits 1 when mirror dir missing" \
                  || bad "sync-codex-mirror --check missing dir returned rc=$rc (want 1)"

# Full write, --check pass, and idempotent re-sync.
sync1_out=""
sync1_rc=0
sync1_out="$("${MIR_ENV[@]}" "$TEST_BASH" "$SYNC_SCRIPT" 2>&1)" || sync1_rc=$?
chk1_rc=0
"${MIR_ENV[@]}" "$TEST_BASH" "$SYNC_SCRIPT" --check >/dev/null 2>&1 || chk1_rc=$?
sync2_out=""
sync2_rc=0
sync2_out="$("${MIR_ENV[@]}" "$TEST_BASH" "$SYNC_SCRIPT" 2>&1)" || sync2_rc=$?
if [[ "$sync1_rc" -eq 0 && "$chk1_rc" -eq 0 && "$sync2_rc" -eq 0 && "$sync2_out" == *"0 regenerated, 0 pruned"* ]]; then
  ok "sync-codex-mirror generates mirrors, --check passes, re-sync is idempotent"
else
  bad "sync-codex-mirror lifecycle failed (s1=$sync1_rc c1=$chk1_rc s2=$sync2_rc out=[$sync2_out] first=[$sync1_out])"
fi

# F27: review_cli roles carry sandbox_mode = "read-only"; write roles omit it.
if "$TOML_PY" -I -B - "$MIR_DIR" <<'PY'
import pathlib, sys, tomllib
d = pathlib.Path(sys.argv[1])
for role in ("mark", "octavion", "atia"):
    raw = (d / f"{role}.toml").read_bytes()
    assert raw.split(b"\n", 1)[0] == b"# managed-by: sync-codex-mirror.sh v2"
    doc = tomllib.loads(raw.decode("utf-8"))
    assert set(doc) == {"name", "description", "sandbox_mode", "developer_instructions"}, f"{role}: {set(doc)}"
    assert doc["sandbox_mode"] == "read-only", f"{role}: {doc.get('sandbox_mode')!r}"
for role in ("anthory", "posca", "vorenus"):
    raw = (d / f"{role}.toml").read_bytes()
    assert raw.split(b"\n", 1)[0] == b"# managed-by: sync-codex-mirror.sh v2"
    doc = tomllib.loads(raw.decode("utf-8"))
    assert set(doc) == {"name", "description", "developer_instructions"}, f"{role}: {set(doc)}"
    assert "sandbox_mode" not in doc, f"{role} unexpectedly has sandbox_mode"
PY
then
  ok "F27: review_cli mirrors emit sandbox_mode='read-only'; write roles omit it"
else
  bad "F27: sandbox_mode TOML verification failed"
fi

# Mode 0600 preservation across regeneration (must genuinely rewrite stale content).
chmod 600 "$MIR_DIR/mark.toml" || exit 2
printf '# managed-by: sync-codex-mirror.sh v2\nname = "mark"\ndescription = "old"\ndeveloper_instructions = "old"\n' > "$MIR_DIR/mark.toml"
chmod 600 "$MIR_DIR/mark.toml" || exit 2
cp "$MIR_DIR/mark.toml" "$TMPD/mark.stale.ref" || exit 2
rc=0
"${MIR_ENV[@]}" "$TEST_BASH" "$SYNC_SCRIPT" >/dev/null 2>&1 || rc=$?
chk_m=0
"${MIR_ENV[@]}" "$TEST_BASH" "$SYNC_SCRIPT" --check >/dev/null 2>&1 || chk_m=$?
if [[ "$rc" -eq 0 && "$chk_m" -eq 0 && "$(file_mode "$MIR_DIR/mark.toml")" == "600" ]] \
   && ! cmp -s "$TMPD/mark.stale.ref" "$MIR_DIR/mark.toml" \
   && grep -q '^sandbox_mode = "read-only"$' "$MIR_DIR/mark.toml"; then
  ok "sync-codex-mirror regenerates stale content, passes --check, and preserves 0600 mode"
else
  bad "sync-codex-mirror 0600 preservation failed (rc=$rc chk=$chk_m mode=$(file_mode "$MIR_DIR/mark.toml"))"
fi

# Unmanaged file preserved; managed v2 & legacy v1 orphans reported & pruned.
V1_NOTE='> **Codex runtime note (generated by sync-codex-mirror.sh).** This agent is mirrored from a Claude Code definition. The Claude Code hooks it mentions — the Bash gate (`restrict-bash-by-agent.sh`), the mutator write gate (`restrict-mutator-write.sh`), the `_xixi` write gate and clipboard copy (`xixi/restrict-write.sh`, `xixi/copy-on-write.sh`), and approval records — are NOT installed in Codex. Nothing below is enforced by a hook here: treat every tool, path, and write restriction as a rule you must follow yourself, and never claim that a hook blocked, allowed, or delivered anything. Where the text says output is copied to the clipboard automatically, it is not: print the full result and say it was not copied.'
printf 'name = "manual"\ndescription = "keep"\ndeveloper_instructions = "keep"\n' > "$MIR_DIR/manual.toml"
cp "$MIR_DIR/manual.toml" "$TMPD/manual.ref" || exit 2
printf '# managed-by: sync-codex-mirror.sh v2\nname = "oldv2"\ndescription = "x"\ndeveloper_instructions = "x"\n' > "$MIR_DIR/oldv2.toml"
printf "name = \"oldv1\"\ndescription = '''\nx\n'''\ndeveloper_instructions = '''\n%s\n\nbody\n'''\n" "$V1_NOTE" > "$MIR_DIR/oldv1.toml"
chk_orp=""
chk_orp_rc=0
chk_orp="$("${MIR_ENV[@]}" "$TEST_BASH" "$SYNC_SCRIPT" --check 2>&1)" || chk_orp_rc=$?
pr_rc=0
"${MIR_ENV[@]}" "$TEST_BASH" "$SYNC_SCRIPT" >/dev/null 2>&1 || pr_rc=$?
if [[ "$chk_orp_rc" -eq 1 && "$chk_orp" == *"ORPHAN oldv1"* && "$chk_orp" == *"ORPHAN oldv2"* \
   && "$pr_rc" -eq 0 && ! -e "$MIR_DIR/oldv1.toml" && ! -e "$MIR_DIR/oldv2.toml" \
   && -f "$MIR_DIR/manual.toml" ]] && cmp -s "$TMPD/manual.ref" "$MIR_DIR/manual.toml"; then
  ok "sync-codex-mirror reports/prunes managed v1+v2 orphans and preserves unmanaged TOML"
else
  bad "sync-codex-mirror orphan/unmanaged test failed (chk=$chk_orp_rc pr=$pr_rc out=[$chk_orp])"
fi

# H5: headerless TOML carrying CURRENT_CODEX_NOTE plus sandbox_mode must stay UNMANAGED.
CUR_NOTE='> **Codex runtime note (generated by sync-codex-mirror.sh).** This agent is mirrored from a Claude Code definition. The Claude Code hooks it mentions — the Bash gate (`restrict-bash-by-agent.sh`) and the write self-protection gate (`restrict-mutator-write.sh`) — are NOT installed in Codex. Nothing below is enforced by a hook here: treat every tool, path, and write restriction as a rule you must follow yourself, and never claim that a hook blocked or allowed anything.'
H5_DIR="$TMPD/h5-mir"
mkdir -p "$H5_DIR" || exit 2
printf "name = \"custom-ro\"\ndescription = '''\nuser\n'''\nsandbox_mode = \"read-only\"\ndeveloper_instructions = '''\n%s\n\ncustom body\n'''\n" "$CUR_NOTE" > "$H5_DIR/custom-ro.toml" || exit 2
printf "name = \"custom-bad\"\ndescription = '''\nuser\n'''\nsandbox_mode = 123\ndeveloper_instructions = '''\n%s\n\ncustom body\n'''\n" "$CUR_NOTE" > "$H5_DIR/custom-bad.toml" || exit 2
cp "$H5_DIR/custom-ro.toml" "$TMPD/custom-ro.ref" || exit 2
cp "$H5_DIR/custom-bad.toml" "$TMPD/custom-bad.ref" || exit 2
h5_sync_rc=0
env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$H5_DIR" "$TEST_BASH" "$SYNC_SCRIPT" >/dev/null 2>&1 || h5_sync_rc=$?
# Also collide with active role mark.toml — must abort exit 2 without touching bytes.
H5_COL="$TMPD/h5-col"
mkdir -p "$H5_COL" || exit 2
printf "name = \"mark\"\ndescription = '''\nuser\n'''\nsandbox_mode = \"read-only\"\ndeveloper_instructions = '''\n%s\n\nhand edited\n'''\n" "$CUR_NOTE" > "$H5_COL/mark.toml" || exit 2
cp "$H5_COL/mark.toml" "$TMPD/h5-mark.ref" || exit 2
h5_col_rc=0
env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$H5_COL" "$TEST_BASH" "$SYNC_SCRIPT" >/dev/null 2>&1 || h5_col_rc=$?
if [[ "$h5_sync_rc" -eq 0 && "$h5_col_rc" -eq 2 ]] \
   && cmp -s "$TMPD/custom-ro.ref" "$H5_DIR/custom-ro.toml" \
   && cmp -s "$TMPD/custom-bad.ref" "$H5_DIR/custom-bad.toml" \
   && cmp -s "$TMPD/h5-mark.ref" "$H5_COL/mark.toml"; then
  ok "H5: headerless sandbox_mode TOMLs remain unmanaged (never pruned or overwritten)"
else
  bad "H5: headerless sandbox_mode ownership failed (sync=$h5_sync_rc col=$h5_col_rc)"
fi

# Symlinked mirror directory refused with exit 2.
SYM_MIR="$TMPD/sym-mir"
ln -s "$MIR_DIR" "$SYM_MIR" || exit 2
rc=0
env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$SYM_MIR" "$TEST_BASH" "$SYNC_SCRIPT" --check >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 2 ]] && ok "sync-codex-mirror refuses symlinked mirror directory" \
                  || bad "sync-codex-mirror symlinked dir returned rc=$rc (want 2)"

# Isolated YAML edge-case fleet (folded final line, literal block, no trailing newline, negative cases).
make_yaml_fleet() {
  local dst="$1" contract_body="$2" role_file="$3" role_body="$4"
  rm -rf -- "$dst"
  mkdir -p "$dst/scripts" "$dst/hooks/lib/py" "$dst/config" || exit 2
  cp "$SYNC_SCRIPT" "$dst/scripts/sync-codex-mirror.sh" && chmod +x "$dst/scripts/sync-codex-mirror.sh" || exit 2
  cp "$REPO_ROOT/hooks/lib/py/policy.py" "$dst/hooks/lib/py/policy.py" || exit 2
  printf '%s' "$contract_body" > "$dst/config/agent-contract.tsv" || exit 2
  printf '%s' "$role_body" > "$dst/$role_file" || exit 2
}

YF="$TMPD/yaml-fleet"
YMIR="$TMPD/yaml-mir"
# Folded description final line preserved + contract with no trailing newline.
make_yaml_fleet "$YF" \
  "alpha|Read, Grep, Glob, Bash|inherit|GO|review_cli" \
  "alpha.md" \
  $'---\nname: alpha\ndescription: >\n  line one.\n  line two.\n---\n# Body\n'
rc=0
env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$YMIR" "$TEST_BASH" "$YF/scripts/sync-codex-mirror.sh" >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 0 ]] && "$TOML_PY" -I -B -c '
import pathlib, sys, tomllib
doc = tomllib.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
assert doc["description"].strip() == "line one. line two.", repr(doc["description"])
assert doc["sandbox_mode"] == "read-only"
' "$YMIR/alpha.toml"; then
  ok "F19/F27: folded description keeps final line and no-trailing-newline contract parses"
else
  bad "F19/F27: folded description / EOF contract test failed (rc=$rc)"
fi

# Literal block description works.
make_yaml_fleet "$YF" \
  $'beta|Read, Grep, Glob, Bash|inherit|GO|review_cli\n' \
  "beta.md" \
  $'---\nname: beta\ndescription: |\n  first line\n  second line\n---\n# Body\n'
rc=0
env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$TMPD/yaml-mir-lit" "$TEST_BASH" "$YF/scripts/sync-codex-mirror.sh" >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 0 ]] && "$TOML_PY" -I -B -c '
import pathlib, sys, tomllib
doc = tomllib.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
assert doc["description"].strip() == "first line\nsecond line", repr(doc["description"])
' "$TMPD/yaml-mir-lit/beta.toml"; then
  ok "literal block description parses cleanly"
else
  bad "literal block description failed (rc=$rc)"
fi

# Negative YAML cases must exit 2 with the exact expected diagnostic and write nothing.
yaml_neg_case() {
  local label="$1" body="$2" want_diag="$3"
  rm -rf -- "$TMPD/yaml-neg"
  make_yaml_fleet "$YF" $'alpha|Read, Grep, Glob, Bash|inherit|GO|review_cli\n' "alpha.md" "$body"
  local yrc=0 yout=""
  yout="$(env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$TMPD/yaml-neg" "$TEST_BASH" "$YF/scripts/sync-codex-mirror.sh" 2>&1)" || yrc=$?
  local written=0 count_ok=1
  if [[ -d "$TMPD/yaml-neg" ]]; then
    written="$(count_matches "$TMPD/yaml-neg" '*.toml')" || count_ok=0
  fi
  if [[ "$yrc" -eq 2 && "$count_ok" -eq 1 && "$yout" == *"$want_diag"* && "$written" == "0" ]]; then
    ok "sync-codex-mirror rejects $label ($want_diag, 0 TOMLs written)"
  else
    bad "sync-codex-mirror $label failed (rc=$yrc count_ok=$count_ok written=$written want='$want_diag' out=[$yout])"
  fi
}
yaml_neg_case "empty folded description" $'---\nname: alpha\ndescription: >\n---\n# Body\n' "empty or missing frontmatter description"
yaml_neg_case "frontmatter name mismatch" $'---\nname: wrong\ndescription: hi\n---\n# Body\n' "frontmatter name 'wrong' != contract name 'alpha'"
yaml_neg_case "duplicate frontmatter key" $'---\nname: alpha\nname: alpha\ndescription: hi\n---\n# Body\n' "duplicate frontmatter key"
yaml_neg_case "TOML-invalid control char" $'---\nname: alpha\ndescription: hi\n---\n# Body\x07\n' "TOML-invalid control characters"

# Synthetic review_only and executor flags (F27 coverage for non-review_cli flags).
make_yaml_fleet "$YF" $'roonly|Read, Grep|inherit|GO|review_only\n' "roonly.md" $'---\nname: roonly\ndescription: ro\n---\n# Body\n'
ro_rc=0
env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$TMPD/yaml-roonly" "$TEST_BASH" "$YF/scripts/sync-codex-mirror.sh" >/dev/null 2>&1 || ro_rc=$?
make_yaml_fleet "$YF" $'execr|Read, Write, Edit, Bash|inherit|GO|executor\n' "execr.md" $'---\nname: execr\ndescription: ex\n---\n# Body\n'
ex_rc=0
env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$TMPD/yaml-execr" "$TEST_BASH" "$YF/scripts/sync-codex-mirror.sh" >/dev/null 2>&1 || ex_rc=$?
if [[ "$ro_rc" -eq 0 && "$ex_rc" -eq 0 ]] && "$TOML_PY" -I -B - "$TMPD/yaml-roonly/roonly.toml" "$TMPD/yaml-execr/execr.toml" <<'PY'
import pathlib, sys, tomllib
ro = tomllib.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
ex = tomllib.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
assert ro.get("sandbox_mode") == "read-only"
assert "sandbox_mode" not in ex
PY
then
  ok "F27: synthetic review_only emits sandbox_mode='read-only' and executor omits it"
else
  bad "F27: synthetic flag check failed (ro_rc=$ro_rc ex_rc=$ex_rc)"
fi

# F19: case-variant managed mirror rename leaves only exact target casing, and preserves 0640 mode.
CASE_MIR="$TMPD/case-mir"
mkdir -p "$CASE_MIR" || exit 2
make_yaml_fleet "$YF" $'mark|Read, Grep, Glob, Bash|inherit|GO|review_cli\n' "mark.md" $'---\nname: mark\ndescription: m\n---\n# Body\n'
printf '# managed-by: sync-codex-mirror.sh v2\nname = "mark"\ndescription = "old"\nsandbox_mode = "read-only"\ndeveloper_instructions = "old"\n' > "$CASE_MIR/MARK.toml"
chmod 640 "$CASE_MIR/MARK.toml"
cv_rc=0
cv_chk_rc=0
env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$CASE_MIR" "$TEST_BASH" "$YF/scripts/sync-codex-mirror.sh" >/dev/null 2>&1 || cv_rc=$?
env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" CODEX_AGENTS_DIR="$CASE_MIR" "$TEST_BASH" "$YF/scripts/sync-codex-mirror.sh" --check >/dev/null 2>&1 || cv_chk_rc=$?
if [[ "$cv_rc" -eq 0 && "$cv_chk_rc" -eq 0 ]] && "$TOML_PY" -I -B - "$CASE_MIR" <<'PY'
import os, stat, sys
entries = sorted(os.listdir(sys.argv[1]))
assert entries == ["mark.toml"], f"unexpected entries: {entries!r}"
mode = stat.S_IMODE(os.lstat(os.path.join(sys.argv[1], "mark.toml")).st_mode)
assert mode == 0o640, f"expected 0640, got {oct(mode)}"
PY
then
  ok "F19: case-variant managed mirror renames to exact case and preserves 0640 mode"
else
  bad "F19: case-variant/0640 mirror test failed (cv_rc=$cv_rc cv_chk_rc=$cv_chk_rc)"
fi

# B3-M6 / B2-H4..H6/M5/L1 / R2-B2-F10..F16 / R2-B3-F08,F09: transactional fault-injection tests
if "$TOML_PY" -I -B - "$YF/scripts/sync-codex-mirror.sh" "$TMPD" <<'PY'
import errno, io, os, re, shutil, signal, stat, sys
from unittest import mock

sync_sh, tmpd = sys.argv[1], sys.argv[2]
with open(sync_sh, encoding="utf-8") as fh:
    script = fh.read()
m = re.search(r"<<'PY'\n(.*)\nPY\s*$", script, re.S)
assert m, "could not extract embedded Python from sync-codex-mirror.sh"
py_src = m.group(1)

def run_sync(fleet_dir, mirror_dir, contract_path, check_flag="0"):
    ns = {"__name__": "__main__"}
    err_buf = io.StringIO()
    out_buf = io.StringIO()
    with mock.patch.object(sys, "argv", ["sync", fleet_dir, mirror_dir, contract_path, check_flag]), \
         mock.patch.object(sys, "stderr", err_buf), \
         mock.patch.object(sys, "stdout", out_buf):
        try:
            exec(compile(py_src, sync_sh, "exec"), ns)
            return 0, out_buf.getvalue(), err_buf.getvalue()
        except SystemExit as exc:
            code = exc.code if isinstance(exc.code, int) else 1
            return code, out_buf.getvalue(), err_buf.getvalue()

def make_fleet(name, roles):
    fd = os.path.join(tmpd, name)
    os.makedirs(fd, exist_ok=True)
    src_py = os.path.join(os.path.dirname(os.path.dirname(sync_sh)), "hooks", "lib", "py")
    shutil.copytree(src_py, os.path.join(fd, "hooks", "lib", "py"), dirs_exist_ok=True)
    contract = os.path.join(fd, "agent-contract.tsv")
    lines = []
    for role, flag in roles:
        with open(os.path.join(fd, f"{role}.md"), "w", encoding="utf-8") as fh:
            fh.write(f"---\nname: {role}\ndescription: d\n---\n# {role}\n")
        lines.append(f"{role}|Read, Grep, Glob, Bash|inherit|GO|{flag}\n")
    with open(contract, "w", encoding="utf-8") as fh:
        fh.writelines(lines)
    return fd, contract

def is_case_insensitive_dir(path):
    a = os.path.join(path, ".case-probe-a")
    b = os.path.join(path, ".CASE-PROBE-A")
    with open(a, "wb") as fh:
        fh.write(b"1")
    ci = os.path.exists(b)
    os.unlink(a)
    return ci

old_mark = '# managed-by: sync-codex-mirror.sh v2\nname = "mark"\ndescription = "old"\nsandbox_mode = "read-only"\ndeveloper_instructions = "OLD"\n'.encode()
orig_open = os.open
orig_link = os.link
orig_unlink = os.unlink
orig_rename = os.rename
orig_signal = signal.signal

# 1. R2-B2-F11 & R2-B3-F08: persistent ENOSPC on BOTH case-variant AND same-name replacement (zero O_CREAT in rollback).
for label, fname in (("case-variant", "MARK.toml"), ("same-name", "mark.toml")):
    fd1, c1 = make_fleet(f"tx-enospc-{label}", [("mark", "review_cli"), ("posca", "executor")])
    mir1 = os.path.join(tmpd, f"mir-enospc-{label}")
    os.makedirs(mir1)
    orig_path = os.path.join(mir1, fname)
    with open(orig_path, "wb") as fh:
        fh.write(old_mark)
    os.chmod(orig_path, 0o640)
    orig_st = os.lstat(orig_path)
    orig_id = (orig_st.st_dev, orig_st.st_ino)
    events = []
    fault_active = [False]
    def tracked_link(src, dst, src_dir_fd=None, dst_dir_fd=None):
        res = orig_link(src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd)
        if dst == "mark.toml" and src.startswith(".stg."):
            events.append("publish-mark")
        return res
    def persistent_enospc_open(path, flags, mode=0o777, dir_fd=None):
        if isinstance(path, str) and path.startswith(".stg.") and (flags & os.O_CREAT):
            if "publish-mark" in events:
                fault_active[0] = True
                events.append("enospc")
                raise OSError(errno.ENOSPC, "No space left on device")
        if fault_active[0] and (flags & os.O_CREAT):
            raise AssertionError(f"rollback attempted fresh allocation: {path!r}")
        return orig_open(path, flags, mode, dir_fd=dir_fd) if dir_fd is not None else orig_open(path, flags, mode)
    with mock.patch.object(os, "link", side_effect=tracked_link), \
         mock.patch.object(os, "open", side_effect=persistent_enospc_open):
        rc1, _o1, err1 = run_sync(fd1, mir1, c1)
    assert events == ["publish-mark", "enospc"], f"{label}: wrong event order {events!r}"
    assert rc1 == 2 and "No space left on device" in err1 and "rolled back" in err1, f"{label}: rc={rc1} err={err1!r}"
    assert sorted(os.listdir(mir1)) == [fname], f"{label}: {os.listdir(mir1)!r}"
    cur_st = os.lstat(orig_path)
    assert (cur_st.st_dev, cur_st.st_ino) == orig_id, f"{label}: original inode lost!"
    assert open(orig_path, "rb").read() == old_mark
    assert stat.S_IMODE(cur_st.st_mode) == 0o640

# 2. R2-B2-F12: concurrent edit to same-name mark.toml & orphan right before backup rename preserved intact.
fd2, c2 = make_fleet("tx-inplace", [("mark", "review_cli")])
mir2 = os.path.join(tmpd, "mir-inplace")
os.makedirs(mir2)
m2_path = os.path.join(mir2, "mark.toml")
with open(m2_path, "wb") as fh:
    fh.write(old_mark)
os.chmod(m2_path, 0o640)
orphan2_path = os.path.join(mir2, "old-orphan.toml")
with open(orphan2_path, "wb") as fh:
    fh.write(old_mark)
mutated = b"UNMANAGED USER EDIT\n"
did_mutate = [False]
def mutate_before_rename(src, dst, src_dir_fd=None, dst_dir_fd=None):
    if not did_mutate[0] and src == "mark.toml" and dst.startswith(".bak."):
        did_mutate[0] = True
        with open(m2_path, "wb") as fh:
            fh.write(mutated)
    return orig_rename(src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd)
with mock.patch.object(os, "rename", side_effect=mutate_before_rename):
    rc2, _o2, err2 = run_sync(fd2, mir2, c2)
assert rc2 == 2 and did_mutate[0] and "changed concurrently" in err2, f"rc={rc2} err={err2!r}"
assert sorted(os.listdir(mir2)) == ["mark.toml", "old-orphan.toml"]
assert open(m2_path, "rb").read() == mutated, "concurrent mark.toml edit lost!"
assert open(orphan2_path, "rb").read() == old_mark

fd2b, c2b = make_fleet("tx-orphan-race", [("mark", "review_cli")])
mir2b = os.path.join(tmpd, "mir-orphan-race")
os.makedirs(mir2b)
o2b_path = os.path.join(mir2b, "stale.toml")
with open(o2b_path, "wb") as fh:
    fh.write(old_mark)
mut_orphan = b"CONCURRENT ORPHAN EDIT\n"
did_mut_o = [False]
def mutate_orphan_before_rename(src, dst, src_dir_fd=None, dst_dir_fd=None):
    if not did_mut_o[0] and src == "stale.toml" and dst.startswith(".bak."):
        did_mut_o[0] = True
        with open(o2b_path, "wb") as fh:
            fh.write(mut_orphan)
    return orig_rename(src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd)
with mock.patch.object(os, "rename", side_effect=mutate_orphan_before_rename):
    rc2b, _o2b, err2b = run_sync(fd2b, mir2b, c2b)
assert rc2b == 2 and did_mut_o[0] and "changed concurrently" in err2b, f"rc={rc2b} err={err2b!r}"
assert open(o2b_path, "rb").read() == mut_orphan, "concurrent orphan edit lost!"

# 3. R2-B3-F09: concurrent unmanaged mark.toml appearing after case-backup rename.
fd3, c3 = make_fleet("tx-race-dest", [("mark", "review_cli")])
mir3 = os.path.join(tmpd, "mir-race-dest")
os.makedirs(mir3)
with open(os.path.join(mir3, "MARK.toml"), "wb") as fh:
    fh.write(old_mark)
unmanaged_dest = b"# unmanaged\n"
ci_fs = is_case_insensitive_dir(mir3)
def race_create_dest(src, dst, src_dir_fd=None, dst_dir_fd=None):
    res = orig_rename(src, dst, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd)
    if src == "MARK.toml" and dst.startswith(".bak."):
        with open(os.path.join(mir3, "mark.toml"), "wb") as fh:
            fh.write(unmanaged_dest)
    return res
with mock.patch.object(os, "rename", side_effect=race_create_dest):
    rc3, _o3, err3 = run_sync(fd3, mir3, c3)
assert rc3 == 2, f"expected rc=2 on concurrent dest creation, got {rc3}"
assert open(os.path.join(mir3, "mark.toml"), "rb").read() == unmanaged_dest
inv3 = sorted(os.listdir(mir3))
if ci_fs:
    baks3 = [n for n in inv3 if n.startswith(".bak.")]
    assert len(baks3) == 1 and inv3 == sorted(["mark.toml", baks3[0]]), f"unexpected CI inventory: {inv3!r}"
    assert open(os.path.join(mir3, baks3[0]), "rb").read() == old_mark
    assert "INCOMPLETE" in err3, f"expected incomplete rollback diagnostic on CI FS: {err3!r}"
else:
    assert inv3 == ["MARK.toml", "mark.toml"], f"unexpected CS inventory: {inv3!r}"
    assert open(os.path.join(mir3, "MARK.toml"), "rb").read() == old_mark
    assert "rolled back" in err3, f"expected clean rollback diagnostic on CS FS: {err3!r}"

# 4. R2-B3-F08: hard-linked managed orphan sharing inode with active mirror is refused with exact diagnostic.
fd4, c4 = make_fleet("tx-hl-orphan", [("mark", "review_cli")])
mir4 = os.path.join(tmpd, "mir-hl-orphan")
os.makedirs(mir4)
with open(os.path.join(mir4, "mark.toml"), "wb") as fh:
    fh.write(old_mark)
os.link(os.path.join(mir4, "mark.toml"), os.path.join(mir4, "orphan.toml"))
rc4, _o4, err4 = run_sync(fd4, mir4, c4)
assert rc4 == 2 and "hard-linked" in err4 and "sharing inode" in err4, f"rc={rc4} err={err4!r}"
assert sorted(os.listdir(mir4)) == ["mark.toml", "orphan.toml"]

# 5. R2-B2-F10: unlink(stg_name) fails after os.link() -> publication IS still journaled & rolled back.
fd5, c5 = make_fleet("tx-unlink-fail", [("mark", "review_cli")])
mir5 = os.path.join(tmpd, "mir-unlink-fail")
os.makedirs(mir5)
with open(os.path.join(mir5, "mark.toml"), "wb") as fh:
    fh.write(old_mark)
fail_stg = [None]
def fail_stg_unlink(path, dir_fd=None):
    if isinstance(path, str) and path.startswith(".stg."):
        fail_stg[0] = path
        raise OSError(errno.EIO, "injected staging unlink failure")
    return orig_unlink(path, dir_fd=dir_fd) if dir_fd is not None else orig_unlink(path)
with mock.patch.object(os, "unlink", side_effect=fail_stg_unlink):
    rc5, _o5, err5 = run_sync(fd5, mir5, c5)
assert rc5 == 2 and fail_stg[0] is not None and "INCOMPLETE" in err5 and "staging" in err5, f"rc={rc5} err={err5!r}"
assert open(os.path.join(mir5, "mark.toml"), "rb").read() == old_mark, "original mark.toml not restored after staging unlink failure!"

# 6. R2-B2-F13: same-inode user edit during rollback, missing destination, and tampered backup all report INCOMPLETE.
fd6, c6 = make_fleet("tx-rb-edit", [("mark", "review_cli"), ("posca", "executor")])
mir6 = os.path.join(tmpd, "mir-rb-edit")
os.makedirs(mir6)
with open(os.path.join(mir6, "mark.toml"), "wb") as fh:
    fh.write(old_mark)
user_edit6 = b"SAME-INODE USER EDIT\n"
did_edit6 = [False]
def edit_then_fail_posca(path, flags, mode=0o777, dir_fd=None):
    if not did_edit6[0] and isinstance(path, str) and path.startswith(".stg.") and (flags & os.O_CREAT):
        if os.path.exists(os.path.join(mir6, "mark.toml")) and open(os.path.join(mir6, "mark.toml"), "rb").read() != old_mark:
            did_edit6[0] = True
            with open(os.path.join(mir6, "mark.toml"), "wb") as fh:
                fh.write(user_edit6)
            raise OSError(errno.EIO, "fail second role")
    return orig_open(path, flags, mode, dir_fd=dir_fd) if dir_fd is not None else orig_open(path, flags, mode)
with mock.patch.object(os, "open", side_effect=edit_then_fail_posca):
    rc6, _o6, err6 = run_sync(fd6, mir6, c6)
assert rc6 == 2 and did_edit6[0] and "INCOMPLETE" in err6, f"rc={rc6} err={err6!r}"
assert open(os.path.join(mir6, "mark.toml"), "rb").read() == user_edit6, "same-inode user edit discarded!"

# Missing installed destination before rollback:
fd6b, c6b = make_fleet("tx-rb-missing", [("mark", "review_cli"), ("posca", "executor")])
mir6b = os.path.join(tmpd, "mir-rb-missing")
os.makedirs(mir6b)
with open(os.path.join(mir6b, "mark.toml"), "wb") as fh:
    fh.write(old_mark)
did_rm6b = [False]
def rm_then_fail_posca(path, flags, mode=0o777, dir_fd=None):
    if not did_rm6b[0] and isinstance(path, str) and path.startswith(".stg.") and (flags & os.O_CREAT):
        if os.path.exists(os.path.join(mir6b, "mark.toml")) and open(os.path.join(mir6b, "mark.toml"), "rb").read() != old_mark:
            did_rm6b[0] = True
            os.unlink(os.path.join(mir6b, "mark.toml"))
            raise OSError(errno.EIO, "fail second role")
    return orig_open(path, flags, mode, dir_fd=dir_fd) if dir_fd is not None else orig_open(path, flags, mode)
with mock.patch.object(os, "open", side_effect=rm_then_fail_posca):
    rc6b, _o6b, err6b = run_sync(fd6b, mir6b, c6b)
assert rc6b == 2 and did_rm6b[0] and "INCOMPLETE" in err6b and "disappeared" in err6b, f"rc={rc6b} err={err6b!r}"

# Tampered retained backup before rollback:
fd6c, c6c = make_fleet("tx-rb-tamper", [("mark", "review_cli"), ("posca", "executor")])
mir6c = os.path.join(tmpd, "mir-rb-tamper")
os.makedirs(mir6c)
with open(os.path.join(mir6c, "mark.toml"), "wb") as fh:
    fh.write(old_mark)
did_t6c = [False]
def tamper_then_fail_posca(path, flags, mode=0o777, dir_fd=None):
    if not did_t6c[0] and isinstance(path, str) and path.startswith(".stg.") and (flags & os.O_CREAT):
        if os.path.exists(os.path.join(mir6c, "mark.toml")) and open(os.path.join(mir6c, "mark.toml"), "rb").read() != old_mark:
            did_t6c[0] = True
            for n in os.listdir(mir6c):
                if n.startswith(".bak."):
                    with open(os.path.join(mir6c, n), "wb") as fh:
                        fh.write(b"TAMPERED BACKUP")
            raise OSError(errno.EIO, "fail second role")
    return orig_open(path, flags, mode, dir_fd=dir_fd) if dir_fd is not None else orig_open(path, flags, mode)
with mock.patch.object(os, "open", side_effect=tamper_then_fail_posca):
    rc6c, _o6c, err6c = run_sync(fd6c, mir6c, c6c)
assert rc6c == 2 and did_t6c[0] and "INCOMPLETE" in err6c and "retained backup" in err6c, f"rc={rc6c} err={err6c!r}"

# 7. R2-B2-F14: SIGTERM during commit backup cleanup still finishes cleanup, restores handlers, reports signal.
fd7, c7 = make_fleet("tx-sig-cleanup", [("mark", "review_cli"), ("posca", "executor")])
mir7 = os.path.join(tmpd, "mir-sig-cleanup")
os.makedirs(mir7)
with open(os.path.join(mir7, "mark.toml"), "wb") as fh:
    fh.write(old_mark)
with open(os.path.join(mir7, "posca.toml"), "wb") as fh:
    fh.write(old_mark.replace(b'"mark"', b'"posca"'))
prev_int = signal.getsignal(signal.SIGINT)
prev_term = signal.getsignal(signal.SIGTERM)
prev_hup = signal.getsignal(signal.SIGHUP)
sent_cleanup_sig = [False]
def sig_during_bak_unlink(path, dir_fd=None):
    res = orig_unlink(path, dir_fd=dir_fd) if dir_fd is not None else orig_unlink(path)
    if not sent_cleanup_sig[0] and isinstance(path, str) and path.startswith(".bak."):
        sent_cleanup_sig[0] = True
        os.kill(os.getpid(), signal.SIGTERM)
    return res
with mock.patch.object(os, "unlink", side_effect=sig_during_bak_unlink):
    rc7, _o7, err7 = run_sync(fd7, mir7, c7)
assert sent_cleanup_sig[0] and rc7 == 143 and "post-commit cleanup" in err7, f"rc={rc7} err={err7!r}"
assert sorted(os.listdir(mir7)) == ["mark.toml", "posca.toml"], f"stranded backups: {os.listdir(mir7)!r}"
assert signal.getsignal(signal.SIGINT) == prev_int
assert signal.getsignal(signal.SIGTERM) == prev_term
assert signal.getsignal(signal.SIGHUP) == prev_hup

# 8. R2-B2-F15: byte-identical mirror with mode 0666 is STALE on --check and normalized on sync.
fd8, c8 = make_fleet("tx-mode-drift", [("mark", "review_cli")])
mir8 = os.path.join(tmpd, "mir-mode-drift")
os.makedirs(mir8)
rc8a, _o8a, _e8a = run_sync(fd8, mir8, c8)
assert rc8a == 0
os.chmod(os.path.join(mir8, "mark.toml"), 0o666)
rc8b, out8b, _e8b = run_sync(fd8, mir8, c8, check_flag="1")
assert rc8b == 1 and "STALE" in out8b, f"mode drift not detected: rc={rc8b} out={out8b!r}"
rc8c, _o8c, _e8c = run_sync(fd8, mir8, c8)
assert rc8c == 0 and stat.S_IMODE(os.lstat(os.path.join(mir8, "mark.toml")).st_mode) == 0o644
rc8d, _o8d, _e8d = run_sync(fd8, mir8, c8, check_flag="1")
assert rc8d == 0

# 9. R2-B2-F16: 240-byte managed orphan stem prunes cleanly using bounded backup basename.
fd9, c9 = make_fleet("tx-long-orphan", [("mark", "review_cli")])
mir9 = os.path.join(tmpd, "mir-long-orphan")
os.makedirs(mir9)
long_name = ("a" * 240) + ".toml"
with open(os.path.join(mir9, long_name), "wb") as fh:
    fh.write(old_mark)
rc9, _o9, err9 = run_sync(fd9, mir9, c9)
assert rc9 == 0, f"long orphan prune failed: rc={rc9} err={err9!r}"
assert sorted(os.listdir(mir9)) == ["mark.toml"]
PY
then
  ok "B3-M6 / R2-B2-F10..F16: transactional mirror rollback (ENOSPC zero-alloc, staging unlink, races, tamper, cleanup SIGTERM, mode drift, 240B orphan)"
else
  bad "B3-M6 / R2-B2-F10..F16: transactional mirror fault-injection test failed"
fi

# B3-H1 / R2-B3-F14: extract and execute the ACTUAL trap definitions from all 6 test scripts.
if python3 -I -B - "$REPO_ROOT" "$TMPD" "$TEST_BASH" <<'PY'
import os, re, subprocess, sys
repo_root, tmpd, test_bash = sys.argv[1], sys.argv[2], sys.argv[3]
scripts = (
    "tests/grok-hooks-registration.test.sh",
    "tests/guardrails.sh",
    "tests/hook-e2e.test.sh",
    "tests/p1-bypass.test.sh",
    "tests/p3-gate-scope.test.sh",
    "tests/p3-lib-hardening.test.sh",
)
for rel in scripts:
    text = open(os.path.join(repo_root, rel), encoding="utf-8").read()
    m = re.search(r"((?:probe_dir=\"\"\n)?(?:_FIND_CLEANED=0|_CLEANED=0)\n.*?trap '.*?' TERM)", text, re.S)
    assert m, f"could not extract trap block from {rel}"
    snippet = m.group(1)
    if rel == "tests/guardrails.sh":
        assert "probe_dir" in snippet, "guardrails.sh cleanup missing probe_dir"
    probe = os.path.join(tmpd, "trap-" + os.path.basename(rel))
    with open(probe, "w", encoding="utf-8") as fh:
        fh.write(
            "#!/usr/bin/env bash\n"
            "set -uo pipefail\n"
            "TMPD='/stub/tmpd'\nTMP_ROOT='/stub/tmproot'\nfind_tmp='/stub/find'\n"
            "rm() { printf 'CLEANUP:%s\\n' \"$*\"; }\n"
            "chmod() { :; }\n"
            + snippet + "\n"
            "probe_dir='/stub/probe'\n"
            'kill "-$1" $$\n'
            "echo RESUMED\n"
        )
    os.chmod(probe, 0o755)
    for sig, want_rc in (("INT", 130), ("TERM", 143)):
        r = subprocess.run([test_bash, probe, sig], capture_output=True, text=True, timeout=5)
        lines = [ln for ln in r.stdout.splitlines() if ln]
        assert r.returncode == want_rc, f"{rel} {sig}: rc={r.returncode} want={want_rc} out={r.stdout!r} err={r.stderr!r}"
        assert "RESUMED" not in lines, f"{rel} {sig}: resumed after signal!"
        if rel == "tests/guardrails.sh":
            assert lines == ["CLEANUP:-f -- /stub/find", "CLEANUP:-rf -- /stub/probe"], f"{rel} {sig}: unexpected output {lines!r}"
        else:
            assert len(lines) == 1 and lines[0].startswith("CLEANUP:-rf -- /stub/"), f"{rel} {sig}: unexpected output {lines!r}"
PY
then
  ok "B3-H1 / R2-B3-F14: extracted real INT/TERM traps from all 6 test scripts exit 130/143 without resuming"
else
  bad "B3-H1 / R2-B3-F14: extracted trap verification failed"
fi

echo "==> tools/pin-clis.sh tests"

PIN_FLEET="$TMPD/pin-fleet"
mkdir -p "$PIN_FLEET/tools" "$PIN_FLEET/hooks/lib/py" "$PIN_FLEET/config" || exit 2
cp "$PIN_SCRIPT" "$PIN_FLEET/tools/pin-clis.sh" && chmod +x "$PIN_FLEET/tools/pin-clis.sh" || exit 2
cp "$REPO_ROOT/tools/agent-cli.sh" "$PIN_FLEET/tools/agent-cli.sh" && chmod +x "$PIN_FLEET/tools/agent-cli.sh" || exit 2
cp "$REPO_ROOT/hooks/lib/trusted-python.sh" "$PIN_FLEET/hooks/lib/trusted-python.sh" || exit 2
cp "$REPO_ROOT/hooks/lib/py/cli_dispatch.py" "$PIN_FLEET/hooks/lib/py/cli_dispatch.py" || exit 2
cp "$REPO_ROOT/hooks/lib/py/policy.py" "$PIN_FLEET/hooks/lib/py/policy.py" || exit 2
cp "$REPO_ROOT/config/agent-contract.tsv" "$PIN_FLEET/config/agent-contract.tsv" || exit 2
cp "$REPO_ROOT/config/cli-routes.tsv" "$PIN_FLEET/config/cli-routes.tsv" || exit 2

PIN_SHIMS="$SHIM_ROOT/pin"
mkdir -p "$PIN_SHIMS" && chmod 700 "$PIN_SHIMS" || exit 2
for b in agy codex grok; do
  printf '#!/bin/sh\necho %s\n' "$b" > "$PIN_SHIMS/$b" && chmod 755 "$PIN_SHIMS/$b" || exit 2
done

# Helper (#4, #19, #23, #39): run pin-clis.sh in an isolated env with controlled utility PATH.
run_pin_cmd() {
  local fleet="$1" shims="$2" out_f="$3" err_f="$4"
  shift 4
  env -i PATH="${shims}:/usr/bin:/bin" HOME="$MIR_HOME" TMPDIR="$TMPD" \
    "$TEST_BASH" "$fleet/tools/pin-clis.sh" "$@" >"$out_f" 2>"$err_f"
}

# Helper (#19, #34): assert rejection rc, diagnostic substring, unchanged manifest, zero leftovers.
assert_pin_reject() {
  local desc="$1" fleet="$2" shims="$3" want_rc="$4" want_err="$5"
  shift 5
  local pin_f="$fleet/tools/cli-sha256" snap="$TMPD/pin-reject.snap" had_pin=0
  local out_f="$TMPD/pin-reject.out" err_f="$TMPD/pin-reject.err" rc=0 left_ok=1 leftovers=""
  if [[ -f "$pin_f" && ! -L "$pin_f" ]]; then
    cp "$pin_f" "$snap" || exit 2
    had_pin=1
  fi
  run_pin_cmd "$fleet" "$shims" "$out_f" "$err_f" "$@" || rc=$?
  leftovers="$(count_matches "$fleet/tools" '.cli-sha256.*')" || left_ok=0
  local intact=1
  if [[ "$had_pin" -eq 1 ]]; then
    cmp -s "$snap" "$pin_f" || intact=0
  else
    [[ ! -e "$pin_f" && ! -L "$pin_f" ]] || intact=0
  fi
  local err_text=""
  err_text="$(cat "$err_f" 2>/dev/null || true)"
  if [[ "$rc" -eq "$want_rc" && "$left_ok" -eq 1 && "$leftovers" == "0" && "$intact" -eq 1 && "$err_text" == *"$want_err"* ]]; then
    ok "$desc"
  else
    bad "$desc (rc=$rc want=$want_rc intact=$intact leftovers=$leftovers err=[$err_text])"
  fi
}

# Helper (#14, #23): clone $PIN_FLEET with verified pin.ref and copy selected shims safely.
setup_pin_fixture() {
  local dest_fleet="$1" dest_shims="$2" b
  shift 2
  cp -R "$PIN_FLEET" "$dest_fleet" || exit 2
  cp "$TMPD/pin.ref" "$dest_fleet/tools/cli-sha256" || exit 2
  cmp -s "$TMPD/pin.ref" "$dest_fleet/tools/cli-sha256" || exit 2
  chmod 644 "$dest_fleet/tools/cli-sha256" || exit 2
  mkdir -p "$dest_shims" && chmod 700 "$dest_shims" || exit 2
  for b in "$@"; do
    cp "$PIN_SHIMS/$b" "$dest_shims/$b" || exit 2
    cmp -s "$PIN_SHIMS/$b" "$dest_shims/$b" || exit 2
    chmod 755 "$dest_shims/$b" || exit 2
  done
}

# Helper (#14, #23): append unique marker comment to a shim copy and keep executable mode.
mutate_shim() {
  local shim_path="$1" tag="$2"
  printf '# %s\n' "$tag" >> "$shim_path" || exit 2
  chmod 755 "$shim_path" || exit 2
}

# Helper (#39): confirm --resolve returns exact expected physical shim path (not host fallback).
assert_resolved_shims() {
  local fleet="$1" shims_path="$2"
  shift 2
  python3 -I -B - "$fleet" "$shims_path" "$MIR_HOME" "$TMPD" "$@" <<'PY'
import os, subprocess, sys
fleet, shims_path, home, tmpd = sys.argv[1:5]
env = {"PATH": f"{shims_path}:/usr/bin:/bin", "HOME": home, "TMPDIR": tmpd}
helper = os.path.join(fleet, "hooks", "lib", "py", "cli_dispatch.py")
for item in sys.argv[5:]:
    backend, want = item.split("=", 1)
    got = subprocess.check_output(
        [sys.executable, "-I", "-B", helper, "--resolve", fleet, backend],
        env=env,
        text=True,
    ).strip()
    assert got == os.path.realpath(want), (backend, got, os.path.realpath(want))
PY
}

# Helper (#16, #23, #32): verify exact raw canonical 3-row manifest bytes, digests, and stderr review diff.
assert_manifest_exact() {
  local before="$1" after="$2" err_f="$3" changed_csv="$4"
  shift 4
  python3 -I -B - "$before" "$after" "$err_f" "$changed_csv" "$@" <<'PY'
import hashlib, re, sys
from pathlib import Path

EXPECTED = ("agy", "codex", "grok")

def load_strict(path):
    raw = Path(path).read_bytes()
    assert b"\r" not in raw, f"CR byte found in {path}: {raw!r}"
    assert raw.endswith(b"\n"), f"missing trailing LF in {path}: {raw!r}"
    lines = raw.decode("utf-8", errors="strict")[:-1].split("\n")
    assert len(lines) == 3, f"expected 3 rows in {path}, got {lines!r}"
    out = {}
    seen = []
    for line in lines:
        m = re.fullmatch(r"(agy|codex|grok) ([0-9a-f]{64})", line)
        assert m, f"malformed row in {path}: {line!r}"
        name, digest = m.group(1), m.group(2)
        assert name not in out, f"duplicate backend {name} in {path}"
        seen.append(name)
        out[name] = digest
    assert tuple(seen) == EXPECTED, f"unexpected backend order/set in {path}: {seen!r}"
    canon = "".join(f"{b} {out[b]}\n" for b in EXPECTED).encode("utf-8")
    assert raw == canon, f"non-canonical bytes in {path}: {raw!r}"
    return out

before = load_strict(sys.argv[1])
after = load_strict(sys.argv[2])
err_text = Path(sys.argv[3]).read_text(encoding="utf-8")
changed = set(x for x in sys.argv[4].split(",") if x)
shim_map = dict(item.split("=", 1) for item in sys.argv[5:])

for b in EXPECTED:
    if b in changed:
        with open(shim_map[b], "rb") as fh:
            want = hashlib.sha256(fh.read()).hexdigest()
        assert after[b] == want and after[b] != before[b], (b, before[b], after[b], want)
        assert f"-{b} {before[b]}" in err_text, err_text
        assert f"+{b} {after[b]}" in err_text, err_text
    else:
        assert after[b] == before[b], (b, before[b], after[b])
        assert f"-{b} " not in err_text and f"+{b} " not in err_text, err_text
PY
}

# Representative invalid-arg checks (exhaustive parser matrix lives in cli_dispatch_test.py, #27).
assert_pin_reject "pin-clis rejects --help without creating pin file" "$PIN_FLEET" "$PIN_SHIMS" 2 "usage:" --help
assert_pin_reject "pin-clis rejects --check extra without creating pin file" "$PIN_FLEET" "$PIN_SHIMS" 2 "usage:" --check extra

# Missing pin file: --check exits 1.
rc=0
run_pin_cmd "$PIN_FLEET" "$PIN_SHIMS" "$TMPD/p.out" "$TMPD/p.err" --check || rc=$?
[[ "$rc" -eq 1 ]] && ok "pin-clis --check exits 1 when pin file missing" \
                  || bad "pin-clis --check missing returned rc=$rc (want 1)"

# Write pins, verify mode 0644 + 3 valid 64-hex lines + --check exit 0.
wrc=0
run_pin_cmd "$PIN_FLEET" "$PIN_SHIMS" "$TMPD/p.out" "$TMPD/p.err" || wrc=$?
crc=0
run_pin_cmd "$PIN_FLEET" "$PIN_SHIMS" "$TMPD/p.out" "$TMPD/p.err" --check || crc=$?
left_ok=1
leftovers="$(count_matches "$PIN_FLEET/tools" '.cli-sha256.*')" || left_ok=0
if [[ "$wrc" -eq 0 && "$crc" -eq 0 && "$left_ok" -eq 1 && "$(file_mode "$PIN_FLEET/tools/cli-sha256")" == "644" \
   && "$leftovers" == "0" ]] \
   && python3 -I -B -c '
import re, sys
from pathlib import Path
raw = Path(sys.argv[1]).read_bytes()
assert b"\r" not in raw and raw.endswith(b"\n"), raw
lines = raw.decode("utf-8", errors="strict")[:-1].split("\n")
assert len(lines) == 3, lines
for want, line in zip(("agy", "codex", "grok"), lines):
    assert re.fullmatch(rf"{want} [0-9a-f]{{64}}", line), line
' "$PIN_FLEET/tools/cli-sha256" \
   && assert_resolved_shims "$PIN_FLEET" "$PIN_SHIMS" "agy=$PIN_SHIMS/agy" "codex=$PIN_SHIMS/codex" "grok=$PIN_SHIMS/grok"; then
  ok "pin-clis writes 3 exact canonical 64-hex pins (0644), --check passes, zero temp leftovers"
else
  bad "pin-clis write/check failed (wrc=$wrc crc=$crc left_ok=$left_ok leftovers=$leftovers)"
fi

cp "$PIN_FLEET/tools/cli-sha256" "$TMPD/pin.ref" || exit 2

# Mutate an isolated copy of codex so baseline $PIN_SHIMS stays aligned with pin.ref (N3).
STALE_FLEET="$TMPD/pin-stale-fleet"
STALE_SHIMS="$SHIM_ROOT/pin-stale"
setup_pin_fixture "$STALE_FLEET" "$STALE_SHIMS" agy codex grok
mutate_shim "$STALE_SHIMS/codex" "upgraded"
rc=0
run_pin_cmd "$STALE_FLEET" "$STALE_SHIMS" "$TMPD/p.out" "$TMPD/p.err" --check || rc=$?
if [[ "$rc" -eq 1 ]] && cmp -s "$TMPD/pin.ref" "$STALE_FLEET/tools/cli-sha256"; then
  ok "pin-clis --check detects stale pin without mutating cli-sha256"
else
  bad "pin-clis stale check failed (rc=$rc)"
fi

# Missing backend (grok absent): exits 127 and leaves existing cli-sha256 byte-identical.
MISS_FLEET="$TMPD/pin-miss-fleet"
cp -R "$PIN_FLEET" "$MISS_FLEET" || exit 2
mv "$MISS_FLEET/hooks/lib/py/cli_dispatch.py" "$MISS_FLEET/hooks/lib/py/cli_dispatch_real.py" || exit 2
cat > "$MISS_FLEET/hooks/lib/py/cli_dispatch.py" <<'PY'
import os
import sys

_PY_DIR = os.path.dirname(os.path.realpath(__file__))
if _PY_DIR not in sys.path:
    sys.path.insert(0, _PY_DIR)
import cli_dispatch_real  # noqa: E402

_orig_resolve = cli_dispatch_real.resolve_cli_bin

def _missing_grok(fleet_root, name, *args, **kwargs):
    if name == "grok":
        return None, 127
    return _orig_resolve(fleet_root, name, *args, **kwargs)

cli_dispatch_real.resolve_cli_bin = _missing_grok
if __name__ == "__main__":
    sys.exit(cli_dispatch_real.main())
PY
PARTIAL_SHIMS="$SHIM_ROOT/pin-partial"
mkdir -p "$PARTIAL_SHIMS" && chmod 700 "$PARTIAL_SHIMS" || exit 2
cp "$PIN_SHIMS/agy" "$PARTIAL_SHIMS/agy" || exit 2
cp "$PIN_SHIMS/codex" "$PARTIAL_SHIMS/codex" || exit 2
assert_pin_reject "F14: pin-clis exits 127 on missing grok with diagnostic and preserves manifest" \
  "$MISS_FLEET" "$PARTIAL_SHIMS" 127 "pin-clis: grok not found on PATH"

# Untrusted /tmp backend: exits 2 and preserves existing cli-sha256.
UNTRUSTED_TMP="$(mktemp -d /tmp/pin-untrusted.XXXXXX)" || exit 2
cp "$PIN_SHIMS/agy" "$UNTRUSTED_TMP/agy" && chmod 755 "$UNTRUSTED_TMP/agy" || exit 2
assert_pin_reject "F14: pin-clis rejects /tmp binary (rc=2) and preserves existing cli-sha256" \
  "$PIN_FLEET" "$UNTRUSTED_TMP:$PIN_SHIMS" 2 "refusing untrusted"

# #3: --list-backends matches policy.VALID_BACKENDS exactly.
if python3 -I -B - "$PIN_FLEET" <<'PY'
import os, subprocess, sys
fleet = sys.argv[1]
sys.path.insert(0, os.path.join(fleet, "hooks", "lib", "py"))
import policy
out = subprocess.check_output(
    [sys.executable, "-I", "-B", os.path.join(fleet, "hooks", "lib", "py", "cli_dispatch.py"), "--list-backends"],
    text=True,
).splitlines()
assert out == sorted(policy.VALID_BACKENDS), (out, policy.VALID_BACKENDS)
PY
then
  ok "#3: cli_dispatch.py --list-backends matches policy.VALID_BACKENDS"
else
  bad "#3: --list-backends mismatch"
fi

# #8/#9/#15/#31/#37/#44: Paired maintenance (--check) AND runtime (agent-cli.sh) manifest trust parity
# with positive control and execution marker verification.
PARITY_SHIMS="$SHIM_ROOT/pin-parity"
mkdir -p "$PARITY_SHIMS" && chmod 700 "$PARITY_SHIMS" || exit 2
for b in agy codex grok; do
  printf '#!/bin/sh\n[ -n "${PARITY_MARKER:-}" ] && : > "$PARITY_MARKER"\necho %s\n' "$b" > "$PARITY_SHIMS/$b" && chmod 755 "$PARITY_SHIMS/$b" || exit 2
done
PARITY_CTRL="$TMPD/pin-parity-ctrl"
cp -R "$PIN_FLEET" "$PARITY_CTRL" || exit 2
rm -f "$PARITY_CTRL/tools/cli-sha256" || exit 2
run_pin_cmd "$PARITY_CTRL" "$PARITY_SHIMS" "$TMPD/pc.out" "$TMPD/pc.err" || exit 2
PARITY_MARK="$TMPD/parity.marker"
rm -f "$PARITY_MARK" || exit 2
pc_chk=0; run_pin_cmd "$PARITY_CTRL" "$PARITY_SHIMS" "$TMPD/pc2.out" "$TMPD/pc2.err" --check || pc_chk=$?
pc_rt=0; env -i PATH="$PARITY_SHIMS:/usr/bin:/bin" HOME="$MIR_HOME" TMPDIR="$TMPD" PARITY_MARKER="$PARITY_MARK" "$TEST_BASH" "$PARITY_CTRL/tools/agent-cli.sh" mark "hi" >/dev/null 2>&1 || pc_rt=$?
[[ "$pc_chk" -eq 0 && "$pc_rt" -eq 0 && -e "$PARITY_MARK" ]] \
  && ok "#9/#31: manifest trust parity positive control passes both --check and runtime" \
  || bad "#9/#31: parity positive control failed (chk=$pc_chk rt=$pc_rt)"

for shape in symlink group-writable hardlink; do
  if [[ "$shape" == "group-writable" && "$(id -u)" -eq 0 ]]; then
    skip "#8/#15/#31: real-FS group-writable check (uid 0)"
    continue
  fi
  PF="$TMPD/pin-parity-${shape}"
  cp -R "$PARITY_CTRL" "$PF" || exit 2
  case "$shape" in
    symlink)
      rm -f "$PF/tools/cli-sha256" || exit 2
      ln -s "$PARITY_CTRL/tools/cli-sha256" "$PF/tools/cli-sha256" || exit 2
      ;;
    group-writable)
      chmod 664 "$PF/tools/cli-sha256" || exit 2
      ;;
    hardlink)
      chmod 644 "$PF/tools/cli-sha256" || exit 2
      ln "$PF/tools/cli-sha256" "$PF/tools/cli-sha256.link" || exit 2
      ;;
  esac
  chk_rc=0; run_pin_cmd "$PF" "$PARITY_SHIMS" "$TMPD/p-${shape}.out" "$TMPD/p-${shape}.err" --check || chk_rc=$?
  chk_err="$(cat "$TMPD/p-${shape}.err" 2>/dev/null || true)"
  rm -f "$PARITY_MARK" || exit 2
  rt_rc=0; rt_err="$(env -i PATH="$PARITY_SHIMS:/usr/bin:/bin" HOME="$MIR_HOME" TMPDIR="$TMPD" PARITY_MARKER="$PARITY_MARK" "$TEST_BASH" "$PF/tools/agent-cli.sh" mark "hi" 2>&1)" || rt_rc=$?
  if [[ "$chk_rc" -eq 2 && "$chk_err" == *"invalid or untrusted pin manifest"* \
     && "$rt_rc" -eq 2 && "$rt_err" == *"cannot read or validate pin file"* && ! -e "$PARITY_MARK" ]]; then
    ok "#9/#31/#44: ${shape} manifest rejected by both --check and runtime (marker absent)"
  else
    bad "#9/#31/#44: ${shape} parity failed (chk=$chk_rc rt=$rt_rc mark=$([[ -e "$PARITY_MARK" ]] && echo yes || echo no))"
  fi
done

# #14/#23/#32/#33/#35/#39: Selective refresh with unselected backends absent/untrusted,
# multi-backend, incomplete manifest, directory destination, --force-replace recovery,
# refresh failure preservation, and synchronized concurrent updates.
SEL_FLEET="$TMPD/pin-sel-fleet"
SEL_SHIMS="$SHIM_ROOT/pin-sel"
setup_pin_fixture "$SEL_FLEET" "$SEL_SHIMS" codex
mutate_shim "$SEL_SHIMS/codex" "codex-host-changed"
# Deterministically report grok absent (127) regardless of host /opt/homebrew/bin/grok (#33, #39).
mv "$SEL_FLEET/hooks/lib/py/cli_dispatch.py" "$SEL_FLEET/hooks/lib/py/cli_dispatch_real.py" || exit 2
cat > "$SEL_FLEET/hooks/lib/py/cli_dispatch.py" <<'PY'
import os, sys
_PY_DIR = os.path.dirname(os.path.realpath(__file__))
if _PY_DIR not in sys.path:
    sys.path.insert(0, _PY_DIR)
import cli_dispatch_real  # noqa: E402
_orig_resolve = cli_dispatch_real.resolve_cli_bin
def _missing_grok(fleet_root, name, *args, **kwargs):
    if name == "grok":
        return None, 127
    return _orig_resolve(fleet_root, name, *args, **kwargs)
cli_dispatch_real.resolve_cli_bin = _missing_grok
if __name__ == "__main__":
    sys.exit(cli_dispatch_real.main())
PY
assert_resolved_shims "$SEL_FLEET" "$UNTRUSTED_TMP:$SEL_SHIMS" "codex=$SEL_SHIMS/codex" || exit 2
sel_err="$TMPD/sel.err"
sel_rc=0
run_pin_cmd "$SEL_FLEET" "$UNTRUSTED_TMP:$SEL_SHIMS" "$TMPD/sel.out" "$sel_err" --backend codex || sel_rc=$?
if [[ "$sel_rc" -eq 0 ]] && assert_manifest_exact "$TMPD/pin.ref" "$SEL_FLEET/tools/cli-sha256" "$sel_err" "codex" "codex=$SEL_SHIMS/codex"; then
  ok "#9/#32/#33: --backend codex refreshes only codex without hashing absent/untrusted unselected CLIs"
else
  bad "#9/#32/#33: selective --backend codex failed (rc=$sel_rc err=$(cat "$sel_err" 2>/dev/null || true))"
fi

# Refresh failure on second selected backend preserves manifest and leaves no temp files (#35).
assert_pin_reject "#35: --backend codex --backend agy with untrusted agy fails (rc=2) and preserves manifest" \
  "$SEL_FLEET" "$UNTRUSTED_TMP:$SEL_SHIMS" 2 "refusing untrusted" --backend codex --backend agy

# Multi-backend selective refresh (--backend agy --backend grok, #35).
MULTI_FLEET="$TMPD/pin-multi-fleet"
MULTI_SHIMS="$SHIM_ROOT/pin-multi"
setup_pin_fixture "$MULTI_FLEET" "$MULTI_SHIMS" agy grok
mutate_shim "$MULTI_SHIMS/agy" "multi-agy-changed"
mutate_shim "$MULTI_SHIMS/grok" "multi-grok-changed"
assert_resolved_shims "$MULTI_FLEET" "$MULTI_SHIMS" "agy=$MULTI_SHIMS/agy" "grok=$MULTI_SHIMS/grok" || exit 2
multi_err="$TMPD/multi.err"
multi_rc=0
run_pin_cmd "$MULTI_FLEET" "$MULTI_SHIMS" "$TMPD/multi.out" "$multi_err" --backend agy --backend grok || multi_rc=$?
if [[ "$multi_rc" -eq 0 ]] && assert_manifest_exact "$TMPD/pin.ref" "$MULTI_FLEET/tools/cli-sha256" "$multi_err" "agy,grok" "agy=$MULTI_SHIMS/agy" "grok=$MULTI_SHIMS/grok"; then
  ok "#35: --backend agy --backend grok updates both and preserves codex"
else
  bad "#35: multi-backend selective refresh failed (rc=$multi_rc err=$(cat "$multi_err" 2>/dev/null || true))"
fi

# Incomplete manifest rejected for selective refresh; invalid rejected without --force-replace; directory rejected.
INC_FLEET="$TMPD/pin-inc-fleet"
cp -R "$PIN_FLEET" "$INC_FLEET" || exit 2
head -n 2 "$TMPD/pin.ref" > "$INC_FLEET/tools/cli-sha256" && chmod 644 "$INC_FLEET/tools/cli-sha256" || exit 2
assert_pin_reject "#11/#35: selective refresh rejects incomplete manifest (rc=2) without mutation" \
  "$INC_FLEET" "$MULTI_SHIMS" 2 "complete, trusted manifest" --backend agy

BAD_FLEET="$TMPD/pin-bad-fleet"
cp -R "$PIN_FLEET" "$BAD_FLEET" || exit 2
printf 'not-a-manifest\n' > "$BAD_FLEET/tools/cli-sha256" && chmod 644 "$BAD_FLEET/tools/cli-sha256" || exit 2
assert_pin_reject "#6/#35: full refresh refuses corrupted manifest without --force-replace" \
  "$BAD_FLEET" "$PIN_SHIMS" 2 "--force-replace"
fr_rc=0; run_pin_cmd "$BAD_FLEET" "$PIN_SHIMS" "$TMPD/fr.out" "$TMPD/fr.err" --force-replace || fr_rc=$?
[[ "$fr_rc" -eq 0 ]] && ok "#6/#35: --force-replace recovers corrupted manifest (rc=0)" \
                     || bad "#6/#35: --force-replace failed (rc=$fr_rc)"

DIR_FLEET="$TMPD/pin-dir-dest"
cp -R "$PIN_FLEET" "$DIR_FLEET" || exit 2
rm -f "$DIR_FLEET/tools/cli-sha256" && mkdir -p "$DIR_FLEET/tools/cli-sha256" || exit 2
dir_rc=0; run_pin_cmd "$DIR_FLEET" "$PIN_SHIMS" "$TMPD/dd.out" "$TMPD/dd.err" || dir_rc=$?
[[ "$dir_rc" -eq 2 && -d "$DIR_FLEET/tools/cli-sha256" ]] \
  && ok "#12: pin-clis refuses directory manifest destination (rc=2)" \
  || bad "#12: directory destination check failed (rc=$dir_rc)"

# Synchronized concurrent selective refreshes serialize under directory flock (#10, #14, #35).
CONC_FLEET="$TMPD/pin-conc-fleet"
CONC_SHIMS="$SHIM_ROOT/pin-conc"
setup_pin_fixture "$CONC_FLEET" "$CONC_SHIMS" agy codex grok
mutate_shim "$CONC_SHIMS/agy" "conc-agy"
mutate_shim "$CONC_SHIMS/codex" "conc-codex"
assert_resolved_shims "$CONC_FLEET" "$CONC_SHIMS" "agy=$CONC_SHIMS/agy" "codex=$CONC_SHIMS/codex" "grok=$CONC_SHIMS/grok" || exit 2
mv "$CONC_FLEET/hooks/lib/py/cli_dispatch.py" "$CONC_FLEET/hooks/lib/py/cli_dispatch_real.py" || exit 2
cat > "$CONC_FLEET/hooks/lib/py/cli_dispatch.py" <<'PY'
import os, sys, time
_PY_DIR = os.path.dirname(os.path.realpath(__file__))
if _PY_DIR not in sys.path:
    sys.path.insert(0, _PY_DIR)
import cli_dispatch_real as cd  # noqa: E402
def _wait(p):
    end = time.monotonic() + 3.0
    while not os.path.exists(p) and time.monotonic() < end:
        time.sleep(0.01)
    if not os.path.exists(p):
        raise RuntimeError(f"timed out waiting for {p}")
role = os.environ.get("CONC_ROLE", "")
p1_loaded = os.environ["CONC_P1_LOADED"]
p2_started = os.environ["CONC_P2_STARTED"]
p1_written = os.environ["CONC_P1_WRITTEN"]
p2_order = os.environ["CONC_P2_ORDER"]
orig_load = cd._load_existing_for_write
orig_write = cd._write_pin_manifest_atomic
orig_lock = cd._acquire_tools_dir_lock
if role == "p1":
    def _load1(*a, **kw):
        res = orig_load(*a, **kw)
        with open(p1_loaded, "w", encoding="utf-8"):
            pass
        _wait(p2_started)
        time.sleep(0.25)
        return res
    def _write1(*a, **kw):
        ok = orig_write(*a, **kw)
        if ok:
            with open(p1_written, "w", encoding="utf-8"):
                pass
        return ok
    cd._load_existing_for_write = _load1
    cd._write_pin_manifest_atomic = _write1
elif role == "p2":
    def _lock2(tools_dir):
        _wait(p1_loaded)
        with open(p2_started, "w", encoding="utf-8"):
            pass
        return orig_lock(tools_dir)
    def _load2(*a, **kw):
        with open(p2_order, "w", encoding="utf-8") as fh:
            fh.write("after" if os.path.exists(p1_written) else "before")
        return orig_load(*a, **kw)
    cd._acquire_tools_dir_lock = _lock2
    cd._load_existing_for_write = _load2
if __name__ == "__main__":
    sys.exit(cd.main())
PY
C_LOADED="$TMPD/conc-p1-loaded"; C_STARTED="$TMPD/conc-p2-started"; C_WRITTEN="$TMPD/conc-p1-written"; C_ORDER="$TMPD/conc-p2-order"
env -i PATH="${CONC_SHIMS}:/usr/bin:/bin" HOME="$MIR_HOME" TMPDIR="$TMPD" \
  CONC_ROLE=p1 CONC_P1_LOADED="$C_LOADED" CONC_P2_STARTED="$C_STARTED" CONC_P1_WRITTEN="$C_WRITTEN" CONC_P2_ORDER="$C_ORDER" \
  "$TEST_BASH" "$CONC_FLEET/tools/pin-clis.sh" --backend agy >"$TMPD/c1.out" 2>"$TMPD/c1.err" &
p1=$!
CONC_PIDS="$p1"
env -i PATH="${CONC_SHIMS}:/usr/bin:/bin" HOME="$MIR_HOME" TMPDIR="$TMPD" \
  CONC_ROLE=p2 CONC_P1_LOADED="$C_LOADED" CONC_P2_STARTED="$C_STARTED" CONC_P1_WRITTEN="$C_WRITTEN" CONC_P2_ORDER="$C_ORDER" \
  "$TEST_BASH" "$CONC_FLEET/tools/pin-clis.sh" --backend codex >"$TMPD/c2.out" 2>"$TMPD/c2.err" &
p2=$!
CONC_PIDS="$p1 $p2"
c1_rc=0; wait "$p1" || c1_rc=$?
CONC_PIDS="$p2"
c2_rc=0; wait "$p2" || c2_rc=$?
CONC_PIDS=""
cat "$TMPD/c1.err" "$TMPD/c2.err" > "$TMPD/conc.err" || exit 2
c_order="$(cat "$C_ORDER" 2>/dev/null || true)"
if [[ "$c1_rc" -eq 0 && "$c2_rc" -eq 0 && "$c_order" == "after" ]] \
   && assert_manifest_exact "$TMPD/pin.ref" "$CONC_FLEET/tools/cli-sha256" "$TMPD/conc.err" "agy,codex" "agy=$CONC_SHIMS/agy" "codex=$CONC_SHIMS/codex"; then
  ok "#10/#35: synchronized concurrent selective refreshes serialize and preserve both updates"
else
  bad "#10/#35: concurrent selective refreshes failed (c1=$c1_rc c2=$c2_rc order=$c_order)"
fi

# #18/#36: Both wrappers refuse symlinked trusted-python.sh; selector checks intermediate-hop ancestors & returns real target.
TP_BAD_FLEET="$TMPD/tp-bad-fleet"
cp -R "$PIN_FLEET" "$TP_BAD_FLEET" || exit 2
rm -f "$TP_BAD_FLEET/hooks/lib/trusted-python.sh" || exit 2
ln -s "$PIN_FLEET/hooks/lib/trusted-python.sh" "$TP_BAD_FLEET/hooks/lib/trusted-python.sh" || exit 2
tp1=0; env -i PATH="$PIN_SHIMS:/usr/bin:/bin" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$TP_BAD_FLEET/tools/pin-clis.sh" --check >/dev/null 2>&1 || tp1=$?
tp2=0; env -i PATH="$PIN_SHIMS:/usr/bin:/bin" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$TP_BAD_FLEET/tools/agent-cli.sh" mark "hi" >/dev/null 2>&1 || tp2=$?
tp_hop_ok=0
if "$TEST_BASH" -c '
  set -uo pipefail
  . "$1"
  sel="$(select_trusted_python)" || exit 1
  [[ -f "$sel" && ! -L "$sel" && -x "$sel" ]] || exit 1
  # Genuine 2-hop symlink chain: a/b/link1 -> e/f/link2 -> c/d/real_py.
  tp_root="$(cd "$2" && pwd -P)/tp-hop-test" || exit 2
  mkdir -p "$tp_root/a/b" "$tp_root/e/f" "$tp_root/c/d" || exit 2
  printf "#!/bin/sh\nexit 0\n" > "$tp_root/c/d/real_py" && chmod 755 "$tp_root/c/d/real_py" || exit 2
  ln -s "$tp_root/c/d/real_py" "$tp_root/e/f/link2" || exit 2
  ln -s "$tp_root/e/f/link2" "$tp_root/a/b/link1" || exit 2
  _tp_stat_uid_mode() {
    case "$1" in
      "$tp_root/a") printf "%s %s\n" "$TP_TEST_A_UID" "$TP_TEST_A_MODE" ;;
      "$tp_root/e") printf "%s %s\n" "$TP_TEST_E_UID" "$TP_TEST_E_MODE" ;;
      *) printf "0 755\n" ;;
    esac
  }
  TP_TEST_A_UID=0 TP_TEST_A_MODE=755 TP_TEST_E_UID=0 TP_TEST_E_MODE=755
  got="$(_tp_resolve_trusted_python "$tp_root/a/b/link1")" || exit 1
  [[ "$got" == "$tp_root/c/d/real_py" ]] || exit 1
  TP_TEST_A_UID=0 TP_TEST_A_MODE=775 TP_TEST_E_UID=0 TP_TEST_E_MODE=755
  ! _tp_resolve_trusted_python "$tp_root/a/b/link1" >/dev/null || exit 1
  TP_TEST_A_UID=501 TP_TEST_A_MODE=755 TP_TEST_E_UID=0 TP_TEST_E_MODE=755
  ! _tp_resolve_trusted_python "$tp_root/a/b/link1" >/dev/null || exit 1
  TP_TEST_A_UID=0 TP_TEST_A_MODE=755 TP_TEST_E_UID=0 TP_TEST_E_MODE=775
  ! _tp_resolve_trusted_python "$tp_root/a/b/link1" >/dev/null || exit 1
  TP_TEST_A_UID=0 TP_TEST_A_MODE=755 TP_TEST_E_UID=501 TP_TEST_E_MODE=755
  ! _tp_resolve_trusted_python "$tp_root/a/b/link1" >/dev/null || exit 1
' _ "$PIN_FLEET/hooks/lib/trusted-python.sh" "$TMPD"; then
  tp_hop_ok=1
fi
if [[ "$tp1" -eq 2 && "$tp2" -eq 2 && "$tp_hop_ok" -eq 1 ]]; then
  ok "#18/#36: wrappers reject symlinked bootstrap; selector validates intermediate hop ancestors and returns resolved path"
else
  bad "#18/#36: trusted-python check failed (tp1=$tp1 tp2=$tp2 hop=$tp_hop_ok)"
fi

# #37/N3: two-host fixture (Host A passes --check on A before Host B diverges on agy only).
HOST_A_FLEET="$TMPD/pin-host-a"
HOST_B_SHIMS="$SHIM_ROOT/pin-host-b"
setup_pin_fixture "$HOST_A_FLEET" "$HOST_B_SHIMS" agy codex grok
ha_rc=0
run_pin_cmd "$HOST_A_FLEET" "$PIN_SHIMS" "$TMPD/ha.out" "$TMPD/ha.err" --check || ha_rc=$?
mutate_shim "$HOST_B_SHIMS/agy" "host-b-agy-older"
assert_resolved_shims "$HOST_A_FLEET" "$HOST_B_SHIMS" "agy=$HOST_B_SHIMS/agy" "codex=$HOST_B_SHIMS/codex" "grok=$HOST_B_SHIMS/grok" || exit 2
cp "$HOST_A_FLEET/tools/cli-sha256" "$TMPD/host-a.pin" || exit 2
hb_rc=0
run_pin_cmd "$HOST_A_FLEET" "$HOST_B_SHIMS" "$TMPD/hb.out" "$TMPD/hb.err" --check || hb_rc=$?
hb_err="$(cat "$TMPD/hb.err" 2>/dev/null || true)"
hb_verify=1
python3 -I -B - "$HOST_A_FLEET" "$HOST_B_SHIMS" <<'PY' >/dev/null 2>&1 || hb_verify=0
import os, sys
fleet, shims = sys.argv[1:3]
sys.path.insert(0, os.path.join(fleet, "hooks", "lib", "py"))
import cli_dispatch as cd
assert cd.verify_pin(fleet, "agy", os.path.join(shims, "agy")) is False
assert cd.verify_pin(fleet, "codex", os.path.join(shims, "codex")) is True
assert cd.verify_pin(fleet, "grok", os.path.join(shims, "grok")) is True
PY
if [[ "$ha_rc" -eq 0 && "$hb_rc" -eq 1 && "$hb_verify" -eq 1 ]] \
   && [[ "$hb_err" == *"-agy "* && "$hb_err" == *"+agy "* && "$hb_err" != *"-codex "* && "$hb_err" != *"+codex "* && "$hb_err" != *"-grok "* && "$hb_err" != *"+grok "* ]] \
   && cmp -s "$TMPD/host-a.pin" "$HOST_A_FLEET/tools/cli-sha256"; then
  ok "#37/N3: two-host pin passes Host A, fails Host B --check on agy only (rc=1, non-mutating) and verify_pin"
else
  bad "#37/N3: two-host mismatch check failed (ha_rc=$ha_rc hb_rc=$hb_rc hb_verify=$hb_verify err=[$hb_err])"
fi

echo "==> scripts/live-cli-smoke.sh offline & isolated-fleet contract (H2/H3/H4/M22/M24/N3)"
SMOKE_ENV=(env -i PATH="$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD")
h_rc=0; h_out="$("${SMOKE_ENV[@]}" "$TEST_BASH" "$SMOKE_SCRIPT" --help 2>&1)" || h_rc=$?
# Even if parent shell exports FLEET_LIVE_SMOKE=1, offline test MUST clear it via env -i.
d_rc=0; d_out="$(FLEET_LIVE_SMOKE=1 "${SMOKE_ENV[@]}" "$TEST_BASH" "$SMOKE_SCRIPT" 2>&1)" || d_rc=$?
smoke_neg_ok=1
for neg_desc in \
  "--bogus" \
  "--all" \
  "--roles:" \
  "--roles:,," \
  "--roles:mark,mark" \
  "--roles:vorenus" \
  "--timeout:0" \
  "--timeout:99999"
do
  n_rc=0
  if [[ "$neg_desc" == *:* ]]; then
    flag="${neg_desc%%:*}"
    val="${neg_desc#*:}"
    "${SMOKE_ENV[@]}" "$TEST_BASH" "$SMOKE_SCRIPT" "$flag" "$val" >/dev/null 2>&1 || n_rc=$?
  else
    "${SMOKE_ENV[@]}" "$TEST_BASH" "$SMOKE_SCRIPT" "$neg_desc" >/dev/null 2>&1 || n_rc=$?
  fi
  if [[ "$n_rc" -ne 2 ]]; then
    smoke_neg_ok=0
    echo "    live-cli-smoke neg failed: $neg_desc -> rc=$n_rc" >&2
  fi
done
if [[ "$h_rc" -eq 0 && "$h_out" == *"--run"* && "$h_out" == *"readonly"* \
   && "$d_rc" -eq 0 && "$d_out" == *"opt-in"* && "$smoke_neg_ok" -eq 1 ]]; then
  ok "H4/C6: live-cli-smoke offline contract strips FLEET_LIVE_SMOKE and rejects invalid/non-readonly args (rc=2)"
else
  bad "H4/C6: live-cli-smoke offline contract failed (h=$h_rc d=$d_rc neg_ok=$smoke_neg_ok)"
fi

# N3: exercise authorized --run smoke path against an isolated fake fleet & pinned fake backends.
SMOKE_FLEET="$TMPD/smoke-fleet"
mkdir -p "$SMOKE_FLEET/scripts" "$SMOKE_FLEET/tools" "$SMOKE_FLEET/hooks/lib/py" "$SMOKE_FLEET/config" || exit 2
cp "$SMOKE_SCRIPT" "$SMOKE_FLEET/scripts/live-cli-smoke.sh" && chmod +x "$SMOKE_FLEET/scripts/live-cli-smoke.sh" || exit 2
cp "$REPO_ROOT/tools/agent-cli.sh" "$SMOKE_FLEET/tools/agent-cli.sh" && chmod +x "$SMOKE_FLEET/tools/agent-cli.sh" || exit 2
cp "$PIN_SCRIPT" "$SMOKE_FLEET/tools/pin-clis.sh" && chmod +x "$SMOKE_FLEET/tools/pin-clis.sh" || exit 2
cp "$REPO_ROOT/hooks/lib/trusted-python.sh" "$SMOKE_FLEET/hooks/lib/trusted-python.sh" || exit 2
cp "$REPO_ROOT/hooks/lib/py/policy.py" "$SMOKE_FLEET/hooks/lib/py/policy.py" || exit 2
cp "$REPO_ROOT/hooks/lib/py/cli_dispatch.py" "$SMOKE_FLEET/hooks/lib/py/cli_dispatch.py" || exit 2
cp "$REPO_ROOT/config/agent-contract.tsv" "$SMOKE_FLEET/config/agent-contract.tsv" || exit 2
cp "$REPO_ROOT/config/cli-routes.tsv" "$SMOKE_FLEET/config/cli-routes.tsv" || exit 2

SMOKE_SHIMS="$SHIM_ROOT/smoke-shims"
mkdir -p "$SMOKE_SHIMS" && chmod 700 "$SMOKE_SHIMS" || exit 2
SMOKE_SHIMS_REAL="$(CDPATH='' cd -- "$SMOKE_SHIMS" && pwd -P)" || exit 2
if [[ "$SMOKE_SHIMS_REAL" != /* || "$SMOKE_SHIMS_REAL" == *:* ]]; then
  bad "R2-1: fixture shim dir is not PATH-safe: $SMOKE_SHIMS_REAL"
  exit 2
fi
cat > "$SMOKE_SHIMS_REAL/agy" <<'EOF'
#!/usr/bin/env bash
log_normal() {
  if [ -n "${SMOKE_LOG:-}" ]; then
    {
      printf 'INVOKED\n'
      env | grep '^GIT_' | sort || true
      printf -- '---\n'
    } >> "$SMOKE_LOG"
  fi
}
case "${SMOKE_MODE:-ok}" in
  ok)
    log_normal
    printf 'SMOKE_OK\n'
    exit 0
    ;;
  padded)
    log_normal
    printf ' SMOKE_OK \n\n'
    exit 0
    ;;
  mutate)
    log_normal
    printf 'mutated\n' > "$PWD/dirty.txt"
    printf 'SMOKE_OK\n'
    exit 0
    ;;
  secret_err)
    "$TOML_PY" -I -B -c 'import sys; sys.stderr.write("api_key=TOPSECRET_MARKER_" + ("A" * 5000) + "_TAIL999\n")' || exit 99
    if [ -n "${SMOKE_LOG:-}" ]; then
      printf 'INVOKED_SECRET\n' >> "$SMOKE_LOG"
    fi
    exit 1
    ;;
  secret_sig)
    "$TOML_PY" -I -B -c 'import sys; sys.stderr.write("api_key=\"TOPSECRET_LINE1\nMID_SECRET\rTAIL_LEAK999\"\n")' || exit 99
    if [ -n "${SMOKE_LOG:-}" ]; then
      printf 'INVOKED_SECRET_SIG\n' >> "$SMOKE_LOG"
    fi
    kill -KILL $$
    ;;
  *)
    exit 9
    ;;
esac
EOF
printf '#!/usr/bin/env bash\nprintf "SMOKE_OK\\n"\n' > "$SMOKE_SHIMS_REAL/codex"
printf '#!/usr/bin/env bash\nprintf "SMOKE_OK\\n"\n' > "$SMOKE_SHIMS_REAL/grok"
chmod 755 "$SMOKE_SHIMS_REAL/agy" "$SMOKE_SHIMS_REAL/codex" "$SMOKE_SHIMS_REAL/grok" || exit 2

# R2-1: hash fixture shims directly (never via pin-clis.sh PATH search) and verify
# exact physical --resolve matches before running any authorized --run smoke probe.
sm_pin_rc=0
"$TOML_PY" -I -B - "$SMOKE_SHIMS_REAL" "$SMOKE_FLEET/tools/cli-sha256" <<'PY' || sm_pin_rc=$?
import hashlib, os, sys
shim_dir, out_path = sys.argv[1:3]
lines = []
for name in ("agy", "codex", "grok"):
    p = os.path.join(shim_dir, name)
    h = hashlib.sha256()
    with open(p, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    lines.append(f"{name} {h.hexdigest()}")
with open(out_path, "w", encoding="utf-8") as fh:
    fh.write("\n".join(lines) + "\n")
os.chmod(out_path, 0o644)
PY
sm_resolve_ok=1
if [[ "$sm_pin_rc" -eq 0 ]]; then
  for b in agy codex grok; do
    r_rc=0; r_out=""
    r_out="$(env -i PATH="$SMOKE_SHIMS_REAL:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" \
      "$TOML_PY" -I -B "$SMOKE_FLEET/hooks/lib/py/cli_dispatch.py" --resolve "$SMOKE_FLEET" "$b" 2>&1)" || r_rc=$?
    if [[ "$r_rc" -ne 0 || "$r_out" != "$SMOKE_SHIMS_REAL/$b" ]]; then
      sm_resolve_ok=0
      bad "R2-1: resolver for $b did not match fixture shim (rc=$r_rc got=[$r_out] want=[$SMOKE_SHIMS_REAL/$b])"
    fi
  done
fi
if [[ "$sm_pin_rc" -ne 0 || "$sm_resolve_ok" -ne 1 ]]; then
  bad "R2-1/N3: failed direct fixture pinning/resolve verification (pin_rc=$sm_pin_rc resolve_ok=$sm_resolve_ok)"
else
  # 1) ok with hostile inherited GIT_* variables.
  sm_log="$TMPD/smoke-ok.log"; : > "$sm_log"
  sm_ok_rc=0; sm_ok_out=""
  sm_ok_out="$(env -i PATH="$SMOKE_SHIMS_REAL:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" \
    RUNNER_BASH="$TEST_BASH" TOML_PY="$TOML_PY" SMOKE_MODE=ok SMOKE_LOG="$sm_log" \
    GIT_DIR=/nonexistent/evil GIT_WORK_TREE=/nonexistent/wt \
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.fsmonitor GIT_CONFIG_VALUE_0=evil \
    "$TEST_BASH" "$SMOKE_FLEET/scripts/live-cli-smoke.sh" --run --roles mark --timeout 10 2>&1)" || sm_ok_rc=$?
  inv_count="$(grep -c '^INVOKED$' "$sm_log" || true)"
  if [[ "$sm_ok_rc" -eq 0 && "$sm_ok_out" == *"PASS  mark (mode=readonly)"* && "$inv_count" == "1" ]] \
     && ! grep -qE '^(GIT_DIR|GIT_WORK_TREE|GIT_CONFIG_KEY_0|GIT_CONFIG_VALUE_0|GIT_CONFIG_COUNT)=' "$sm_log" \
     && grep -q '^GIT_CONFIG_NOSYSTEM=1$' "$sm_log" \
     && grep -q '^GIT_CONFIG_GLOBAL=/dev/null$' "$sm_log"; then
    ok "H2/R2-1/N3: live-cli-smoke --run isolates GIT_* env against verified fixture shims"
  else
    bad "H2/R2-1/N3: live-cli-smoke ok/env test failed (rc=$sm_ok_rc inv=$inv_count out=[$sm_ok_out] log=[$(cat "$sm_log")])"
  fi

  # 2) padded whitespace output must fail M22 literal equality check.
  sm_pad_rc=0; sm_pad_out=""
  sm_pad_out="$(env -i PATH="$SMOKE_SHIMS_REAL:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" \
    RUNNER_BASH="$TEST_BASH" TOML_PY="$TOML_PY" SMOKE_MODE=padded \
    "$TEST_BASH" "$SMOKE_FLEET/scripts/live-cli-smoke.sh" --run --roles mark --timeout 10 2>&1)" || sm_pad_rc=$?
  if [[ "$sm_pad_rc" -eq 1 && "$sm_pad_out" == *"unexpected_output_bytes="* ]]; then
    ok "M22/N3: live-cli-smoke rejects padded whitespace SMOKE_OK output"
  else
    bad "M22/N3: live-cli-smoke padded check failed (rc=$sm_pad_rc out=[$sm_pad_out])"
  fi

  # 3) workspace mutation must fail snapshot diff check.
  sm_mut_rc=0; sm_mut_out=""
  sm_mut_out="$(env -i PATH="$SMOKE_SHIMS_REAL:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" \
    RUNNER_BASH="$TEST_BASH" TOML_PY="$TOML_PY" SMOKE_MODE=mutate \
    "$TEST_BASH" "$SMOKE_FLEET/scripts/live-cli-smoke.sh" --run --roles mark --timeout 10 2>&1)" || sm_mut_rc=$?
  if [[ "$sm_mut_rc" -eq 1 && "$sm_mut_out" == *"workspace_changed=status,untracked"* ]]; then
    ok "N3: live-cli-smoke detects untracked workspace mutation"
  else
    bad "N3: live-cli-smoke mutation check failed (rc=$sm_mut_rc out=[$sm_mut_out])"
  fi

  # 4) R2-4/R2-5/M24: prove both secret branches actually ran and never leak prefix/middle/tail.
  sm_sec_log="$TMPD/smoke-sec.log"; : > "$sm_sec_log"
  sm_sec_rc=0; sm_sec_out=""
  sm_sec_out="$(env -i PATH="$SMOKE_SHIMS_REAL:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" \
    RUNNER_BASH="$TEST_BASH" TOML_PY="$TOML_PY" SMOKE_MODE=secret_err SMOKE_LOG="$sm_sec_log" \
    "$TEST_BASH" "$SMOKE_FLEET/scripts/live-cli-smoke.sh" --run --roles mark --timeout 10 2>&1)" || sm_sec_rc=$?
  sm_sig_log="$TMPD/smoke-sig.log"; : > "$sm_sig_log"
  sm_sig_rc=0; sm_sig_out=""
  sm_sig_out="$(env -i PATH="$SMOKE_SHIMS_REAL:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" \
    RUNNER_BASH="$TEST_BASH" TOML_PY="$TOML_PY" SMOKE_MODE=secret_sig SMOKE_LOG="$sm_sig_log" \
    "$TEST_BASH" "$SMOKE_FLEET/scripts/live-cli-smoke.sh" --run --roles mark --timeout 10 2>&1)" || sm_sig_rc=$?
  sec_direct_ok=0
  if "$TOML_PY" -I -B - "$REPO_ROOT/hooks/lib/py" <<'PY'
import io, sys
sys.path.insert(0, sys.argv[1])
import cli_dispatch as cd
s5k = cd._tail_summary_fd(io.BytesIO(b"api_key=TOPSECRET_MARKER_" + (b"A" * 5000) + b"_TAIL999\n"))
assert "[REDACTED]" in s5k and "TOPSECRET_MARKER_" not in s5k and "_TAIL999" not in s5k, s5k
s70k = cd._tail_summary_fd(io.BytesIO(b"api_key=TOPSECRET_MARKER_" + (b"A" * 70000) + b"_TAIL999\n"))
assert s70k == "<redacted-oversized-line>" and "TOPSECRET_MARKER_" not in s70k and "_TAIL999" not in s70k, s70k
for name, payload in (
    ("lf", b'api_key="L1_SEC\nL2_SEC\nL3_TAIL"\n'),
    ("cr", b'api_key="L1_SEC\rL3_TAIL"\n'),
    ("vt", b'api_key="L1_SEC\x0bL3_TAIL"\n'),
    ("unclosed", b'api_key="L1_SEC\nL3_TAIL\n'),
    ("trunc70k", b'api_key="' + (b"A" * 70000) + b'\nL3_TAIL"\n'),
):
    out = cd._tail_summary_fd(io.BytesIO(payload))
    for tok in ("L1_SEC", "L2_SEC", "L3_TAIL"):
        assert tok not in out, (name, out)
r3_1 = cd._tail_summary_fd(io.BytesIO(b'api_key="unfinished\npassword="EXAMPLE_TAIL"\n'))
assert r3_1 == "password=[REDACTED]", r3_1
s70k_ml = cd._tail_summary_fd(io.BytesIO(b'api_key="' + (b"A" * 70000) + b'\nL3_TAIL"\n'))
assert s70k_ml == "<redacted-oversized-line>" and "L3_TAIL" not in s70k_ml, s70k_ml
PY
  then
    sec_direct_ok=1
  fi
  if [[ "$sm_sec_rc" -eq 1 && "$sm_sig_rc" -eq 1 && "$sec_direct_ok" -eq 1 ]] \
     && grep -qx 'INVOKED_SECRET' "$sm_sec_log" \
     && [[ "$sm_sec_out" == *"FAIL  mark (mode=readonly):"* && "$sm_sec_out" == *" rc=1 "* ]] \
     && [[ "$sm_sec_out" == *"err=agent-cli: all models failed; last exit 1"* ]] \
     && [[ "$sm_sec_out" != *"TOPSECRET_MARKER_"* && "$sm_sec_out" != *"_TAIL999"* ]] \
     && grep -qx 'INVOKED_SECRET_SIG' "$sm_sig_log" \
     && [[ "$sm_sig_out" == *" rc=137 "* && "$sm_sig_out" == *"[REDACTED]"* ]] \
     && [[ "$sm_sig_out" != *"TOPSECRET_LINE1"* && "$sm_sig_out" != *"MID_SECRET"* && "$sm_sig_out" != *"TAIL_LEAK999"* ]]; then
    ok "M24/R2-4/R2-5/N3: live-cli-smoke and _tail_summary_fd redact single-line, 70KB, and multiline secrets"
  else
    bad "M24/R2-4/R2-5/N3: secret redaction check failed (sec_rc=$sm_sec_rc sig_rc=$sm_sig_rc direct=$sec_direct_ok sec_out=[$sm_sec_out] sig_out=[$sm_sig_out])"
  fi

  # 5) Dispatch-time H3: agent-cli.sh --require-readonly refuses full role with zero shim calls.
  sm_h3_log="$TMPD/smoke-h3.log"; : > "$sm_h3_log"
  sm_h3_rc=0; sm_h3_out=""
  sm_h3_out="$(env -i PATH="$SMOKE_SHIMS_REAL:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" \
    SMOKE_LOG="$sm_h3_log" "$TEST_BASH" "$SMOKE_FLEET/tools/agent-cli.sh" --require-readonly vorenus "probe" 2>&1)" || sm_h3_rc=$?
  if [[ "$sm_h3_rc" -eq 2 && "$sm_h3_out" == *"refusing non-readonly role"* && ! -s "$sm_h3_log" ]]; then
    ok "H3/N3: agent-cli.sh --require-readonly refuses full role at dispatch with zero shim calls"
  else
    bad "H3/N3: --require-readonly check failed (rc=$sm_h3_rc out=[$sm_h3_out] log=[$(cat "$sm_h3_log")])"
  fi
fi

echo
echo "==> result: $PASS passed, $FAIL failed, $SKIP skipped"
[[ "$FAIL" -eq 0 ]]
