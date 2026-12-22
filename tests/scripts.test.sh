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

cleanup() {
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
ok()  { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1" >&2; }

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

echo "==> tools/pin-clis.sh tests"

PIN_FLEET="$TMPD/pin-fleet"
mkdir -p "$PIN_FLEET/tools" "$PIN_FLEET/hooks/lib/py" || exit 2
cp "$PIN_SCRIPT" "$PIN_FLEET/tools/pin-clis.sh" && chmod +x "$PIN_FLEET/tools/pin-clis.sh" || exit 2
cp "$REPO_ROOT/hooks/lib/py/cli_dispatch.py" "$PIN_FLEET/hooks/lib/py/cli_dispatch.py" || exit 2
cp "$REPO_ROOT/hooks/lib/py/policy.py" "$PIN_FLEET/hooks/lib/py/policy.py" || exit 2

PIN_SHIMS="$SHIM_ROOT/pin"
mkdir -p "$PIN_SHIMS" && chmod 700 "$PIN_SHIMS" || exit 2
for b in agy codex grok; do
  printf '#!/bin/sh\necho %s\n' "$b" > "$PIN_SHIMS/$b" && chmod 755 "$PIN_SHIMS/$b" || exit 2
done

# Invalid args exit 2 without touching pin file.
rc=0
env -i PATH="$PIN_SHIMS:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$PIN_FLEET/tools/pin-clis.sh" --help >/dev/null 2>&1 || rc=$?
rc2=0
env -i PATH="$PIN_SHIMS:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$PIN_FLEET/tools/pin-clis.sh" --chek >/dev/null 2>&1 || rc2=$?
rc3=0
env -i PATH="$PIN_SHIMS:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$PIN_FLEET/tools/pin-clis.sh" --check extra >/dev/null 2>&1 || rc3=$?
[[ "$rc" -eq 2 && "$rc2" -eq 2 && "$rc3" -eq 2 && ! -e "$PIN_FLEET/tools/cli-sha256" ]] \
  && ok "pin-clis rejects invalid args without creating pin file" \
  || bad "pin-clis invalid args failed ($rc/$rc2/$rc3)"

# Missing pin file: --check exits 1.
rc=0
env -i PATH="$PIN_SHIMS:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$PIN_FLEET/tools/pin-clis.sh" --check >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 1 ]] && ok "pin-clis --check exits 1 when pin file missing" \
                  || bad "pin-clis --check missing returned rc=$rc (want 1)"

# Write pins, verify mode 0644 + 3 valid 64-hex lines + --check exit 0.
wrc=0
env -i PATH="$PIN_SHIMS:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$PIN_FLEET/tools/pin-clis.sh" >/dev/null 2>&1 || wrc=$?
crc=0
env -i PATH="$PIN_SHIMS:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$PIN_FLEET/tools/pin-clis.sh" --check >/dev/null 2>&1 || crc=$?
left_ok=1
leftovers="$(count_matches "$PIN_FLEET/tools" '.cli-sha256.*')" || left_ok=0
if [[ "$wrc" -eq 0 && "$crc" -eq 0 && "$left_ok" -eq 1 && "$(file_mode "$PIN_FLEET/tools/cli-sha256")" == "644" \
   && "$leftovers" == "0" ]] \
   && python3 -I -B -c '
import re, sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
assert len(lines) == 3, lines
for want, line in zip(("agy", "codex", "grok"), lines):
    assert re.fullmatch(rf"{want} [0-9a-f]{{64}}", line), line
' "$PIN_FLEET/tools/cli-sha256"; then
  ok "pin-clis writes 3 exact 64-hex pins (0644), --check passes, zero temp leftovers"
else
  bad "pin-clis write/check failed (wrc=$wrc crc=$crc left_ok=$left_ok leftovers=$leftovers)"
fi

cp "$PIN_FLEET/tools/cli-sha256" "$TMPD/pin.ref" || exit 2

