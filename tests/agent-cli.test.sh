#!/usr/bin/env bash
#
# agent-cli.test.sh — end-to-end tests for tools/agent-cli.sh & cli_dispatch.py
# CLI modes (F21: help/usage, pin negative matrix with exact diagnostics & positive
# control, missing backend, lossless argv checks for codex/grok readonly dispatch,
# ordered fallback sequence agy->grok & agy->codex, signal/permanent/all-failed
# exits with distinct codes, --resolve/--hash-pin).
#
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 2
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)" || exit 2
DISPATCH_PY="$REPO_ROOT/hooks/lib/py/cli_dispatch.py"
LIVE_CONTRACT="$REPO_ROOT/config/agent-contract.tsv"
LIVE_ROUTES="$REPO_ROOT/config/cli-routes.tsv"
PY_BIN="$(command -v python3)" || { echo "FATAL: python3 missing" >&2; exit 2; }
TEST_BASH="${RUNNER_BASH:-${BASH:-/bin/bash}}"

TMPD="$(mktemp -d)" || { echo "FATAL: mktemp -d failed" >&2; exit 2; }
[[ -n "$TMPD" && -d "$TMPD" ]] || { echo "FATAL: invalid TMPD" >&2; exit 2; }
mkdir -p "${HOME}/.cache" || exit 2
SHIM_ROOT="$(mktemp -d "${HOME}/.cache/fleet-agent-cli-test.XXXXXX")" || exit 2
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

TEST_HOME="$TMPD/home"
mkdir -p "$TEST_HOME" || exit 2

PASS=0
FAIL=0
SKIP=0
ok()   { PASS=$((PASS + 1)); printf 'PASS  %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1" >&2; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP  %s\n' "$1"; }

pin_sha256() {
  "$PY_BIN" -I -B -c '
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        h.update(chunk)
print(h.hexdigest())
' "$1"
}

make_fleet() {
  local dst="$1" contract_src="${2:-$LIVE_CONTRACT}" routes_src="${3:-$LIVE_ROUTES}"
  mkdir -p "$dst/tools" "$dst/hooks" "$dst/config" || exit 2
  cp "$REPO_ROOT/tools/agent-cli.sh" "$dst/tools/agent-cli.sh" && chmod +x "$dst/tools/agent-cli.sh" || exit 2
  cp -R "$REPO_ROOT/hooks/lib" "$dst/hooks/lib" || exit 2
  cp "$contract_src" "$dst/config/agent-contract.tsv" || exit 2
  cp "$routes_src" "$dst/config/cli-routes.tsv" || exit 2
}

write_shims() {
  local dir="$1"
  mkdir -p "$dir" && chmod 700 "$dir" || exit 2
  local b
  for b in agy codex grok; do
    cat > "$dir/$b" <<EOF
#!/usr/bin/env bash
"$PY_BIN" -I -B -c '
import base64, json, os, sys
cap = os.environ.get("SHIM_CAP")
name = sys.argv[1]
argv = sys.argv[2:]
stdin_b64 = base64.b64encode(sys.stdin.buffer.read()).decode("ascii") if name == "codex" else ""
if cap:
    with open(cap, "w", encoding="utf-8") as fh:
        json.dump({"bin": name, "argv": argv, "stdin_b64": stdin_b64}, fh)
' "$b" "\$@"
printf 'ok-from-%s\n' "$b"
EOF
    chmod 755 "$dir/$b" || exit 2
  done
}

echo "==> agent-cli.sh end-to-end tests"

SHIMS="$SHIM_ROOT/std"
SHIMS_REAL="$(CDPATH='' cd -- "$SHIM_ROOT" && pwd -P)/std"
write_shims "$SHIMS"
AGY_HASH="$(pin_sha256 "$SHIMS/agy")" || exit 2
CODEX_HASH="$(pin_sha256 "$SHIMS/codex")" || exit 2
GROK_HASH="$(pin_sha256 "$SHIMS/grok")" || exit 2

