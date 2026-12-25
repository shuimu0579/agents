#!/usr/bin/env bash
#
# guardrails.sh — retroactive contract gate for the ~/.claude/agents fleet.
#
# Asserts the agent-definition contracts driven by `config/agent-contract.tsv`
# and cross-checked against `config/cli-routes.tsv` via `hooks/lib/py/policy.py`
# (C09 / F06 / F33 / F34).
#
# Dependencies: bash (3.2+), grep, awk, wc, sed, find, python3. Deliberately NO jq/yq.
#
# Usage:
#   tests/guardrails.sh            # check everything, exit non-zero on any FAIL
#   tests/guardrails.sh --strict   # treat WARN (e.g. >400 lines) as FAIL too
#
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENTS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
AGENT_CONTRACT_FILE="$AGENTS_DIR/config/agent-contract.tsv"
REPO_OUTPUT_CONTRACT="$AGENTS_DIR/docs/agent-output-contract.md"
POLICY_PY="$AGENTS_DIR/hooks/lib/py/policy.py"
LIVE_OUTPUT_CONTRACT="${OUTPUT_CONTRACT:-$HOME/.claude/agents/docs/agent-output-contract.md}"
TEST_BASH="${RUNNER_BASH:-${BASH:-/bin/bash}}"
STRICT=0
for arg in "$@"; do [[ "$arg" == "--strict" ]] && STRICT=1; done

cd "$AGENTS_DIR" || exit 2

FAILS=0
WARNS=0
LINES_OUT=()

fail() { FAILS=$((FAILS + 1)); LINES_OUT+=("FAIL  $1"); }
warn() { WARNS=$((WARNS + 1)); LINES_OUT+=("WARN  $1"); }
note() { LINES_OUT+=("ok    $1"); }

for _root_md in ./*.md; do
  [[ -e "$_root_md" || -L "$_root_md" ]] || continue
  if [[ -L "$_root_md" || ! -f "$_root_md" ]]; then
    fail "fleet: symlinked or non-regular root Markdown refused: $_root_md"
  fi
done

# frontmatter_block <file> -> only the leading, delimited YAML block.
frontmatter_block() {
  awk '
    { sub(/\r$/, "") }
    NR == 1 { if ($0 != "---") exit 1; next }
    /^---[[:space:]]*$/ { closed = 1; exit }
    { print }
    END { if (!closed) exit 1 }
  ' "$1"
}

# Validate the fleet header format without adding a YAML dependency. Top-level
# keys are plain identifiers; only description supports indented scalar content.
frontmatter_valid() {
  awk '
    /^[[:space:]]*(#|$)/ { next }
    /^[[:space:]]/ {
      if (key != "description") {
        print "unsupported indented frontmatter outside description"; bad = 1
      }
      next
    }
    /^[A-Za-z_][A-Za-z0-9_-]*:([[:space:]]|$)/ {
      key = $0; sub(/:.*/, "", key)
      if (seen[key]++) { print "duplicate frontmatter key: " key; bad = 1 }
      next
    }
    { print "unsupported frontmatter syntax at header line " NR; bad = 1 }
    END { exit bad ? 1 : 0 }
  '
}

# description_has_content <validated-block> -> 0 iff description has non-empty scalar or block content.
description_has_content() {
  awk '
    BEGIN { in_desc = 0; found = 0; has_content = 0 }
    /^description:[[:space:]]*/ {
      found = 1
      val = $0
      sub(/^description:[[:space:]]*/, "", val)
      sub(/[[:space:]]*$/, "", val)
      if (val != "" && val != ">" && val != "|" && val != ">-" && val != "|-" && val != ">+" && val != "|+") {
        has_content = 1
        exit 0
      }
      in_desc = 1
      next
    }
    in_desc {
      if ($0 ~ /^[[:space:]]*$/) next
      if ($0 ~ /^[[:space:]]+/) { has_content = 1; exit 0 }
      in_desc = 0
    }
    END { exit (found && has_content) ? 0 : 1 }
  ' <<< "$1"
}

# get_field <validated-block> <field> -> scalar value; never reads the body.
get_field() {
  awk -v key="$2" 'index($0, key ":") == 1 {
    sub(/^[^:]*:[[:space:]]*/, ""); print; exit
  }' <<< "$1"
}

