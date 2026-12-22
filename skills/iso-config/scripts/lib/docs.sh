#!/usr/bin/env bash
# The project-documentation gate iso-plan and iso-write share. Sourced, never
# executed; needs config.sh (iso_config_get). The record format and what each
# rule is for: ../../docs-gate.md.
#
# Why a script: "read the docs and follow them" was prose in both skills, and
# work still came out against ADRs and guides. A script cannot judge whether
# code complies - a fresh reviewer does that - but it can refuse a record that
# skipped a document, invented a rule, or left a finding open.
#
# Every function runs from the repository root.

# The documents a change answers to: agent instructions, the glossary, every
# ADR and doc under docs/, plus the instruction files and READMEs of each
# folder above a touched file. Plans, specs and run logs are not rules.
# Args: the touched paths.
docs_candidates() {
  local all skip f d n
  all=$(git ls-files -co --exclude-standard | grep -vE '(^|/)\._')
  skip='^docs/(superpowers|iso)/'
  for n in paths.plans paths.specs; do
    d=$(iso_config_get "$n" 2>/dev/null)
    [ -n "$d" ] && skip="$skip|^${d%/}/"
  done
  {
    printf '%s\n' "$all" \
      | grep -E '^(AGENTS|CLAUDE)\.md$|^\.claude/CLAUDE\.md$|^CONTEXT(-MAP)?\.md$|^docs/.*\.mdx?$|(^|/)adr/.*\.md$' \
      | grep -vE "$skip"
    for f in "$@"; do
      d=$(dirname "$f")
      while [ "$d" != "." ] && [ "$d" != "/" ]; do
        for n in AGENTS.md CLAUDE.md CONTEXT.md README.md; do
          printf '%s\n' "$all" | grep -Fx "$d/$n"
        done
        d=$(dirname "$d")
      done
    done
  } | sort -u
}

# The files a plan says it creates, modifies or tests (the writing-plans
# "**Files:**" bullets), without line hints.
docs_plan_paths() {
  grep -E '^[[:space:]]*- (Create|Modify|Delete|Test):' "$1" 2>/dev/null \
    | grep -oE '`[^`]+`' | tr -d '`' | sed -E 's/:[0-9].*$//' \
    | grep -E '/|\.' | sort -u
}

# Uncommitted work: what an iso-write run has changed (it never commits).
docs_changed_paths() {
  { git diff --name-only HEAD 2>/dev/null; git ls-files -o --exclude-standard; } \
    | grep -vE '(^|/)\._' | sort -u
}

# Run a gate function from the repository root, with the plan path made
# absolute first. $1 function, $2 plan, rest: passed through.
docs_at_root() {
  local fn="$1" plan="$2" root; shift 2
  [ -f "$plan" ] || { echo "docs gate: no such plan: $plan" >&2; return 1; }
  plan="$(cd "$(dirname "$plan")" && pwd -P)/$(basename "$plan")"
  root=$(git rev-parse --show-toplevel 2>/dev/null) || root=$PWD
  ( cd "$root" && "$fn" "$plan" "$@" )
}

# The documents in scope for a plan: from the files it names and the ones
# already changed.
# shellcheck disable=SC2046  # the path lists split on purpose; set -f stops globbing
docs_for_plan() { (set -f; docs_list $(docs_plan_paths "$1") $(docs_changed_paths)); }

# "<path>\t<first heading>" for each candidate: enough to judge an ADR by.
docs_list() {
  local c
  docs_candidates "$@" | while IFS= read -r c; do
    printf '%s\t%s\n' "$c" "$(grep -m1 '^#' "$c" 2>/dev/null | sed 's/^#* *//')"
  done
}

# The body of one "## <heading>" section, code fences ignored.
_docs_section() {
  awk -v h="## $2" '
    /^```/ { fence = !fence }
    !fence && /^## / { on = ($0 == h); next }
    on' "$1"
}

_docs_squash() { tr -s '[:space:]' ' '; }

# One finished entry of the record. Called by docs_check, shares its locals.
_docs_flush() {
  local p reason
  case "$kind" in
    applied)
      [ "$quoted" -eq 1 ] || miss "$path: marked applied with no verified quote from it"
      ;;
    na)
      reason=$(printf '%s' "$text" | sed -E 's/^- Not applicable://; s/`[^`]*`//g; s/[^[:alpha:]]+/ /g; s/^ +| +$//g')
      [ "${#reason}" -ge 10 ] || miss "a 'Not applicable' entry gives no reason: ${text:0:70}"
      for p in $(printf '%s' "$text" | grep -oE '`[^`]+`' | tr -d '`'); do
        case "$p" in
          AGENTS.md|CLAUDE.md|.claude/CLAUDE.md|CONTEXT.md|CONTEXT-MAP.md)
            miss "$p always applies; it cannot be 'Not applicable'" ;;
        esac
      done ;;
  esac
  kind=""; path=""; quoted=0; text=""
}