FLEET="$TMPD/fleet"
make_fleet "$FLEET"
printf 'agy %s\ncodex %s\ngrok %s\n' "$AGY_HASH" "$CODEX_HASH" "$GROK_HASH" > "$FLEET/tools/cli-sha256" || exit 2
chmod 644 "$FLEET/tools/cli-sha256" || exit 2

# 1. Help / no args / unmapped role / trailing option arg.
for case_spec in "no-args:" "short-h:-h" "long-help:--help"; do
  label="${case_spec%%:*}"
  flag="${case_spec#*:}"
  out=""
  rc=0
  if [[ -z "$flag" ]]; then
    out="$(env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$FLEET/tools/agent-cli.sh" 2>&1)" || rc=$?
  else
    out="$(env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$FLEET/tools/agent-cli.sh" "$flag" 2>&1)" || rc=$?
  fi
  if [[ "$rc" -eq 2 && "$out" == *"usage:"* && "$out" == *"mark"* && "$out" == *"vorenus"* ]]; then
    ok "usage ($label) exits 2 and lists roles"
  else
    bad "usage ($label): rc=$rc out=[$out]"
  fi
done

cap="$TMPD/cap.txt"
rc=0
out="$(env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" SHIM_CAP="$cap" "$TEST_BASH" "$FLEET/tools/agent-cli.sh" nonexistent "hi" 2>&1)" || rc=$?
if [[ "$rc" -eq 2 && ! -e "$cap" && "$out" == *"no external CLI mapping"* ]]; then
  ok "unmapped role exits 2 without invoking shim"
else
  bad "unmapped role: rc=$rc out=[$out]"
fi

rc=0
out="$(env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" SHIM_CAP="$cap" "$TEST_BASH" "$FLEET/tools/agent-cli.sh" mark "hello" "--flag" 2>&1)" || rc=$?
if [[ "$rc" -eq 2 && ! -e "$cap" && "$out" == *"option-looking argument refused"* ]]; then
  ok "trailing option-looking argument refused with zero shim calls"
else
  bad "trailing option-looking argument: rc=$rc out=[$out]"
fi

# 2. Pin negative matrix with positive control and exact diagnostic assertions.
rm -f "$cap"
ctrl_so="$TMPD/ctrl.out"
ctrl_se="$TMPD/ctrl.err"
rm -f "$ctrl_so" "$ctrl_se"
ctrl_rc=0
env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" SHIM_CAP="$cap" "$TEST_BASH" "$FLEET/tools/agent-cli.sh" mark "ctrl" >"$ctrl_so" 2>"$ctrl_se" || ctrl_rc=$?
ctrl_out="$(cat "$ctrl_so")"
ctrl_err="$(cat "$ctrl_se")"
if [[ "$ctrl_rc" -eq 0 && "$ctrl_out" == "ok-from-agy" && "$ctrl_err" == *"agent-cli: model=gemini-helium-xhigh started"* && -f "$cap" ]]; then
  ok "pin positive control succeeds on isolated fleet template"
else
  bad "pin positive control failed: rc=$ctrl_rc out=[$ctrl_out] err=[$ctrl_err]"
fi