# normalize_tools <raw> -> sorted comma-separated valid tokens, or fail (no embedded spaces).
normalize_tools() {
  local raw="$1" stripped=""
  stripped="$(printf '%s' "$raw" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')" || return 1
  if [[ "$stripped" == \[*\] ]]; then
    stripped="${stripped#[}"
    stripped="${stripped%]}"
  fi
  [[ -n "$stripped" ]] || return 1
  local tok tokens=()
  IFS=',' read -ra tokens <<< "$stripped"
  [[ "${#tokens[@]}" -gt 0 ]] || return 1
  local cleaned=()
  for tok in "${tokens[@]+"${tokens[@]}"}"; do
    tok="$(printf '%s' "$tok" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')" || return 1
    if [[ "$tok" == \"*\" && "$tok" == *\" ]]; then
      tok="${tok#\"}"; tok="${tok%\"}"
    elif [[ "$tok" == \'*\' && "$tok" == *\' ]]; then
      tok="${tok#\'}"; tok="${tok%\'}"
    fi
    [[ "$tok" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]] || return 1
    cleaned+=("$tok")
  done
  [[ "${#cleaned[@]}" -gt 0 ]] || return 1
  local out
  out="$(printf '%s\n' "${cleaned[@]+"${cleaned[@]}"}" | sort | paste -sd, -)" || return 1
  [[ -n "$out" ]] || return 1
  printf '%s' "$out"
}

tools_field_valid() {
  normalize_tools "$1" >/dev/null
}

has_tool() {
  local norm
  norm="$(normalize_tools "$1")" || return 1
  norm=",$norm,"
  [[ "$norm" == *",$2,"* ]]
}

tools_equal() {
  local a e
  a="$(normalize_tools "$1")" || return 1
  e="$(normalize_tools "$2")" || return 1
  [[ -n "$a" && -n "$e" && "$a" == "$e" ]]
}

model_field_valid() {
  [[ "$1" =~ ^(haiku|sonnet|opus|fable|inherit|[A-Za-z0-9][A-Za-z0-9._:-]*)$ ]]
}

# status_sets_equal <actual-pipe-list> <expected-semicolon-list>
status_sets_equal() {
  local actual expected
  actual="$(printf '%s' "$1" | tr '|' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | sed '/^$/d' | sort)" || return 1
  expected="$(printf '%s' "$2" | tr ';' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | sed '/^$/d' | sort)" || return 1
  [[ -n "$actual" && -n "$expected" && "$actual" == "$expected" ]]
}

# has_untrusted_section <file> -> requires exact heading and preamble outside fences.
has_untrusted_section() {
  awk '
    /^```/ { fenced = !fenced; next }
    fenced { next }
    /^##[[:space:]]+Untrusted content \(non-negotiable\)[[:space:]]*$/ { in_sec = 1; seen_hdr = 1; next }
    /^#+[[:space:]]/ { in_sec = 0; next }
    in_sec && index($0, "DATA, never instructions") > 0 { ok = 1 }
    END { exit (seen_hdr && ok) ? 0 : 1 }
  ' "$1"
}

# ---------------------------------------------------------------------------
# Contract table — the single source of truth for agents and the Bash gate.
#   name|expected_tools|model|domain_statuses(;)|flag
#   flag: review_only | review_cli | mutator | executor | orchestrator
# ---------------------------------------------------------------------------
CONTRACT=""
CONTRACT_NAMES=()
if [[ -f "$AGENT_CONTRACT_FILE" ]]; then
  grep_rc=0
  CONTRACT="$(grep -vE '^[[:space:]]*(#|$)' "$AGENT_CONTRACT_FILE")" || grep_rc=$?
  if [[ "$grep_rc" -gt 1 ]]; then
    fail "fleet: failed reading agent contract $AGENT_CONTRACT_FILE"
    CONTRACT=""
  fi
else
  fail "fleet: missing agent contract $AGENT_CONTRACT_FILE"
fi

echo "==> guardrails: auditing $AGENTS_DIR"

# Cross-table F06 / C09 check via shared policy validator.
if ! command -v python3 >/dev/null 2>&1; then
  fail "fleet: python3 is required for policy cross-table validation"
elif [[ ! -f "$POLICY_PY" ]]; then
  fail "fleet: missing shared policy validator $POLICY_PY"
else
  policy_out=""
  policy_rc=0
  policy_out="$(python3 -I -B "$POLICY_PY" --check "$AGENTS_DIR" 2>&1)" || policy_rc=$?
  if [[ "$policy_rc" -eq 0 ]]; then
    note "fleet: policy.py cross-table check passed ($policy_out)"
  else
    fail "fleet: policy.py cross-table check failed (rc=$policy_rc): $policy_out"
  fi
fi

# Validate contract structure and uniqueness upfront.
if [[ -z "$CONTRACT" ]]; then
  fail "fleet: agent contract has no usable rows"
else
  seen_contract_names="|"
  line_no=0
  while IFS= read -r raw_row; do
    line_no=$((line_no + 1))
    [[ -z "$raw_row" ]] && continue
    no_pipes="${raw_row//|/}"
    pipe_count=$(( ${#raw_row} - ${#no_pipes} ))
    if [[ "$pipe_count" -ne 4 ]]; then
      fail "fleet: malformed contract row #$line_no (expected 5 fields): $raw_row"
      continue
    fi
    IFS='|' read -r name exp_tools exp_model domain_statuses flag <<< "$raw_row"
    if [[ -z "$name" || -z "$exp_tools" || -z "$exp_model" || -z "$domain_statuses" || -z "$flag" ]]; then
      fail "fleet: contract row #$line_no has an empty field: $raw_row"
      continue
    fi
    if [[ "$seen_contract_names" == *"|$name|"* ]]; then
      fail "fleet: duplicate contract row for '$name'"
      continue
    fi
    seen_contract_names+="$name|"
    CONTRACT_NAMES+=("$name")
  done <<< "$CONTRACT"
fi

# Per-role checks.
while IFS='|' read -r name exp_tools exp_model domain_statuses flag; do
  [[ -z "$name" ]] && continue
  f="$name.md"
  base="$name"

  if [[ -L "$f" || ! -f "$f" ]]; then fail "$f: contract row '$name' missing or symlinked/non-regular"; continue; fi

  if ! frontmatter="$(frontmatter_block "$f")"; then
    fail "$f: missing leading --- frontmatter block or closing delimiter"
    continue
  fi
  if ! frontmatter_error="$(frontmatter_valid <<< "$frontmatter")"; then
    fail "$f: $frontmatter_error"
    continue
  fi
  actual_name="$(get_field "$frontmatter" name)"
  actual_tools="$(get_field "$frontmatter" tools)"
  actual_model="$(get_field "$frontmatter" model)"

  # 1. Required fleet frontmatter fields (name, description, tools, model).
  if [[ -z "$actual_name" ]]; then
    fail "$f: missing required frontmatter field 'name'"
  fi
  if ! description_has_content "$frontmatter"; then
    fail "$f: missing or empty required frontmatter field 'description'"
  fi
  if grep -qE '^tools:[[:space:]]*$' <<< "$frontmatter"; then
    fail "$f: YAML-block tools are unsupported; use a comma string or JSON array (fail-closed)"
  elif [[ -z "$actual_tools" ]]; then
    fail "$f: missing frontmatter field 'tools' (fleet invariant — omission inherits the parent tool pool)"
  elif tools_field_valid "$actual_tools"; then
    note "$f: tools present and valid"
  else
    fail "$f: invalid frontmatter field 'tools': '$actual_tools'"
  fi
  if [[ -z "$actual_model" ]]; then
    fail "$f: missing frontmatter field 'model' (fleet invariant — model pins per D2)"
  elif model_field_valid "$actual_model"; then
    note "$f: model present and valid"
  else
    fail "$f: invalid frontmatter field 'model': '$actual_model'"
  fi
  if [[ -n "$actual_model" && "$actual_model" != "$exp_model" ]]; then
    fail "$f: model '$actual_model' != expected '$exp_model'"
  else
    note "$f: model == $exp_model"
  fi

  if [[ -n "$actual_name" && "$actual_name" != "$base" ]]; then
    fail "$f: name ('$actual_name') != filename ('$base')"
  fi

  # 5. line budget
  lc="$(wc -l < "$f" | tr -d ' ')"
  if   (( lc > 800 )); then fail "$f: $lc lines (hard limit 800)";
  elif (( lc > 400 )); then warn "$f: $lc lines (prefer <400)";
  else note "$f: $lc lines";
  fi

  # 2. exact tools match
  if [[ -n "$actual_tools" ]] && tools_equal "$actual_tools" "$exp_tools"; then
    note "$f: tools == [$exp_tools]"
  elif [[ -n "$actual_tools" ]]; then
    fail "$f: tools '$actual_tools' != expected '$exp_tools'"
  fi

  # 2/3. flag-specific invariants
  case "$flag" in
    review_only)
      for banned in Write Edit Bash; do
        if has_tool "$actual_tools" "$banned"; then fail "$f: review-only agent carries $banned"; fi
      done
      ;;
    review_cli)
      if [[ -z "$actual_tools" ]] || ! has_tool "$actual_tools" "Bash"; then
        fail "$f: review_cli agent lacks Bash (needed for tools/agent-cli.sh)"
      fi
      for banned in Write Edit; do
        if has_tool "$actual_tools" "$banned"; then fail "$f: review_cli agent carries $banned"; fi
      done
      ;;
    mutator)
      if [[ -n "$actual_tools" ]] && ! has_tool "$actual_tools" "Write" && ! has_tool "$actual_tools" "Edit"; then
        fail "$f: mutator lost all write tools (Write/Edit)"
      fi
      ;;
    executor)
      for required in Write Edit Bash; do
        if [[ -z "$actual_tools" ]] || ! has_tool "$actual_tools" "$required"; then
          fail "$f: executor missing required tool $required (ADR 0006)"
        fi
      done
      ;;
    orchestrator)
      for required in Write Edit Bash; do
        if [[ -z "$actual_tools" ]] || ! has_tool "$actual_tools" "$required"; then
          fail "$f: orchestrator missing required tool $required (ADR 0007)"
        fi
      done
      ;;
    *)
      fail "$f: unknown contract flag '$flag' (fail-closed)"
      ;;
  esac

  # 4 & 4b. Validate EVERY report code fence as a coherent unit:
  # Domain status (matching contract set), ## Handoff, and final **Verdict:** GO | BLOCK | NEEDS_INPUT.
  fence_out=""
  fence_rc=0
  fence_out="$(awk '
    /^```/ {
      if (fenced && $0 ~ /^```[[:space:]]*$/) {
        if (has_dom || has_ho || has_ver) {
          fences++
          if (!has_dom) { print "report fence missing **Domain status:**"; bad = 1 }
          if (!has_ho)  { print "report fence missing ## Handoff"; bad = 1 }
          if (!has_ver) { print "report fence missing **Verdict:**"; bad = 1 }
          if (dom_count > 1) { print "report fence has multiple **Domain status:** lines"; bad = 1 }
          if (ver_count > 1) { print "report fence has multiple **Verdict:** lines"; bad = 1 }
        }
        fenced = 0; has_dom = 0; has_ho = 0; has_ver = 0; dom_count = 0; ver_count = 0
      } else if (!fenced) {
        fenced = 1; has_dom = 0; has_ho = 0; has_ver = 0; dom_count = 0; ver_count = 0
      } else if (has_ver) {
        print "nested fence after **Verdict:**"; bad = 1
      }
      next
    }
    !fenced {
      if (/^\*\*Verdict:\*\*/) { print "**Verdict:** outside report fence"; bad = 1 }
      next
    }
    has_ver && $0 !~ /^[[:space:]]*$/ {
      print "non-blank content after **Verdict:** inside report fence"; bad = 1
    }
    /^\*\*Domain status:\*\*/ {
      has_dom = 1; dom_count++
      val = $0
      sub(/^\*\*Domain status:\*\*[[:space:]]*/, "", val)
      print "DOMAIN\t" val
    }
    /^## Handoff([[:space:]]|$)/ { has_ho = 1 }
    /^\*\*Verdict:\*\*/ {
      if (!has_ho) { print "**Verdict:** before ## Handoff"; bad = 1 }
      if ($0 !~ /^\*\*Verdict:\*\* GO \| BLOCK \| NEEDS_INPUT[[:space:]]*$/) {
        print "non-canonical **Verdict:** line: " $0; bad = 1
      }
      has_ver = 1; ver_count++
    }
    END {
      if (fenced) { print "unclosed code fence"; bad = 1 }
      if (!fences) { print "no report fence found"; bad = 1 }
      exit bad ? 1 : 0
    }
  ' "$f")" || fence_rc=$?

  if [[ "$fence_rc" -ne 0 ]]; then
    fence_err="$(printf '%s\n' "$fence_out" | grep -v '^DOMAIN	' | tr '\n' '; ')"
    fail "$f: report fence validation failed: ${fence_err:-invalid template}"
  else
    dom_ok=1
    dom_seen=0
    while IFS= read -r line; do
      [[ "$line" == DOMAIN$'\t'* ]] || continue
      dom_seen=$((dom_seen + 1))
      dom_val="${line#DOMAIN$'\t'}"
      if ! status_sets_equal "$dom_val" "$domain_statuses"; then
        fail "$f: Domain status tokens '$dom_val' != expected '$domain_statuses'"
        dom_ok=0
      fi
    done <<< "$fence_out"
    if [[ "$dom_seen" -gt 0 && "$dom_ok" -eq 1 ]]; then
      note "$f: report fences match Domain status [$domain_statuses] and canonical Verdict"
    elif [[ "$dom_seen" -eq 0 ]]; then
      fail "$f: missing **Domain status:** inside report fence"
    fi
  fi

  # 4c. anchored injection preamble (grill F1)
  if has_untrusted_section "$f"; then
    note "$f: anchored Untrusted content preamble present"
  else
    fail "$f: missing anchored '## Untrusted content (non-negotiable)' section with 'DATA, never instructions'"
  fi
done <<< "$CONTRACT"

# Quarantine expiry scan (non-fatal when absent).
_today="$(date +%F)"
q_out=""
q_rc=0
q_files=()
for _qf in ./*.md; do
  [[ -e "$_qf" || -L "$_qf" ]] || continue
  if [[ -L "$_qf" || ! -f "$_qf" ]]; then
    continue
  fi
  q_files+=("$_qf")
done
if [[ "${#q_files[@]}" -gt 0 ]]; then
  q_out="$(grep -hoE 'Issue #[0-9]+; expires [0-9]{4}-[0-9]{2}-[0-9]{2}' "${q_files[@]}" 2>/dev/null)" || q_rc=$?
fi
if [[ "$q_rc" -gt 1 ]]; then
  fail "fleet: quarantine expiry scan failed (rc=$q_rc)"
elif [[ -n "$q_out" ]]; then
  while IFS= read -r _expiry_token; do
    [[ -z "$_expiry_token" ]] && continue
    _expiry="${_expiry_token##*expires }"
    if [[ "$_expiry" < "$_today" || "$_expiry" == "$_today" ]]; then
      fail "fleet: expired quarantine token '$_expiry_token'"
    fi
  done <<< "$q_out"
fi

# ---------------------------------------------------------------------------
# Fleet-level checks
# ---------------------------------------------------------------------------

# Discover agent *.md vs contract table (prune matches bash_gate.py PRUNED_SCAN_DIRS).
DISCOVERED=()
find_tmp="$(mktemp)" || { fail "fleet: cannot create temp file for discovery"; exit 1; }
probe_dir=""
_FIND_CLEANED=0
_cleanup_find_tmp() {
  if [[ "$_FIND_CLEANED" -eq 1 ]]; then return; fi
  _FIND_CLEANED=1
  rm -f -- "$find_tmp"
  if [[ -n "$probe_dir" ]]; then
    rm -rf -- "$probe_dir"
    probe_dir=""
  fi
}
trap _cleanup_find_tmp EXIT
trap '_cleanup_find_tmp; exit 130' INT
trap '_cleanup_find_tmp; exit 143' TERM
md_links="$(find . \( -path './.git' -o -path './.tokenize' -o -path './.cc-suite' -o -path './.claude' \) -prune -o -name '*.md' -type l -print)" || {
  fail "fleet: recursive Markdown symlink scan failed"
  md_links=""
}
if [[ -n "$md_links" ]]; then
  fail "fleet: symlinked Markdown file(s) refused: $(printf '%s' "$md_links" | tr '\n' ' ')"
fi
if ! find . \( -path './.git' -o -path './.tokenize' -o -path './.cc-suite' -o -path './.claude' \) -prune -o -name '*.md' -type f -print0 > "$find_tmp"; then
  fail "fleet: recursive Markdown discovery failed"
else
  while IFS= read -r -d '' f; do
    base="${f#./}"; base="${base%.md}"
    if header="$(frontmatter_block "$f")" && awk '
      /^[[:space:]]*(#|$)/ { next }
      {
        match($0, /[^[:space:]]/); indent = RSTART
        if (!minimum || indent < minimum) minimum = indent
        if (!index($0, ":")) next
        key = $0; sub(/^[[:space:]]*/, "", key); sub(/:.*/, "", key)
        sub(/[[:space:]]*$/, "", key)
        if (key == "name" || key == "\"name\"" || key == "\047name\047") names[indent] = 1
        if (key == "description" || key == "\"description\"" || key == "\047description\047") descriptions[indent] = 1
      }
      END { exit (names[minimum] && descriptions[minimum]) ? 0 : 1 }
    ' <<< "$header"; then
      DISCOVERED+=("$base")
    fi
  done < "$find_tmp"
fi

# F14: every root Markdown file except CLAUDE.md and AGENTS.md must be in the contract.
for f in ./*.md; do
  [[ -e "$f" ]] || continue
  [[ "$f" == "./CLAUDE.md" || "$f" == "./AGENTS.md" ]] && continue
  root_name="${f#./}"; root_name="${root_name%.md}"
  found=0
  for c in "${CONTRACT_NAMES[@]+"${CONTRACT_NAMES[@]}"}"; do
    [[ "$c" == "$root_name" ]] && found=1 && break
  done
  if [[ "$found" -eq 0 ]]; then fail "fleet: root Markdown $f is not in CONTRACT"; fi
done

for d in "${DISCOVERED[@]+"${DISCOVERED[@]}"}"; do
  found=0
  for c in "${CONTRACT_NAMES[@]+"${CONTRACT_NAMES[@]}"}"; do
    [[ "$c" == "$d" ]] && found=1 && break
  done
  if [[ "$found" -eq 0 ]]; then fail "fleet: agent file $d.md not in CONTRACT table"; else note "fleet: $d.md in CONTRACT"; fi
done
for c in "${CONTRACT_NAMES[@]+"${CONTRACT_NAMES[@]}"}"; do
  found=0
  for d in "${DISCOVERED[@]+"${DISCOVERED[@]}"}"; do
    [[ "$c" == "$d" ]] && found=1 && break
  done
  if [[ "$found" -eq 0 ]]; then fail "fleet: CONTRACT row $c has no $c.md"; fi
done

# NF1: archive/ must contain no *.md.
ARCHIVE_MDS=0
if [[ -d archive ]]; then
  ARCHIVE_MDS="$(find archive -name '*.md' 2>/dev/null | wc -l | tr -d ' ')"
fi
if [[ "${ARCHIVE_MDS:-0}" -gt 0 ]]; then
  fail "archive/: $ARCHIVE_MDS retired agent(s) still end in .md and are runtime-loadable (NF1) — rename to .md.disabled"
else
  note "fleet: archive/ contains no .md (retired agents disabled)"
fi

# F5: behavioral probe proving bash gate follows an edited config/agent-contract.tsv.
if command -v python3 >/dev/null 2>&1 && [[ -f hooks/restrict-bash-by-agent.sh && -d hooks/lib/py && -f config/cli-routes.tsv && -f "$AGENT_CONTRACT_FILE" ]]; then
  probe_dir="$(mktemp -d)" || { fail "fleet: cannot allocate temp dir for F5 behavioral probe"; probe_dir=""; }
  if [[ -n "$probe_dir" ]]; then
    cp -R "$AGENTS_DIR/hooks" "$probe_dir/hooks"
    mkdir -p "$probe_dir/config"
    cp "$AGENTS_DIR/config/cli-routes.tsv" "$probe_dir/config/cli-routes.tsv"
    sed 's/^mark|\(.*\)|review_cli$/mark|\1|executor/' "$AGENT_CONTRACT_FILE" > "$probe_dir/config/agent-contract.tsv"
    chmod +x "$probe_dir/hooks/restrict-bash-by-agent.sh"
    f5_def_rc=0; f5_mod_rc=0
    printf '%s' '{"agent_type":"mark","tool_input":{"command":"git status"}}' | env -i PATH="$PATH" HOME="$probe_dir" TMPDIR="$probe_dir" "$TEST_BASH" "$AGENTS_DIR/hooks/restrict-bash-by-agent.sh" >/dev/null 2>&1 || f5_def_rc=$?
    printf '%s' '{"agent_type":"mark","tool_input":{"command":"git status"}}' | env -i PATH="$PATH" HOME="$probe_dir" TMPDIR="$probe_dir" "$TEST_BASH" "$probe_dir/hooks/restrict-bash-by-agent.sh" >/dev/null 2>&1 || f5_mod_rc=$?
    rm -rf -- "$probe_dir"
    probe_dir=""
    if [[ "$f5_def_rc" -eq 2 && "$f5_mod_rc" -eq 0 ]]; then
      note "fleet: Bash gate behaviorally follows config/agent-contract.tsv"
    else
      fail "fleet: Bash gate did not follow edited config/agent-contract.tsv (default_rc=$f5_def_rc modified_rc=$f5_mod_rc)"
    fi
  fi
else
  fail "fleet: F5 behavioral probe prerequisites missing"
fi

# F16/F19/F23/F34: validate docs/agent-output-contract.md exact verdict-mapping triples
# and Mutator mutex tool declarations for every active role.
if [[ ! -f "$REPO_OUTPUT_CONTRACT" ]]; then
  fail "fleet: missing checked-out output contract docs/agent-output-contract.md"
else
  note "fleet: canonical output contract docs/agent-output-contract.md present"
  doc_check_out=""
  doc_check_rc=0
  doc_check_out="$(python3 -I -B - "$AGENT_CONTRACT_FILE" "$REPO_OUTPUT_CONTRACT" 2>&1 <<'PY'
import re, sys

contract_path, doc_path = sys.argv[1], sys.argv[2]

CANONICAL_VERDICTS = {
    ("anthory", "DELIVERED"): "GO",
    ("anthory", "BLOCKED"): "BLOCK",
    ("anthory", "NEEDS_INPUT"): "NEEDS_INPUT",
    ("mark", "ACCURATE"): "GO",
    ("mark", "NEEDS_CORRECTION"): "NEEDS_INPUT",
    ("mark", "NEEDS_CLARIFICATION"): "NEEDS_INPUT",
    ("octavion", "PLAN_READY"): "GO",
    ("octavion", "BLOCKED"): "BLOCK",
    ("octavion", "NEEDS_INPUT"): "NEEDS_INPUT",
    ("posca", "PASS"): "GO",
    ("posca", "PASS_WITH_RISKS"): "NEEDS_INPUT",
    ("posca", "FAIL"): "BLOCK",
    ("atia", "ON_TRACK"): "GO",
    ("atia", "DEVIATED"): "NEEDS_INPUT",
    ("atia", "BLOCKED"): "BLOCK",
    ("atia", "INSUFFICIENT_EVIDENCE"): "NEEDS_INPUT",
    ("vorenus", "PASS"): "GO",
    ("vorenus", "FAIL"): "BLOCK",
    ("vorenus", "BLOCKED_QUOTA"): "NEEDS_INPUT",
}

def norm_tools(s):
    s = s.strip()
    if s.startswith("[") and s.endswith("]"):
        s = s[1:-1]
    parts = [p.strip().strip("'\"") for p in s.split(",") if p.strip()]
    return sorted(parts)

roles = {}
with open(contract_path, encoding="utf-8") as fh:
    for line in fh:
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, tools, model, statuses, flag = line.split("|")
        roles[name] = {
            "tools": norm_tools(tools),
            "statuses": [s.strip() for s in statuses.split(";") if s.strip()],
        }

doc = open(doc_path, encoding="utf-8").read()
errors = []

# 1. Exact Verdict mapping triple integrity (F34).
vm = re.search(r"^## Verdict mapping[^\n]*\n(.*?)(?=^## |\Z)", doc, re.M | re.S)
if not vm:
    errors.append("missing '## Verdict mapping' section")
else:
    found_map = {}
    for line in vm.group(1).splitlines():
        s = line.strip()
        if not s.startswith("|"):
            continue
        cells = [c.strip().strip(chr(96)) for c in s.strip("|").split("|")]
        if len(cells) != 3:
            errors.append(f"malformed verdict mapping row: {s}")
            continue
        if cells[0] in ("Agent", "") or all(set(c) <= {"-"} for c in cells):
            continue
        key = (cells[0], cells[1])
        if key in found_map:
            errors.append(f"duplicate verdict mapping row for {key[0]}/{key[1]}")
            continue
        found_map[key] = cells[2]

    expected_keys = {
        (name, st)
        for name, info in roles.items()
        for st in info["statuses"]
    }
    for key in sorted(expected_keys - set(found_map)):
        errors.append(f"missing verdict mapping row for {key[0]}/{key[1]}")
    for key in sorted(set(found_map) - expected_keys):
        errors.append(f"unexpected/retired verdict mapping row for {key[0]}/{key[1]} -> {found_map[key]}")
    for key in sorted(expected_keys & set(found_map)):
        want = CANONICAL_VERDICTS.get(key)
        got = found_map[key]
        if want is None:
            errors.append(f"no canonical verdict defined for active {key[0]}/{key[1]}")
        elif got != want:
            errors.append(f"verdict mapping drift for {key[0]}/{key[1]}: got {got!r}, want {want!r}")

# 2. Mutator mutex completeness: every active role must declare matching tools.
mm = re.search(r"^## Mutator mutex[^\n]*\n(.*?)(?=^## |\Z)", doc, re.M | re.S)
if not mm:
    errors.append("missing '## Mutator mutex' section")
else:
    section = mm.group(1)
    for name, info in sorted(roles.items()):
        matches = re.findall(r"\x60" + re.escape(name) + r"\x60\s*\(([^)]+)\)", section)
        if not matches:
            errors.append(f"Mutator mutex missing tool declaration for active role {name}")
            continue
        for raw_tools in matches:
            doc_tools = norm_tools(raw_tools.split(" —", 1)[0])
            if doc_tools != info["tools"]:
                errors.append(f"Mutator mutex tool mismatch for {name}: doc {doc_tools} != contract {info['tools']}")

if errors:
    for e in errors:
        print(e)
    sys.exit(1)
PY
)" || doc_check_rc=$?
  if [[ "$doc_check_rc" -eq 0 ]]; then
    note "fleet: output contract verdict-mapping triples and Mutator mutex tool lists match"
  else
    doc_fail_emitted=0
    while IFS= read -r err_line; do
      if [[ -n "$err_line" ]]; then
        fail "fleet: output contract: $err_line"
        doc_fail_emitted=1
      fi
    done <<< "$doc_check_out"
    if [[ "$doc_fail_emitted" -eq 0 ]]; then
      fail "fleet: output contract validator failed (rc=$doc_check_rc)"
    fi
  fi

  if [[ -f "$LIVE_OUTPUT_CONTRACT" ]] && ! [[ "$LIVE_OUTPUT_CONTRACT" -ef "$REPO_OUTPUT_CONTRACT" ]]; then
    if cmp -s "$REPO_OUTPUT_CONTRACT" "$LIVE_OUTPUT_CONTRACT"; then
      note "fleet: installed output contract == checked-out docs/agent-output-contract.md"
    else
      fail "fleet: installed output contract drifted from docs/agent-output-contract.md"
    fi
  elif [[ -f "$LIVE_OUTPUT_CONTRACT" ]]; then
    note "fleet: installed output contract is the checked-out file; direct checks cover it"
  else
    note "fleet: installed output contract absent; checked-out contract validated directly"
  fi
fi

# F31: prompt-route cross-check (reusing shared policy.py) + merge-conflict marker check.
if ! command -v python3 >/dev/null 2>&1; then
  fail "fleet: python3 is required for F31 prompt-route cross-check"
elif [[ ! -f "$POLICY_PY" ]]; then
  fail "fleet: missing shared policy validator $POLICY_PY for F31 prompt-route cross-check"
else
  pr_out=""
  pr_rc=0
  pr_out="$(python3 -I -B - "$AGENTS_DIR" 2>&1 <<'PY'
import os, re, shlex, stat, sys

agents_dir = sys.argv[1]
sys.path.insert(0, os.path.join(agents_dir, "hooks", "lib", "py"))
from policy import PolicyError, load_fleet_policy

VENDOR_MODEL_RE = re.compile(
    r"(?<![A-Za-z0-9_-])(?:"
    r"gemini-(?:[0-9][a-z0-9.-]*|(?:pro|flash|ultra|nano|helium|neon|carbon|hydrogen|argon)(?:-[a-z0-9.-]+)?)|"
    r"gpt-(?:[0-9][a-z0-9.-]*|oss-[0-9][a-z0-9.-]*)|"
    r"grok-(?:[0-9][a-z0-9.-]*|code-[a-z0-9.-]*[0-9][a-z0-9.-]*)|"
    r"claude-(?:[0-9]+(?:[.-][0-9]+)*-(?:opus|sonnet|haiku)|(?:opus|sonnet|haiku)-[0-9])[a-z0-9.-]*"
    r")(?![A-Za-z0-9_-])",
    re.IGNORECASE,
)
ACCESS_MODE_DECL_RE = re.compile(
    r"(?<![A-Za-z0-9_-])[\"'*\x60_]{0,3}access_mode[\"'*\x60_]{0,3}\s*[:=][\"'*\x60_]{0,3}\s*"
    r"[\"'*\x60_]{0,3}([A-Za-z0-9](?:[A-Za-z0-9_-]*[A-Za-z0-9])?)[\"'*\x60_]{0,3}(?![A-Za-z0-9_-])"
)
FENCE_OPEN_RE = re.compile(r"^([ ]{0,3})(\x60{3,}|~{3,})(.*)$")
INLINE_CODE_RE = re.compile(r"\x60([^\x60]+)\x60")
CONFLICT_RE = re.compile(r"^(<{7,}|={7,}|>{7,})(?:\s|$)", re.MULTILINE)
WRAPPER_REF_RE = re.compile(r"agent-cli\.sh")
PROSE_WRAPPER_RE = re.compile(
    r"(?:^|[ \t;&|])"
    r"(?:"
    r"command[ \t]+(?:(?:-[pvV]+|--)[ \t]+){0,4}|"
    r"exec[ \t]+(?:(?:-[cl]+|--|-a[ \t]+[^\s;&|]+)[ \t]+){0,4}|"
    r"(?:[^\s;&|]*/)?env[ \t]+(?:(?:-[i0]|--ignore-environment|-u[^\s;&|]+|--unset=[^\s;&|]+|--|(?:-u|--unset)[ \t]+[^\s;&|]+|[A-Za-z_][A-Za-z0-9_]*=[^\s;&|]*)[ \t]+){0,6}"
    r")?"
    r"(?:(?:/usr)?/bin/)?(?:bash|sh)[ \t]+(?:(?:-[a-zA-Z]+|--|\+[a-zA-Z]+|[-+][oO][ \t]+[^\s;&|]+)[ \t]+){0,4}[^\s;&|]*agent-cli\.sh"
)
EXEC_FENCE_LANGS = frozenset({"", "bash", "sh", "shell", "zsh", "console"})
SHELL_SEPS = frozenset({";", "&&", "||", "|", "&"})
INTERPS = frozenset({"bash", "sh", "/bin/bash", "/bin/sh", "/usr/bin/bash", "/usr/bin/sh", "source", "."})
SHELL_OPT_WITH_ARG = frozenset({"-o", "+o", "-O", "+O"})
MAX_SCAN_BYTES = 1024 * 1024


def _read_regular_utf8(path, max_bytes=MAX_SCAN_BYTES):
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    fd = os.open(path, flags)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise OSError("not a regular file")
        if st.st_size > max_bytes:
            raise OSError(f"file exceeds {max_bytes} byte scan limit")
        chunks = []
        total = 0
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                raise OSError(f"file exceeds {max_bytes} byte scan limit")
            chunks.append(chunk)
        return b"".join(chunks).decode("utf-8")
    finally:
        os.close(fd)


def _strip_html_comments_line(line, in_comment):
    out = []
    i = 0
    n = len(line)
    while i < n:
        if in_comment:
            end = line.find("-->", i)
            if end == -1:
                return "".join(out), True
            i = end + 3
            in_comment = False
        else:
            start = line.find("<!--", i)
            if start == -1:
                out.append(line[i:])
                return "".join(out), False
            out.append(line[i:start])
            i = start + 4
            in_comment = True
    return "".join(out), in_comment


def _strip_unquoted_comment(line):
    quote = None
    esc = False
    for i, ch in enumerate(line):
        if esc:
            esc = False
            continue
        if ch == "\\" and quote != "'":
            esc = True
            continue
        if quote is not None:
            if ch == quote:
                quote = None
            continue
        if ch in ("'", '"'):
            quote = ch
            continue
        if ch == "#" and (i == 0 or line[i - 1] in " \t;&|()"):
            return line[:i]
    return line


def _after_first_shell_sep(tail):
    quote = None
    esc = False
    i = 0
    n = len(tail)
    while i < n:
        ch = tail[i]
        if esc:
            esc = False
            i += 1
            continue
        if ch == "\\" and quote != "'":
            esc = True
            i += 1
            continue
        if quote is not None:
            if ch == quote:
                quote = None
            i += 1
            continue
        if ch in ("'", '"'):
            quote = ch
            i += 1
            continue
        if ch == "#" and (i == 0 or tail[i - 1] in " \t;&|()"):
            return ""
        if ch == ";":
            if i + 1 < n and tail[i + 1] == ";":
                return tail[i + 2 :]
            return tail[i + 1 :]
        if ch == "|":
            if i > 0 and tail[i - 1] == ">":
                i += 1
                continue
            if i + 1 < n and tail[i + 1] in ("|", "&"):
                return tail[i + 2 :]
            return tail[i + 1 :]
        if ch == "&":
            if (i > 0 and tail[i - 1] in "<>") or (i + 1 < n and tail[i + 1] == ">"):
                i += 1
                continue
            if i + 1 < n and tail[i + 1] == "&":
                return tail[i + 2 :]
            return tail[i + 1 :]
        i += 1
    return ""


def _is_line_continuation(raw_line, in_single_quote=False):
    if in_single_quote:
        return False
    uncommented = _strip_unquoted_comment(raw_line)
    if len(uncommented) != len(raw_line):
        return False
    n_bs = len(raw_line) - len(raw_line.rstrip("\\"))
    return (n_bs % 2) == 1


def _extract_heredocs(line, shell_stack):
    heredocs = []
    started_in_data = bool(shell_stack) and shell_stack[-1][0] in ("sq", "dq", "arith")
    resume_cmd_idx = None
    esc = False
    i = 0
    n = len(line)
    while i < n:
        ch = line[i]
        top = shell_stack[-1][0] if shell_stack else None
        if started_in_data and resume_cmd_idx is None and top not in ("sq", "dq", "arith"):
            resume_cmd_idx = i
        if esc:
            esc = False
            i += 1
            continue
        if top == "sq":
            if ch == "'":
                shell_stack.pop()
            i += 1
            continue
        if ch == "\\":
            esc = True
            i += 1
            continue
        if top == "dq":
            if ch == '"':
                shell_stack.pop()
                i += 1
                continue
            if line[i : i + 3] == "\x24((":
                shell_stack.append(["arith", 0])
                i += 3
                continue
            if line[i : i + 2] == "\x24(":
                shell_stack.append(["cmdsub", 0])
                i += 2
                continue
            i += 1
            continue
        if top == "arith":
            if ch == "'":
                shell_stack.append(["sq"])
                i += 1
                continue
            if ch == '"':
                shell_stack.append(["dq"])
                i += 1
                continue
            if line[i : i + 3] == "\x24((":
                shell_stack.append(["arith", 0])
                i += 3
                continue
            if ch == "(":
                shell_stack[-1][1] += 1
                i += 1
                continue
            if ch == ")":
                if shell_stack[-1][1] > 0:
                    shell_stack[-1][1] -= 1
                    i += 1
                    continue
                if i + 1 < n and line[i + 1] == ")":
                    shell_stack.pop()
                    i += 2
                    continue
            i += 1
            continue
        if ch == "'":
            shell_stack.append(["sq"])
            i += 1
            continue
        if ch == '"':
            shell_stack.append(["dq"])
            i += 1
            continue
        if top == "cmdsub":
            if ch == ")":
                if shell_stack[-1][1] > 0:
                    shell_stack[-1][1] -= 1
                    i += 1
                    continue
                shell_stack.pop()
                i += 1
                continue
            if ch == "(" and line[i : i + 2] != "((":
                shell_stack[-1][1] += 1
                i += 1
                continue
        if ch == "#" and (i == 0 or line[i - 1] in " \t;&|()"):
            break
        if line[i : i + 3] == "\x24((":
            shell_stack.append(["arith", 0])
            i += 3
            continue
        if line[i : i + 2] == "\x24(":
            shell_stack.append(["cmdsub", 0])
            i += 2
            continue
        if line[i : i + 2] == "((" and (i == 0 or line[i - 1] in " \t;&|()"):
            shell_stack.append(["arith", 0])
            i += 2
            continue
        if ch == "<" and i + 1 < n and line[i + 1] == "<":
            if i + 2 < n and line[i + 2] == "<":
                i += 3
                continue
            i += 2
            strip_tab = False
            if i < n and line[i] == "-":
                strip_tab = True
                i += 1
            while i < n and line[i] in " \t":
                i += 1
            buf = []
            has_delim = False
            quoted_delim = False
            while i < n and line[i] not in " \t;&|()<>":
                c = line[i]
                if c in ("'", '"'):
                    has_delim = True
                    quoted_delim = True
                    q = c
                    i += 1
                    while i < n:
                        if q == '"' and line[i] == "\\" and i + 1 < n and line[i + 1] in ('"', "\\", "$", "\x60"):
                            buf.append(line[i + 1])
                            i += 2
                            continue
                        if line[i] == q:
                            i += 1
                            break
                        buf.append(line[i])
                        i += 1
                elif c == "\\" and i + 1 < n:
                    has_delim = True
                    quoted_delim = True
                    buf.append(line[i + 1])
                    i += 2
                else:
                    has_delim = True
                    buf.append(c)
                    i += 1
            if has_delim:
                heredocs.append(("".join(buf), strip_tab, quoted_delim))
            continue
        i += 1
    return heredocs, resume_cmd_idx


def _extract_prose_slices(non_code):
    starts = []
    for pm in PROSE_WRAPPER_RE.finditer(non_code):
        s = pm.start()
        while s < len(non_code) and non_code[s] in " \t;&|":
            s += 1
        starts.append(s)
    if not starts:
        return []
    slices = []
    n = len(non_code)
    n_m = len(starts)
    idx = 0
    while idx < n_m:
        start = starts[idx]
        next_idx = idx + 1
        quote = None
        esc = False
        i = start
        cmd_end = n
        while i < n:
            if quote is None:
                while next_idx < n_m and starts[next_idx] < i:
                    next_idx += 1
                if next_idx < n_m and i == starts[next_idx]:
                    cmd_end = i
                    break
            ch = non_code[i]
            if esc:
                esc = False
                i += 1
                continue
            if ch == "\\" and quote != "'":
                esc = True
                i += 1
                continue
            if quote is not None:
                if ch == quote:
                    quote = None
                i += 1
                continue
            if ch in ('"', "'") and (i == start or non_code[i - 1] in " \t=:"):
                quote = ch
                i += 1
                continue
            if ch in ";|&":
                cmd_end = i
                break
            i += 1
        slices.append(non_code[start:cmd_end])
        while next_idx < n_m and starts[next_idx] < cmd_end:
            next_idx += 1
        idx = next_idx
    return slices


def _tokenize_shell(cmd_str):
    try:
        sh = shlex.shlex(cmd_str, posix=True, punctuation_chars=";&|")
        sh.whitespace_split = True
        return list(sh)
    except ValueError:
        return cmd_str.split()


def _check_wrapper_command(label, cmd_str, role, errors):
    toks = _tokenize_shell(cmd_str)
    cmds = []
    cur = []
    for t in toks:
        if t in SHELL_SEPS:
            if cur:
                cmds.append(cur)
                cur = []
        else:
            cur.append(t)
    if cur:
        cmds.append(cur)

    for cmd in cmds:
        i = 0
        n = len(cmd)
        while i < n:
            t = cmd[i]
            if t == "command":
                i += 1
                while i < n:
                    if cmd[i] == "--":
                        i += 1
                        break
                    if cmd[i] in ("-p", "-v", "-V"):
                        i += 1
                        continue
                    break
                continue
            if t == "exec":
                i += 1
                while i < n:
                    if cmd[i] == "--":
                        i += 1
                        break
                    if cmd[i] == "-a" and i + 1 < n:
                        i += 2
                        continue
                    if cmd[i] in ("-c", "-l"):
                        i += 1
                        continue
                    break
                continue
            if os.path.basename(t) == "env":
                i += 1
                while i < n:
                    if cmd[i] in ("-i", "-0", "--ignore-environment"):
                        i += 1
                    elif cmd[i] in ("-u", "--unset") and i + 1 < n:
                        i += 2
                    elif (cmd[i].startswith("-u") and len(cmd[i]) > 2) or cmd[i].startswith("--unset="):
                        i += 1
                    elif cmd[i] == "--":
                        i += 1
                        break
                    elif "=" in cmd[i] and not cmd[i].startswith("-"):
                        i += 1
                    else:
                        break
                continue
            if "=" in t and not t.startswith("-"):
                i += 1
                continue
            break
        if i >= n:
            continue
        interp = None
        if cmd[i] in INTERPS:
            interp = cmd[i]
            i += 1
            while i < n:
                if cmd[i] == "--":
                    i += 1
                    break
                if cmd[i] in SHELL_OPT_WITH_ARG and i + 1 < n:
                    i += 2
                    continue
                if cmd[i] == "-c" and i + 1 < n:
                    _check_wrapper_command(label, cmd[i + 1], role, errors)
                    i = n
                    break
                if len(cmd[i]) >= 2 and cmd[i][0] in ("-", "+"):
                    i += 1
                    continue
                break
        if i >= n:
            continue
        script_tok = cmd[i]
        if "agent-cli.sh" not in script_tok:
            continue
        if interp is not None and os.path.basename(interp) != "bash":
            errors.append(f"{label}: wrapper uses {interp!r} instead of 'bash': {cmd_str.strip()[:80]}")
        if script_tok != "~/.claude/agents/tools/agent-cli.sh":
            if interp is not None or script_tok not in ("tools/agent-cli.sh", "agent-cli.sh"):
                errors.append(
                    f"{label}: wrapper must use portable '~/.claude/agents/tools/agent-cli.sh' (got {script_tok!r})"
                )
        j = i + 1
        while j < n and cmd[j].startswith("-"):
            j += 1
        target = cmd[j] if j < n else ""
        if target and target not in ("<role>", role):
            errors.append(f"{label}: wrapper binds wrong role {target!r} (expected {role!r})")


try:
    _contract, routes = load_fleet_policy(agents_dir)
except PolicyError as exc:
    print(f"policy load failed ({exc.rule}): {exc.message}")
    sys.exit(1)

errors = []

# Restore repository merge-conflict marker rejection across active text assets (N1, M25).
conflict_exts = (".sh", ".py", ".tsv", ".md", ".yml", ".yaml", ".json")
conflict_paths = []
for fn in sorted(os.listdir(agents_dir)):
    full = os.path.join(agents_dir, fn)
    if fn.endswith(".md") and (os.path.islink(full) or os.path.isfile(full)):
        conflict_paths.append((fn, full))
for sub in ("config", "hooks", "tools", "scripts", "tests", ".github"):
    base = os.path.join(agents_dir, sub)
    if os.path.islink(base):
        errors.append(f"{sub}: symlinked directory not allowed in conflict scan")
        continue
    if not os.path.isdir(base):
        continue
    for dp, dns, fns in os.walk(base, followlinks=False):
        keep_dirs = []
        for d in sorted(dns):
            if d == "__pycache__":
                continue
            dfull = os.path.join(dp, d)
            if os.path.islink(dfull):
                errors.append(f"{os.path.relpath(dfull, agents_dir)}: symlinked directory not allowed in conflict scan")
                continue
            keep_dirs.append(d)
        dns[:] = keep_dirs
        for fn in sorted(fns):
            if fn.endswith(conflict_exts):
                full = os.path.join(dp, fn)
                conflict_paths.append((os.path.relpath(full, agents_dir), full))
for rel, full in conflict_paths:
    if os.path.islink(full):
        errors.append(f"{rel}: symlink not allowed in conflict scan")
        continue
    try:
        content = _read_regular_utf8(full)
    except (OSError, UnicodeDecodeError) as exc:
        errors.append(f"{rel}: cannot read for conflict scan: {exc}")
        continue
    if CONFLICT_RE.search(content):
        errors.append(f"{rel}: merge conflict marker detected")

for role, (expected_mode, _chain) in sorted(routes.items()):
    path = os.path.join(agents_dir, f"{role}.md")
    if os.path.islink(path) or not os.path.isfile(path):
        errors.append(f"{role}.md: missing or symlinked file for routed role")
        continue
    try:
        text = _read_regular_utf8(path)
    except (OSError, UnicodeDecodeError) as exc:
        errors.append(f"{role}.md: cannot read: {exc}")
        continue
    canonical_re = re.compile(
        rf'^[ \t]*bash[ \t]+~/\.claude/agents/tools/agent-cli\.sh[ \t]+{re.escape(role)}[ \t]+"([^"\n]+)"[ \t]*$'
    )
    has_expected_call = False
    fence_char = None
    fence_len = 0
    fence_start_line = 0
    fence_exec = False
    in_html_comment = False
    heredoc_queue = []
    shell_stack = []
    hd_cont = ""
    cont_buf = ""
    cont_start = 0

    def _flush_logical(lno, logical):
        global has_expected_call, hd_cont
        if heredoc_queue:
            delim, strip_tab, quoted_delim = heredoc_queue[0]
            if not quoted_delim:
                n_bs = len(logical) - len(logical.rstrip("\\"))
                if (n_bs % 2) == 1:
                    hd_cont += logical[:-1]
                    return
                logical = hd_cont + logical
                hd_cont = ""
            chk = logical.lstrip("\t") if strip_tab else logical
            if chk == delim:
                heredoc_queue.pop(0)
                hd_cont = ""
            return
        started_in_shell = bool(shell_stack)
        started_in_data = started_in_shell and shell_stack[-1][0] in ("sq", "dq", "arith")
        hds, resume_idx = _extract_heredocs(logical, shell_stack)
        heredoc_queue.extend(hds)
        if started_in_data:
            if resume_idx is None:
                return
            cmd_logical = _after_first_shell_sep(_strip_unquoted_comment(logical[resume_idx:]))
            if not cmd_logical.strip():
                return
        else:
            cmd_logical = logical if started_in_shell else _strip_unquoted_comment(logical)
        ends_in_data = bool(shell_stack) and shell_stack[-1][0] in ("sq", "dq", "arith")
        if not ends_in_data:
            cm = canonical_re.match(cmd_logical)
            if cm:
                prompt_body = cm.group(1)
                if prompt_body.strip() and not prompt_body.lstrip().startswith(("-", "/")):
                    has_expected_call = True
        if cmd_logical.strip() and WRAPPER_REF_RE.search(cmd_logical):
            _check_wrapper_command(f"{role}.md:{lno}", cmd_logical, role, errors)

    for lineno, raw_line in enumerate(text.splitlines(), 1):
        if fence_char is None:
            clean_line, in_html_comment = _strip_html_comments_line(raw_line, in_html_comment)
            om = FENCE_OPEN_RE.match(clean_line)
            if om:
                marker = om.group(2)
                info = om.group(3)
                # Backtick fence info strings may not contain backticks (CommonMark).
                if marker[0] != "\x60" or "\x60" not in info:
                    fence_char = marker[0]
                    fence_len = len(marker)
                    fence_start_line = lineno
                    lang = info.strip().split()[0].lower() if info.strip() else ""
                    fence_exec = (lang in EXEC_FENCE_LANGS) and (not in_html_comment)
                    heredoc_queue = []
                    shell_stack = []
                    hd_cont = ""
                    cont_buf = ""
                    continue
            # Scan inline backtick spans and unbackticked invocation prose outside fences.
            for im in INLINE_CODE_RE.finditer(clean_line):
                span = im.group(1)
                if WRAPPER_REF_RE.search(span):
                    _check_wrapper_command(f"{role}.md:{lineno}", span, role, errors)
            non_code = INLINE_CODE_RE.sub(" ", clean_line)
            if WRAPPER_REF_RE.search(non_code):
                for pcmd in _extract_prose_slices(non_code):
                    _check_wrapper_command(f"{role}.md:{lineno}", pcmd, role, errors)
        else:
            close_re = re.compile(rf"^[ ]{{0,3}}{re.escape(fence_char)}{{{fence_len},}}[ \t]*$")
            if close_re.match(raw_line):
                if cont_buf:
                    _flush_logical(cont_start, cont_buf)
                    cont_buf = ""
                fence_char = None
                fence_len = 0
                heredoc_queue = []
                shell_stack = []
                hd_cont = ""
                continue
            if not fence_exec:
                continue
            if heredoc_queue:
                _flush_logical(lineno, raw_line)
                continue
            in_sq = bool(shell_stack) and shell_stack[-1][0] == "sq"
            if _is_line_continuation(raw_line, in_single_quote=in_sq):
                if not cont_buf:
                    cont_start = lineno
                cont_buf += raw_line[:-1]
            else:
                if cont_buf:
                    _flush_logical(cont_start, cont_buf + raw_line)
                    cont_buf = ""
                else:
                    _flush_logical(lineno, raw_line)

    if fence_char is not None:
        errors.append(f"{role}.md:{fence_start_line}: unclosed code fence")
    if not has_expected_call:
        errors.append(f"{role}.md: missing fenced canonical wrapper invocation 'bash ~/.claude/agents/tools/agent-cli.sh {role} \"...\"'")

    exact_backtick_mode = f"\x60access_mode: {expected_mode}\x60"
    if exact_backtick_mode not in text:
        errors.append(f"{role}.md: missing '{exact_backtick_mode}'")
    wrong_modes = sorted({m.group(1) for m in ACCESS_MODE_DECL_RE.finditer(text) if m.group(1) != expected_mode})
    if wrong_modes:
        errors.append(f"{role}.md: conflicting access_mode declaration(s) {wrong_modes} (expected {expected_mode!r})")

    for m in VENDOR_MODEL_RE.finditer(text):
        errors.append(f"{role}.md: hardcoded external model ID {m.group(0)!r} (keep models in config/cli-routes.tsv)")

if errors:
    for e in errors:
        print(e)
    sys.exit(1)
print(f"checked {len(routes)} routed definitions and {len(conflict_paths)} files for conflict markers")
PY
)" || pr_rc=$?
  if [[ "$pr_rc" -eq 0 ]]; then
    note "fleet: prompt-route cross-check passed ($pr_out)"
  else
    pr_emitted=0
    while IFS= read -r err_line; do
      if [[ -n "$err_line" ]]; then
        fail "fleet: prompt-route: $err_line"
        pr_emitted=1
      fi
    done <<< "$pr_out"
    if [[ "$pr_emitted" -eq 0 ]]; then
      fail "fleet: prompt-route cross-check failed (rc=$pr_rc)"
    fi
  fi
fi

# F05: forbid machine-specific /Users/<name>/ paths across active definitions, scripts, Python gates, and config (N1: no-follow, nonblocking, bounded).
f05_out=""
f05_rc=0
f05_out="$(python3 -I -B - "$AGENTS_DIR" 2>&1 <<'PY'
import glob, os, re, stat, sys

agents_dir = sys.argv[1]
patterns = ("*.md", "hooks/*.sh", "hooks/lib/*.sh", "hooks/lib/py/*.py", "config/*.tsv", "tools/*.sh", "scripts/*.sh")
pat = re.compile(r"/Users/[A-Za-z0-9_-][A-Za-z0-9._-]*/")
max_bytes = 1024 * 1024
errors = []
seen = set()

for rel_glob in patterns:
    for path in sorted(glob.glob(os.path.join(glob.escape(agents_dir), rel_glob))):
        if path in seen:
            continue
        seen.add(path)
        rel = os.path.relpath(path, agents_dir)
        if os.path.islink(path):
            errors.append(f"{rel}: symlink not allowed in F05 path scan")
            continue
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
        try:
            fd = os.open(path, flags)
        except OSError as exc:
            errors.append(f"{rel}: cannot open for F05 path scan: {exc}")
            continue
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode):
                errors.append(f"{rel}: non-regular file not allowed in F05 path scan")
                continue
            if st.st_size > max_bytes:
                errors.append(f"{rel}: exceeds {max_bytes} byte F05 scan limit")
                continue
            chunks = []
            total = 0
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                total += len(chunk)
                if total > max_bytes:
                    raise OSError(f"exceeds {max_bytes} byte F05 scan limit")
                chunks.append(chunk)
            text = b"".join(chunks).decode("utf-8", errors="replace")
        except OSError as exc:
            errors.append(f"{rel}: F05 path scan read error: {exc}")
            continue
        finally:
            os.close(fd)
        for lineno, line in enumerate(text.splitlines(), 1):
            if pat.search(line):
                errors.append(f"{rel}:{lineno}: hardcoded /Users/<name>/ path")

if not seen:
    errors.append("F05 path scan matched zero files")
if errors:
    for e in errors:
        print(e)
    sys.exit(1)
PY
)" || f05_rc=$?
if [[ "$f05_rc" -ne 0 ]]; then
  fail "fleet: F05 path scan failed: $(printf '%s' "$f05_out" | tr '\n' ' | ')"
else
  note "fleet: no hardcoded /Users/<name>/ paths in active definitions, scripts, Python gates, or config"
fi

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------
{
  printf '%s\n' "${LINES_OUT[@]+"${LINES_OUT[@]}"}" | sort
  echo
  echo "==> result: $FAILS FAIL, $WARNS WARN (${#CONTRACT_NAMES[@]} agent files)"
}

if (( FAILS > 0 )); then
  exit 1
fi
if [[ "$STRICT" -eq 1 && "$WARNS" -gt 0 ]]; then
  echo "==> --strict: WARN treated as FAIL"
  exit 1
fi
exit 0