# Verify the plan's "## Documentation checked" record. $1 plan, rest: touched
# paths beyond the ones the plan names. Prints one line per problem, exit 1.
docs_check() {
  local plan="$1"; shift
  local sec line q kind="" path="" quoted=0 text="" bad=0 c body cands
  miss() { printf 'docs gate: %s\n' "$1" >&2; bad=1; }
  [ -f "$plan" ] || { miss "no such plan: $plan"; return 1; }
  sec=$(_docs_section "$plan" "Documentation checked")
  # shellcheck disable=SC2046  # split on purpose; set -f stops globbing
  cands=$(set -f; docs_candidates $(docs_plan_paths "$plan") "$@")
  [ -n "$cands" ] || return 0          # a project with no documents has no gate
  [ -n "$sec" ] || { miss "the plan has no '## Documentation checked' section"; return 1; }

  while IFS= read -r line; do
    case "$line" in
      "- Not applicable:"*) _docs_flush; kind=na; text="$line" ;;
      "- "*)
        _docs_flush; kind=applied
        path=$(printf '%s' "$line" | grep -oE '`[^`]+`' | head -1 | tr -d '`') ;;
      *)
        q=$(printf '%s' "$line" | sed -E 's/^[[:space:]]+//')
        case "$q" in
          ">"*)
            q=$(printf '%s' "${q#>}" | _docs_squash | sed -E 's/^ +| +$//g')
            if [ "$kind" != applied ] || [ ! -f "$path" ]; then
              miss "a quote sits under no readable document: ${q:0:60}"
            elif [ "${#q}" -lt 8 ] || { [ "${#q}" -lt 20 ] && ! grep -Fqx -- "$q" "$path"; }; then
              miss "$path: quote too short to show the rule was read: '$q'"
            else
              body=$(_docs_squash < "$path")
              case "$body" in
                *"$q"*) quoted=1 ;;
                *) miss "$path: quoted text is not in the document: '${q:0:60}'" ;;
              esac
            fi ;;
          *) [ "$kind" = na ] && text="$text $q" ;;
        esac ;;
    esac
  done <<< "$sec"
  _docs_flush

  while IFS= read -r c; do
    case "$sec" in
      *"\`$c\`"*) ;;
      *) miss "unaccounted document: $c (apply it with a quote, or list it as not applicable)" ;;
    esac
  done <<< "$cands"
  return "$bad"
}

# The "## Compliance review" record: who reviewed, and nothing left open.
docs_review_check() {
  local sec; sec=$(_docs_section "$1" "Compliance review")
  [ -n "$sec" ] || { echo "docs gate: the plan has no '## Compliance review' section" >&2; return 1; }
  printf '%s\n' "$sec" | grep -q '^Reviewer: ..' \
    || { echo "docs gate: Compliance review names no 'Reviewer:'" >&2; return 1; }
  if printf '%s\n' "$sec" | grep -q '^- \[ \]'; then
    echo "docs gate: Compliance review has open findings:" >&2
    printf '%s\n' "$sec" | grep '^- \[ \]' >&2; return 1
  fi
  printf '%s\n' "$sec" | grep -qiE '^- \[x\]|no violations' \
    || { echo "docs gate: Compliance review lists no finding and does not say 'No violations'" >&2; return 1; }
}

# The only writer of the implemented stamp: both records pass, against the files
# actually changed, or nothing is written.
docs_stamp() {
  local plan="$1" ok=0 tmp
  set -f
  # shellcheck disable=SC2046  # split on purpose; set -f stops globbing
  docs_check "$plan" $(docs_changed_paths) || ok=1
  set +f
  docs_review_check "$plan" || ok=1
  [ "$ok" -eq 0 ] || return 1
  grep -q '^\*\*Status:\*\* implemented' "$plan" && return 0
  tmp=$(mktemp)
  awk -v s="**Status:** implemented (uncommitted) @ $(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    { print }
    !done && /^\*\*Goal:\*\*/ { print ""; print s; done = 1 }
    END { if (!done) { print ""; print s } }' "$plan" > "$tmp" && cat "$tmp" > "$plan"
  rm -f "$tmp"
}