pin_neg_case() {
  local label="$1" pin_mode="$2"
  local pf="$TMPD/pin-neg-$label"
  local pf_real="" want_line="" first_line=""
  make_fleet "$pf"
  pf_real="$(CDPATH='' cd -- "$pf" && pwd -P)" || exit 2
  case "$pin_mode" in
    missing)
      rm -f "$pf/tools/cli-sha256" || exit 2
      want_line="agent-cli: cannot read or validate pin file $pf_real/tools/cli-sha256"
      ;;
    symlink)
      ln -s "$FLEET/tools/cli-sha256" "$pf/tools/cli-sha256" || exit 2
      want_line="agent-cli: cannot read or validate pin file $pf_real/tools/cli-sha256"
      ;;
    malformed)
      printf 'agy %s extra\n' "$AGY_HASH" > "$pf/tools/cli-sha256" || exit 2
      want_line="agent-cli: cannot read or validate pin file $pf_real/tools/cli-sha256"
      ;;
    duplicate)
      printf 'agy %s\nagy %s\n' "$AGY_HASH" "$AGY_HASH" > "$pf/tools/cli-sha256" || exit 2
      want_line="agent-cli: cannot read or validate pin file $pf_real/tools/cli-sha256"
      ;;
    absent)
      printf 'codex %s\ngrok %s\n' "$CODEX_HASH" "$GROK_HASH" > "$pf/tools/cli-sha256" || exit 2
      chmod 644 "$pf/tools/cli-sha256" || exit 2
      want_line="agent-cli: no sha256 pin for agy in $pf_real/tools/cli-sha256"
      ;;
    shorthex)
      printf 'agy %.63s\n' "$AGY_HASH" > "$pf/tools/cli-sha256" || exit 2
      want_line="agent-cli: cannot read or validate pin file $pf_real/tools/cli-sha256"
      ;;
    mismatch)
      printf 'agy %064d\n' 0 > "$pf/tools/cli-sha256" || exit 2
      chmod 644 "$pf/tools/cli-sha256" || exit 2
      want_line="agent-cli: sha256 mismatch for $SHIMS_REAL/agy: expected $(printf '%064d' 0) actual $AGY_HASH"
      ;;
  esac
  rm -f "$cap"
  local prc=0 pout=""
  pout="$(env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" SHIM_CAP="$cap" \
    "$TEST_BASH" "$pf/tools/agent-cli.sh" mark "hello" 2>&1)" || prc=$?
  first_line="${pout%%$'\n'*}"
  local match_ok=0
  if [[ "$pin_mode" == "mismatch" ]]; then
    [[ "$first_line" == "$want_line" ]] && match_ok=1
  else
    [[ "$pout" == "$want_line" ]] && match_ok=1
  fi
  if [[ "$prc" -eq 2 && ! -e "$cap" && "$match_ok" -eq 1 ]]; then
    ok "pin negative ($label) exits 2 with exact diagnostic and zero shim execution"
  else
    bad "pin negative ($label): rc=$prc cap=$([[ -e "$cap" ]] && echo yes || echo no) want=[$want_line] out=[$pout]"
  fi
}
pin_neg_case missing   missing
pin_neg_case symlink   symlink
pin_neg_case malformed malformed
pin_neg_case duplicate duplicate
pin_neg_case absent    absent
pin_neg_case shorthex  shorthex
pin_neg_case mismatch  mismatch

# 3. Missing backend binary on PATH returns 127 (guarded against fixed system fallback dirs).
EMPTY_BIN="$SHIM_ROOT/empty"
mkdir -p "$EMPTY_BIN" || exit 2
if [[ ! -x /opt/homebrew/bin/agy && ! -x /usr/local/bin/agy && ! -x /usr/bin/agy && ! -x /bin/agy ]]; then
  miss_out=""
  rc=0
  miss_out="$(env -i PATH="$EMPTY_BIN" HOME="$TEST_HOME" TMPDIR="$TMPD" "$TEST_BASH" "$FLEET/tools/agent-cli.sh" mark "hello" 2>&1)" || rc=$?
  if [[ "$rc" -eq 127 && "$miss_out" == *"agent-cli: agy not found"* ]]; then
    ok "missing backend binary exits 127 with diagnostic"
  else
    bad "missing backend binary: rc=$rc want=127 out=[$miss_out]"
  fi
  hp_miss_out=""
  rc=0
  hp_miss_out="$(env -i PATH="$EMPTY_BIN" HOME="$TEST_HOME" TMPDIR="$TMPD" "$PY_BIN" -I -B "$DISPATCH_PY" --hash-pin "$REPO_ROOT" agy 2>&1)" || rc=$?
  if [[ "$rc" -eq 127 && -z "$hp_miss_out" ]]; then
    ok "--hash-pin returns 127 when binary missing (empty output, invoked real python3)"
  else
    bad "--hash-pin missing: rc=$rc want=127 out=[$hp_miss_out]"
  fi
else
  skip "missing agy backend probe (agy installed in fixed system fallback dir)"
  skip "--hash-pin missing agy probe (agy installed in fixed system fallback dir)"
fi

