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
STRICT=0
for arg in "$@"; do [[ "$arg" == "--strict" ]] && STRICT=1; done

cd "$AGENTS_DIR"

FAILS=0
WARNS=0
LINES_OUT=()

fail() { FAILS=$((FAILS + 1)); LINES_OUT+=("FAIL  $1"); }
warn() { WARNS=$((WARNS + 1)); LINES_OUT+=("WARN  $1"); }
note() { LINES_OUT+=("ok    $1"); }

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

  if [[ ! -f "$f" ]]; then fail "$f: contract row '$name' but file missing"; continue; fi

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
q_out="$(grep -hoE 'Issue #[0-9]+; expires [0-9]{4}-[0-9]{2}-[0-9]{2}' ./*.md 2>/dev/null)" || q_rc=$?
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
trap 'rm -f -- "$find_tmp"' EXIT
if ! find . \( -path './.git' -o -path './.tokenize' -o -path './.cc-suite' -o -path './.claude' \) -prune -o -name '*.md' -print0 > "$find_tmp"; then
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
    printf '%s' '{"agent_type":"mark","tool_input":{"command":"git status"}}' | env -i PATH="$PATH" HOME="$probe_dir" TMPDIR="$probe_dir" bash "$AGENTS_DIR/hooks/restrict-bash-by-agent.sh" >/dev/null 2>&1 || f5_def_rc=$?
    printf '%s' '{"agent_type":"mark","tool_input":{"command":"git status"}}' | env -i PATH="$PATH" HOME="$probe_dir" TMPDIR="$probe_dir" bash "$probe_dir/hooks/restrict-bash-by-agent.sh" >/dev/null 2>&1 || f5_mod_rc=$?
    rm -rf -- "$probe_dir"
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

# F05: forbid machine-specific /Users/<name>/ paths across active definitions, scripts, Python gates, and config.
hardcoded_users=""
scan_files=()
for pattern in './*.md' 'hooks/*.sh' 'hooks/lib/*.sh' 'hooks/lib/py/*.py' 'config/*.tsv' 'tools/*.sh' 'scripts/*.sh'; do
  for f in $pattern; do
    [[ -f "$f" ]] && scan_files+=("$f")
  done
done
for f in "${scan_files[@]+"${scan_files[@]}"}"; do
  grc=0
  matches="$(grep -nE '/Users/[A-Za-z0-9_-][A-Za-z0-9._-]*/' "$f")" || grc=$?
  if [[ "$grc" -gt 1 ]]; then
    fail "fleet: F05 path scan failed on $f (rc=$grc)"
  elif [[ -n "$matches" ]]; then
    hardcoded_users+="${f}: ${matches}"$'\n'
  fi
done
if [[ -n "$hardcoded_users" ]]; then
  fail "fleet: hardcoded /Users/<name>/ path found: $(printf '%s' "$hardcoded_users" | tr '\n' ' | ')"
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