# Mutate one shim: --check exits 1 without overwriting pin.
printf '# upgraded\n' >> "$PIN_SHIMS/codex"
rc=0
env -i PATH="$PIN_SHIMS:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$PIN_FLEET/tools/pin-clis.sh" --check >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 1 ]] && cmp -s "$TMPD/pin.ref" "$PIN_FLEET/tools/cli-sha256"; then
  ok "pin-clis --check detects stale pin without mutating cli-sha256"
else
  bad "pin-clis stale check failed (rc=$rc)"
fi

# Missing backend (grok absent): exits 127 and leaves existing cli-sha256 byte-identical.
# Use an isolated fleet copy whose cli_dispatch.py wrapper returns 127 only for grok,
# so this test cannot fake-pass on missing bash or find a host-installed /opt/homebrew/bin/grok.
MISS_FLEET="$TMPD/pin-miss-fleet"
cp -R "$PIN_FLEET" "$MISS_FLEET" || exit 2
mv "$MISS_FLEET/hooks/lib/py/cli_dispatch.py" "$MISS_FLEET/hooks/lib/py/cli_dispatch_real.py" || exit 2
cat > "$MISS_FLEET/hooks/lib/py/cli_dispatch.py" <<'PY'
import os
import sys

if sys.argv[-1:] == ["grok"]:
    sys.exit(127)
_PY_DIR = os.path.dirname(os.path.realpath(__file__))
if _PY_DIR not in sys.path:
    sys.path.insert(0, _PY_DIR)
import cli_dispatch_real  # noqa: E402
sys.exit(cli_dispatch_real.main())
PY
PARTIAL_SHIMS="$SHIM_ROOT/pin-partial"
mkdir -p "$PARTIAL_SHIMS" && chmod 700 "$PARTIAL_SHIMS" || exit 2
cp "$PIN_SHIMS/agy" "$PARTIAL_SHIMS/agy"
cp "$PIN_SHIMS/codex" "$PARTIAL_SHIMS/codex"
miss_out=""
rc=0
miss_out="$(env -i PATH="$PARTIAL_SHIMS:/usr/bin:/bin" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$MISS_FLEET/tools/pin-clis.sh" 2>&1)" || rc=$?
left_ok=1
leftovers="$(count_matches "$MISS_FLEET/tools" '.cli-sha256.*')" || left_ok=0
if [[ "$rc" -eq 127 && "$left_ok" -eq 1 && "$miss_out" == *"pin-clis: grok not found on PATH"* && "$leftovers" == "0" ]] \
   && cmp -s "$TMPD/pin.ref" "$MISS_FLEET/tools/cli-sha256"; then
  ok "F14: pin-clis exits 127 on missing grok with diagnostic and preserves existing cli-sha256 (zero leftovers)"
else
  bad "F14: pin-clis missing backend failed (rc=$rc leftovers=$leftovers out=[$miss_out])"
fi

# Untrusted /tmp backend: exits 2 and preserves existing cli-sha256.
UNTRUSTED_TMP="$(mktemp -d /tmp/pin-untrusted.XXXXXX)" || exit 2
cp "$PIN_SHIMS/agy" "$UNTRUSTED_TMP/agy" && chmod 755 "$UNTRUSTED_TMP/agy" || exit 2
rc=0
env -i PATH="$UNTRUSTED_TMP:$PIN_SHIMS:$PATH" HOME="$MIR_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$PIN_FLEET/tools/pin-clis.sh" >/dev/null 2>&1 || rc=$?
left_ok=1
leftovers="$(count_matches "$PIN_FLEET/tools" '.cli-sha256.*')" || left_ok=0
if [[ "$rc" -eq 2 && "$left_ok" -eq 1 && "$leftovers" == "0" ]] && cmp -s "$TMPD/pin.ref" "$PIN_FLEET/tools/cli-sha256"; then
  ok "F14: pin-clis rejects /tmp binary (rc=2) and preserves existing cli-sha256 (zero leftovers)"
else
  bad "F14: pin-clis untrusted backend failed (rc=$rc leftovers=$leftovers)"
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
echo "==> result: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