# 4. codex (octavion) and grok (atia) readonly dispatch with lossless JSON argv + raw stdin byte assertions.
rm -f "$cap"
rc=0
out="$(env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" SHIM_CAP="$cap" "$TEST_BASH" "$FLEET/tools/agent-cli.sh" octavion "check plan" 2>/dev/null)" || rc=$?
if [[ "$rc" -eq 0 && "$out" == "ok-from-codex" && -f "$cap" ]] && "$PY_BIN" -I -B - "$cap" <<'PY'
import base64, json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    doc = json.load(fh)
assert doc["bin"] == "codex", doc
assert doc["argv"] == [
    "exec", "--ignore-user-config", "-s", "read-only",
    "-m", "gpt-6.2-sol", "-c", "model_reasoning_effort=xhigh", "-",
], doc["argv"]
assert base64.b64decode(doc["stdin_b64"]) == b"check plan\n", repr(base64.b64decode(doc["stdin_b64"]))
PY
then
  ok "octavion readonly codex dispatch matches exact lossless JSON argv and stdin bytes"
else
  bad "octavion readonly codex dispatch: rc=$rc out=[$out] got=[$(cat "$cap" 2>/dev/null)]"
fi

rm -f "$cap"
rc=0
out="$(env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" SHIM_CAP="$cap" "$TEST_BASH" "$FLEET/tools/agent-cli.sh" atia "check process" 2>/dev/null)" || rc=$?
if [[ "$rc" -eq 0 && "$out" == "ok-from-grok" && -f "$cap" ]] && "$PY_BIN" -I -B - "$cap" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    doc = json.load(fh)
assert doc["bin"] == "grok", doc
assert doc["argv"] == [
    "--sandbox", "read-only", "--tools", "read_file,grep,list_dir",
    "--model", "grok-4.7", "-p", "check process",
], doc["argv"]
assert doc["stdin_b64"] == "", doc["stdin_b64"]
PY
then
  ok "atia readonly grok dispatch matches exact lossless JSON argv"
else
  bad "atia readonly grok dispatch: rc=$rc out=[$out] got=[$(cat "$cap" 2>/dev/null)]"
fi

# Ordered fallback sequences (agy->grok readonly and agy->codex full clean git).
CLEAN_GIT="$TMPD/clean-git"
mkdir -p "$CLEAN_GIT" || exit 2
printf 'base\n' > "$CLEAN_GIT/app.txt" || exit 2
env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c core.hooksPath=/dev/null -C "$CLEAN_GIT" init -q || exit 2
env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c core.hooksPath=/dev/null -C "$CLEAN_GIT" config user.email "t@example.com" || exit 2
env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c core.hooksPath=/dev/null -C "$CLEAN_GIT" config user.name "T" || exit 2
env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c core.hooksPath=/dev/null -C "$CLEAN_GIT" add app.txt || exit 2
env -i PATH="$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git -c core.hooksPath=/dev/null -C "$CLEAN_GIT" commit -qm "init" || exit 2

FB_ROUTES="$TMPD/fb-routes.tsv"
# Derive synthetic routes from $LIVE_CONTRACT with targeted multi-attempt overrides (R2-B3-F17).
python3 -I -B - "$LIVE_CONTRACT" "$FB_ROUTES" <<'PY' || exit 2
import sys
contract_path, out_path = sys.argv[1], sys.argv[2]
overrides = {
    "anthory": ("full", "agy:m1,agy:m2,agy:m3"),
    "mark": ("readonly", "agy:m1,grok:m2"),
    "vorenus": ("full", "agy:m1,codex:m2"),
}
rows = []
with open(contract_path, encoding="utf-8") as fh:
    for raw in fh:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split("|")
        name, flag = parts[0], parts[4]
        if flag == "review_only":
            continue
        if name in overrides:
            mode, chain = overrides[name]
        elif flag == "review_cli":
            mode, chain = "readonly", "grok:m1"
        else:
            mode, chain = "full", "agy:m1"
        rows.append(f"{name}|{mode}|{chain}\n")
with open(out_path, "w", encoding="utf-8") as fh:
    fh.writelines(rows)
PY
FB_SHIMS="$SHIM_ROOT/fb"
mkdir -p "$FB_SHIMS" && chmod 700 "$FB_SHIMS" || exit 2
cat > "$FB_SHIMS/agy" <<'EOF'
#!/usr/bin/env bash
[ -n "${FB_SEQ:-}" ] && printf 'agy\n' >> "$FB_SEQ"
case "${A1_MODE:-fail1}" in
  sigkill)
    printf 'agy-before-sigkill\n'
    kill -KILL $$
    ;;
  perm2)
    printf 'agy-perm2\n'
    exit 2
    ;;
  fail3)
    printf 'agy-fail3\n'
    exit 3
    ;;
  *)
    printf 'agy-temp-fail\n'
    exit 1
    ;;
esac
EOF
cat > "$FB_SHIMS/grok" <<'EOF'
#!/usr/bin/env bash
[ -n "${FB_SEQ:-}" ] && printf 'grok\n' >> "$FB_SEQ"
printf 'grok-fallback-ok\n'
exit "${G_RC:-0}"
EOF
cat > "$FB_SHIMS/codex" <<'EOF'
#!/usr/bin/env bash
[ -n "${FB_SEQ:-}" ] && printf 'codex\n' >> "$FB_SEQ"
printf 'codex-fallback-ok\n'
exit 0
EOF
chmod 755 "$FB_SHIMS/agy" "$FB_SHIMS/grok" "$FB_SHIMS/codex" || exit 2
FB_FLEET="$TMPD/fb-fleet"
make_fleet "$FB_FLEET" "$LIVE_CONTRACT" "$FB_ROUTES"
FB_AGY_H="$(pin_sha256 "$FB_SHIMS/agy")" || exit 2
FB_CODEX_H="$(pin_sha256 "$FB_SHIMS/codex")" || exit 2
FB_GROK_H="$(pin_sha256 "$FB_SHIMS/grok")" || exit 2
printf 'agy %s\ncodex %s\ngrok %s\n' "$FB_AGY_H" "$FB_CODEX_H" "$FB_GROK_H" > "$FB_FLEET/tools/cli-sha256" || exit 2
chmod 644 "$FB_FLEET/tools/cli-sha256" || exit 2

FB_SEQ="$TMPD/fb-seq.log"
: > "$FB_SEQ"
rc=0
out="$(env -i PATH="$FB_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" FB_SEQ="$FB_SEQ" A1_MODE=fail1 G_RC=0 "$TEST_BASH" "$FB_FLEET/tools/agent-cli.sh" mark "ro fallback" 2>/dev/null)" || rc=$?
seq_ro="$(tr '\n' ',' < "$FB_SEQ")"
if [[ "$rc" -eq 0 && "$out" == "grok-fallback-ok" && "$seq_ro" == "agy,grok," ]]; then
  ok "readonly multi-attempt route falls back in order agy->grok"
else
  bad "readonly fallback agy->grok: rc=$rc seq=[$seq_ro] out=[$out]"
fi

: > "$FB_SEQ"
rc=0
out="$(cd "$CLEAN_GIT" && env -i PATH="$FB_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" FB_SEQ="$FB_SEQ" A1_MODE=fail1 "$TEST_BASH" "$FB_FLEET/tools/agent-cli.sh" vorenus "codex fallback" 2>/dev/null)" || rc=$?
seq_xv="$(tr '\n' ',' < "$FB_SEQ")"
if [[ "$rc" -eq 0 && "$out" == "codex-fallback-ok" && "$seq_xv" == "agy,codex," ]]; then
  ok "full cross-vendor route falls back in order agy->codex on clean git repo"
else
  bad "full fallback agy->codex: rc=$rc seq=[$seq_xv] out=[$out]"
fi

: > "$FB_SEQ"
rc=0
out="$(env -i PATH="$FB_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" FB_SEQ="$FB_SEQ" A1_MODE=sigkill "$TEST_BASH" "$FB_FLEET/tools/agent-cli.sh" mark "sig" 2>/dev/null)" || rc=$?
seq_sig="$(tr '\n' ',' < "$FB_SEQ")"
if [[ "$rc" -eq 137 && "$out" == "agy-before-sigkill" && "$seq_sig" == "agy," ]]; then
  ok "signal exit (137) aborts fallback (seq=agy) and preserves stdout"
else
  bad "signal exit (137): rc=$rc seq=[$seq_sig] out=[$out]"
fi

: > "$FB_SEQ"
rc=0
out="$(env -i PATH="$FB_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" FB_SEQ="$FB_SEQ" A1_MODE=perm2 "$TEST_BASH" "$FB_FLEET/tools/agent-cli.sh" mark "perm" 2>/dev/null)" || rc=$?
seq_perm="$(tr '\n' ',' < "$FB_SEQ")"
if [[ "$rc" -eq 2 && "$out" == "agy-perm2" && "$seq_perm" == "agy," ]]; then
  ok "permanent exit (2) aborts fallback (seq=agy) and preserves stdout"
else
  bad "permanent exit (2): rc=$rc seq=[$seq_perm] out=[$out]"
fi

: > "$FB_SEQ"
so="$TMPD/allfail.out"
se="$TMPD/allfail.err"
rc=0
env -i PATH="$FB_SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" FB_SEQ="$FB_SEQ" A1_MODE=fail3 G_RC=7 \
  "$TEST_BASH" "$FB_FLEET/tools/agent-cli.sh" mark "fail all" >"$so" 2>"$se" || rc=$?
seq_af="$(tr '\n' ',' < "$FB_SEQ")"
if [[ "$rc" -eq 7 && "$seq_af" == "agy,grok," && "$(cat "$so")" == "grok-fallback-ok" ]] \
   && grep -q 'all models failed; last exit 7' "$se"; then
  ok "all attempts failing (3 then 7) returns last exit (7), ordered sequence, stdout, and summary"
else
  bad "all attempts failing: rc=$rc seq=[$seq_af] stdout=[$(cat "$so")] stderr=[$(cat "$se")]"
fi

# 5. cli_dispatch.py --resolve and --hash-pin modes.
res_out=""
rc=0
res_out="$(env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$PY_BIN" -I -B "$DISPATCH_PY" --resolve "$REPO_ROOT" agy 2>&1)" || rc=$?
if [[ "$rc" -eq 0 && "$res_out" == "$SHIMS_REAL/agy" ]]; then
  ok "--resolve returns exact physical path for agy"
else
  bad "--resolve valid: rc=$rc got=[$res_out] want=[$SHIMS_REAL/agy]"
fi

hp_out=""
rc=0
hp_out="$(env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$PY_BIN" -I -B "$DISPATCH_PY" --hash-pin "$REPO_ROOT" agy 2>&1)" || rc=$?
if [[ "$rc" -eq 0 && "$hp_out" == "agy $AGY_HASH" ]]; then
  ok "--hash-pin returns exact '<backend> <64-hex>' digest"
else
  bad "--hash-pin valid: rc=$rc out=[$hp_out]"
fi

UNTRUSTED_TMP="$(mktemp -d /tmp/agent-cli-e2e-untrusted.XXXXXX)" || exit 2
cp "$SHIMS/agy" "$UNTRUSTED_TMP/agy" && chmod 755 "$UNTRUSTED_TMP/agy" || exit 2
rc=0
env -i PATH="$UNTRUSTED_TMP:$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$PY_BIN" -I -B "$DISPATCH_PY" --resolve "$REPO_ROOT" agy >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 126 ]]; then
  ok "--resolve rejects binary under /tmp with rc=126"
else
  bad "--resolve /tmp: rc=$rc want=126"
fi

rc=0
env -i PATH="$SHIMS:$PATH" HOME="$TEST_HOME" TMPDIR="$TMPD" "$PY_BIN" -I -B "$DISPATCH_PY" --resolve "$REPO_ROOT" >/dev/null 2>&1 || rc=$?
if [[ "$rc" -eq 2 ]]; then
  ok "--resolve with wrong arity returns 2"
else
  bad "--resolve arity: rc=$rc want=2"
fi

echo
echo "==> result: $PASS passed, $FAIL failed, $SKIP skipped"
[[ "$FAIL" -eq 0 ]]
