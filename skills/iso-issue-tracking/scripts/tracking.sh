#!/usr/bin/env bash
# Work tracker, behind a swappable adapter. Called by the Claude Code session hooks (reconcile/end)
# and by the agent (bind/open/done). Outbound only — nothing here starts an
# agent.
# ponytail: one file. Every subcommand shares redact + the ledger; splitting it
# would buy nothing but an extra sourced path to get wrong.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$HERE/../../iso-config/scripts/lib/sibling.sh"
# shellcheck source=/dev/null
. "$(iso_sibling iso-config scripts/lib/config.sh)"
# shellcheck source=/dev/null
. "$(iso_sibling iso-config scripts/lib/branch.sh)"

TRACKER_KIND=$(iso_config_get tracker.kind)
# The ledger belongs to the tracker that wrote it -- a swap must not leave
# rows pointing at issue keys the new board never issued. tracker.ledger is
# therefore the full path, not a parent to append the kind to: appending it
# silently relocates an existing ledger, and the transition that follows
# reports "no ticket for plan" against an empty file it just created.
_ledger=$(iso_config_get tracker.ledger)
STATE="${ISO_TRACKER_STATE_DIR:-${_ledger/#\~/$HOME}}"
LEDGER="$STATE/tracked.json"
PROJECTS="$STATE/projects.json"
LABELS="$STATE/labels.json"
PROPS="$STATE/properties.json"

# Closed vocabulary. Labels are durable and awkward to clean up, so a typo must
# not be able to mint a permanent one. Emoji carries the TYPE of change; labels
# carry the AREA, and a row may carry several.
SCOPES="fe be db data ai api auth ci gh vps security doc test perf"

# medium is the floor, not "none": a board where everything is unprioritised
# sorts by nothing at all.
PRIORITIES="urgent high medium low none"
LOG="$STATE/log"

# Idempotent by nature, so the second call onwards is pure fork. 24 call sites
# reach it, and a single `open` run used to pay for `mkdir -p` a dozen times.
_STATE_READY=0
state_dir() {
  [ "$_STATE_READY" = 1 ] && return 0
  mkdir -p "$STATE" 2>/dev/null
  [ -f "$LEDGER" ] || echo '{}' > "$LEDGER" 2>/dev/null
  _STATE_READY=1
}
# One UTC stamp for the log and for a row's `since`. The reconciler compares
# `since` as text against the board's own merge times, so the shape is fixed.
utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
logf() { printf '%s %s\n' "$(utc_now)" "$*" >> "$LOG" 2>/dev/null; }

# The board property a ticket's branch is written to and found by, and the
# heading of the footer `ticket_body` appends and `adopt_ticket` cuts.
PROP_BRANCH=Branch
RESUME_HEADING='**Resume this session:**'

# The board behind the tk_* verbs. An unknown kind falls back to `none`
# rather than dying: tracking must never be able to fail the run that
# invoked it, which is the rule every call site already relies on.
_adapter="$HERE/adapters/${TRACKER_KIND}.sh"
if [ ! -f "$_adapter" ]; then
  logf "unknown tracker.kind '$TRACKER_KIND' -- falling back to none"
  _adapter="$HERE/adapters/none.sh"
fi
# shellcheck source=/dev/null
. "$_adapter"

# Trust boundary: everything sent to the board passes through here.
redact() {
  sed -E \
    -e 's/mul_[A-Za-z0-9]{16,}/[redacted]/g' \
    -e 's/sk-[A-Za-z0-9_-]{16,}/[redacted]/g' \
    -e 's/gh[pousr]_[A-Za-z0-9]{16,}/[redacted]/g' \
    -e 's/AKIA[0-9A-Z]{16}/[redacted]/g' \
    -e 's/AGE-SECRET-KEY-[A-Z0-9]{20,}/[redacted]/g' \
    -e 's/-----BEGIN [A-Z ]*KEY-----/[redacted]/g' \
    -e 's/[0-9a-f]{32,}/[redacted]/g'
}

# Project name from the git remote; "scratch" outside a repo.
project_for() {
  local d="${1:-$PWD}" url
  url=$(git -C "$d" remote get-url origin 2>/dev/null) || { echo scratch; return 0; }
  [ -n "$url" ] || { echo scratch; return 0; }
  basename "$url" .git
}

# The configured development branch, then develop, then origin's default. NOT
# main by convention. The candidates come from iso-config so that renaming
# branches.development reaches the reconciler too — this list used to be a
# second, private copy that a rename silently left behind.
integration_branch() {
  local d="${1:-$PWD}" b
  for b in $(iso_integration_candidates); do
    git -C "$d" show-ref --verify --quiet "refs/heads/$b" && { echo "$b"; return 0; }
    git -C "$d" show-ref --verify --quiet "refs/remotes/origin/$b" && { echo "$b"; return 0; }
  done
  b=$(git -C "$d" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) \
    && { echo "${b##*/}"; return 0; }
  echo ""
}

# Is this commit sitting on the base's own first-parent line?
#
# Every landing in this chain is `gh pr merge --merge` -- never rebase, never
# squash -- so a branch that truly shipped is reachable ONLY as some merge
# commit's second parent, off to the side of that line. A branch that was cut
# from the base and never committed sits directly ON it. Ancestry says yes to
# both; this is what tells them apart, and it needs no network, which is the
# whole point of the fallback that calls it.
#
# Checks the local base and origin's, because either may be the one the branch
# was cut from. A ref that does not resolve is skipped, not an error.
on_base_line() {
  local d="$1" sha="$2" base="$3" ref
  for ref in "$base" "origin/$base"; do
    git -C "$d" rev-parse --verify --quiet "$ref" >/dev/null 2>&1 || continue
    # `grep -x >/dev/null`, not `grep -qx`: -q exits at the first match, git
    # takes SIGPIPE, and under pipefail the pipeline reports 141 - a hit read
    # as a miss. Reading to the end keeps the exit status grep's own.
    git -C "$d" rev-list --first-parent "$ref" 2>/dev/null \
      | grep -Fx "$sha" >/dev/null && return 0
  done
  return 1
}

ledger_get() { state_dir; jq -r --arg k "$1" '.[$k] // empty' "$LEDGER" 2>/dev/null; }
ledger_put() {
  state_dir; local tmp; tmp=$(mktemp)
  jq --arg k "$1" --argjson v "$2" '.[$k]=$v' "$LEDGER" > "$tmp" 2>/dev/null \
    && mv "$tmp" "$LEDGER" || rm -f "$tmp"
}
ledger_del() {
  state_dir; local tmp; tmp=$(mktemp)
  jq --arg k "$1" 'del(.[$k])' "$LEDGER" > "$tmp" 2>/dev/null \
    && mv "$tmp" "$LEDGER" || rm -f "$tmp"
}

# One branch, one ticket, for good. A ticket that lands keeps its row, marked
# `landed`: dropping the row is how the next plan on that branch found nothing
# and opened FIRE-31 beside FIRE-30. The reconciler skips a landed row; the
# next status write that is not a close revives it, with a new `since` so the
# merge that closed it cannot close it again.
# Only set_status calls these two: the row follows the board, in one place.
# A row parked on a base branch is dropped as before: base branches are exempt
# from the rule, and a kept row there would answer the next `rebranch dev ...`
# with a ticket that already shipped.
ledger_land() {
  local row br; row=$(ledger_get "$1"); [ -n "$row" ] || return 0
  br=$(printf '%s' "$row" | jq -r '.branch // ""' 2>/dev/null)
  if [ -z "$br" ] || iso_is_protected "$br"; then ledger_del "$1"; return 0; fi
  ledger_put "$1" "$(printf '%s' "$row" | jq -c '.landed = true' 2>/dev/null)"
}
ledger_revive() {
  local row
  row=$(ledger_get "$1" | jq -c --arg t "$(utc_now)" \
    'select(.landed == true) | del(.landed) | .since = $t' 2>/dev/null)
  [ -z "$row" ] || ledger_put "$1" "$row"
}

# `plan` is an array of {path,state,body}: one branch carries many plans, and a
# ticket that can only name its newest one has to destroy the others to stay
# accurate. Rows written before this change hold a bare string, so coerce on
# read - two live rows is fewer than a migration script is worth.
# state is exactly one of: done | current | superseded | queued (planned for this
# branch, not started; /iso-write promotes it to current).
plan_entries() {
  state_dir
  local out
  # jq on empty input prints nothing and still exits 0, so a `|| echo []`
  # fallback never fires for a row that does not exist. Check the value, not
  # the exit status: an empty string reaching --argjson kills the write.
  out=$(ledger_get "$1" | jq -c '
    (.plan // null) as $p
    | if   ($p | type) == "array"  then $p
      elif ($p | type) == "string" then
        (if $p == "" then [] else [{path:$p, state:"current", body:""}] end)
      else [] end' 2>/dev/null)
  [ -n "$out" ] || out='[]'
  printf '%s' "$out"
}
# so a repeated call is idempotent instead of growing the row.
plan_push() {
  local key="$1" path="$2" outgoing="$3" body="${4:-}" row entries
  row=$(ledger_get "$key"); [ -n "$row" ] || return 1
  entries=$(plan_entries "$key" | jq -c \
    --arg p "$path" --arg o "$outgoing" --arg b "$body" '
      (map(select(.path == $p)) | .[0].body // "") as $had
      | map(if .state == "current" then .state = $o else . end)
      | map(select(.path != $p))
      # An empty body keeps the one on file: re-running a plan with nothing on
      # stdin is a re-render, not a request to blank its briefing.
      + [{path:$p, state:"current", body:(if $b == "" then $had else $b end)}]' 2>/dev/null) || return 1
  ledger_put "$key" "$(printf '%s' "$row" | jq -c --argjson e "$entries" '.plan = $e' 2>/dev/null)"
}

plan_current() {
  plan_entries "$1" | jq -r 'map(select(.state=="current")) | .[0].path // empty' 2>/dev/null
}

# Reverse lookup: identifier -> ticket key. Named for what it takes rather than
# for one of the two things it takes — half the call sites hand it a branch
# (/iso-push and /iso-commit hold no plan path), so `ticket_for_plan "$br"` read
# like a bug at every one of them.
# The ledger is keyed by issue, so this
# is a scan; it holds one row per open branch, not a history, so a scan is
# cheaper than a second index that can drift.
# Matched on basename: /iso-plan records whatever path it was given and
# /iso-write may hand back a different spelling of the same file. An exact
# string compare would silently no-op, which is the failure this replaces.
# A branch name resolves too, because /iso-push holds a branch and never a
# plan path - the ledger already stores the branch for the reconciler.
# Scoped to this checkout, because the ledger is one file for every repo on the
# machine and every repo has a `dev`: an unscoped branch match handed back some
# other repo's ticket, and a rebranch then wrote this repo's branch name onto
# it. Rows written before .repo existed carry none and stay visible everywhere -
# stranding them is worse than the collision they risk.
ticket_for() {
  local plan="${1:-}" base keys key elsewhere live
  [ -n "$plan" ] || return 1
  base=${plan##*/}
  state_dir
  # Every path in the plan array, not only the newest: a session resumed on an
  # older plan must find the same ticket, and a lookup that comes back empty is
  # exactly what mints a duplicate.
  keys=$(jq -r --arg b "$base" --arg a "$plan" --arg r "$(project_for "$PWD")" '
    to_entries[]
    | select(((.value.repo // "") == "") or ((.value.repo // "") == $r))
    | . as $e
    | ( ($e.value.plan // []) as $p
        | if   ($p | type) == "array"  then ($p | map(.path // ""))
          elif ($p | type) == "string" then [$p]
          else [] end ) as $paths
    | select( (($paths | map(split("/") | last) | index($b)) != null)
              or (($e.value.branch // "") == $a) )
    | (if ($e.value.landed // false) then "1 " else "0 " end) + $e.key' "$LEDGER" 2>/dev/null)
  # A live row outranks a landed one. A ticket moved onto a branch that already
  # landed once shares it with the kept row, and the retro has to reach the one
  # still open - not close the finished ticket a second time.
  live=$(printf '%s\n' "$keys" | sed -n 's/^0 //p')
  keys=${live:-$(printf '%s\n' "$keys" | sed -n 's/^1 //p')}
  # A row that matched on identifier but lost on repo scope is not the same as
  # no row at all: the first means "you are in the wrong checkout", the second
  # means "this is new work". Silence made them identical, and only one of them
  # should lead to a new ticket.
  if [ -z "$keys" ]; then
    elsewhere=$(jq -r --arg b "$base" --arg a "$plan" '
      to_entries[]
      | . as $e
      | ( ($e.value.plan // []) as $p
          | if   ($p | type) == "array"  then ($p | map(.path // ""))
            elif ($p | type) == "string" then [$p]
            else [] end ) as $paths
      | select( (($paths | map(split("/") | last) | index($b)) != null)
                or (($e.value.branch // "") == $a) )
      | "\($e.key) in \($e.value.repo // "?")"' "$LEDGER" 2>/dev/null | head -3)
    if [ -n "$elsewhere" ]; then
      logf "ticket_for: $plan matches only rows in another repo: $(printf '%s' "$elsewhere" | tr '\n' ';')"
      printf 'tracking: %s is tracked in another checkout (%s) -- not visible from %s\n' \
        "$plan" "$(printf '%s' "$elsewhere" | tr '\n' ';')" "$(project_for "$PWD")" >&2
    fi
    return 1
  fi
  key=$(printf '%s\n' "$keys" | head -1)
  # More than one row for one identifier is the bug this design exists to stop.
  # One key is still returned, because every caller wants one - but silence here
  # is how FIRE-21 stayed invisible for a day.
  if [ "$(printf '%s\n' "$keys" | grep -c .)" -gt 1 ]; then
    logf "ticket_for: $plan matches several rows: $(printf '%s' "$keys" | tr '\n' ' ')-- using $key"
    printf 'tracking: %s matches several tickets (%s) -- using %s\n' \
      "$plan" "$(printf '%s' "$keys" | tr '\n' ' ')" "$key" >&2
  fi
  echo "$key"
  return 0
}

# One plan, one ticket. There is nothing to fan out to.
# A miss also goes to stderr, not just the log: the whole point of these writes
# is that the board matches reality, and a transition that quietly moved nothing
# is indistinguishable from one that worked until someone opens the board days
# later. Still returns 0 - visible, never fatal.
move_plan_ticket() {
  local want="$1" plan="${2:-}" key
  key=$(ticket_for "$plan") \
    || { logf "$want: no ticket for plan ${plan:-<none>}"
         printf 'tracking: no ticket matches %s -- board not moved to %s\n' \
           "${plan:-<none>}" "$want" >&2
         return 0; }
  set_status "$key" "$want" && logf "$key -> $want (plan ${plan##*/})"
  return 0
}

session_file() { echo "$STATE/session-${1:-unknown}.json"; }
bound_issue() {
  local f; f=$(session_file "$1")
  [ -f "$f" ] && jq -r '.issue // empty' "$f" 2>/dev/null || true
}

# Fire-and-forget. --content-stdin, not --content: --content decodes \n and \\,
# which mangles any code pasted into a prompt.
comment_bg() {
  local key="$1" body="$2"
  ( printf '%s' "$body" | tk_issue_comment "$key" \
      || logf "comment add $key failed" ) &
  disown 2>/dev/null || true
}

# --no-start is enforced in the adapter's tk_issue_status, not here: the flag
# and its reason sit on that one line, in whichever adapter is loaded. Naming
# the adapter here would put a vendor name in this file, which contract.test.sh
# forbids — and rightly, since the point is that this layer does not know one.
set_status() {
  local key="$1" want="$2" got
  tk_issue_status "$key" "$want" || { logf "status write refused: $key -> $want"; return 1; }
  # Read it back. FIRE-19 was logged "-> done" and dropped from the ledger while
  # the board stayed in_review: the write returned success, the transition never
  # happened, and nothing would ever move that row again. So the row follows
  # the board only below this check, and no caller touches it.
  got=$(tk_issue_get_status "$key")
  # An empty read-back cannot be verified; do not invent a failure.
  if [ -n "$got" ] && [ "$got" != "$want" ]; then
    logf "status did not stick: $key wanted $want, board says $got"
    printf 'tracking: %s did not move to %s (board says %s)\n' "$key" "$want" "$got" >&2
    return 1
  fi
  case "$want" in
    done)      ledger_land "$key" ;;
    cancelled) ledger_del "$key" ;;
    *)         ledger_revive "$key" ;;
  esac
  return 0
}

current_user_name() { tk_current_user; }

# name -> value into one of the small JSON caches: projects, labels, properties.
cache_put() {
  local tmp; tmp=$(mktemp)
  jq --arg n "$2" --arg i "$3" '.[$n]=$i' "$1" > "$tmp" 2>/dev/null \
    && mv "$tmp" "$1" || rm -f "$tmp"
}
# title -> id cache; issue create takes an id, not a title.
# From the cache or the board, never created: a question about a branch must
# not mint a project.
project_id_lookup() {
  local name="$1" id
  state_dir; [ -f "$PROJECTS" ] || echo '{}' > "$PROJECTS"
  id=$(jq -r --arg n "$name" '.[$n] // empty' "$PROJECTS" 2>/dev/null)
  [ -n "$id" ] && { echo "$id"; return 0; }
  id=$(tk_project_list | awk -F'\t' -v n="$name" '$2==n {print $1; exit}')
  [ -n "$id" ] || return 1
  cache_put "$PROJECTS" "$name" "$id"
  echo "$id"
}
project_id_for() {
  local name="$1" id
  id=$(project_id_lookup "$name") && { echo "$id"; return 0; }
  # No --priority flag exists on project create or update (CLI 0.4.26), so a
  # new project lands at priority "none" and has to be set in the UI.
  id=$(tk_project_create "$name" "$(current_user_name)")
  [ -z "$id" ] && { logf "could not resolve project $name"; return 1; }
  cache_put "$PROJECTS" "$name" "$id"
  echo "$id"
}

# Fixed map, not a hash. The vocabulary is closed, so a lookup is shorter and
# collision-free; hashing known strings into fewer buckets collides for no gain.
label_color_for() {
  case "$1" in
    fe)       echo "#3b82f6" ;;   # blue
    be)       echo "#8b5cf6" ;;   # violet
    db)       echo "#0ea5e9" ;;   # sky
    data)     echo "#ec4899" ;;   # pink
    ai)       echo "#a855f7" ;;   # purple
    api)      echo "#06b6d4" ;;   # cyan
    auth)     echo "#f43f5e" ;;   # rose
    ci)       echo "#14b8a6" ;;   # teal
    gh)       echo "#64748b" ;;   # slate
    vps)      echo "#f97316" ;;   # orange
    security) echo "#ef4444" ;;   # red
    doc)      echo "#f59e0b" ;;   # amber
    test)     echo "#10b981" ;;   # green
    perf)     echo "#84cc16" ;;   # lime
    *)        echo "#6b7280" ;;   # grey, unreachable while SCOPES is enforced
  esac
}

# Custom property definitions are workspace-wide and owner-only, so create once
# and cache the fact. Values are addressed by name afterwards, so no id to keep.
ensure_property() {
  local name="$1" type="$2"
  state_dir; [ -f "$PROPS" ] || echo '{}' > "$PROPS"
  [ "$(jq -r --arg n "$name" '.[$n] // empty' "$PROPS" 2>/dev/null)" = "1" ] && return 0
  if ! tk_property_list | grep -xF "$name" >/dev/null; then
    tk_property_create "$name" "$type" \
      || { logf "could not create property $name"; return 1; }
  fi
  cache_put "$PROPS" "$name" 1
}

# name -> id, same cache/lookup/create shape as project_id_for. issue create has
# no --label flag, so the label is attached after the issue exists.
label_id_for() {
  local name="$1" id
  state_dir; [ -f "$LABELS" ] || echo '{}' > "$LABELS"
  id=$(jq -r --arg n "$name" '.[$n] // empty' "$LABELS" 2>/dev/null)
  [ -n "$id" ] && { echo "$id"; return 0; }
  id=$(tk_label_list | awk -F'\t' -v n="$name" '$2==n {print $1; exit}')
  if [ -z "$id" ]; then
    id=$(tk_label_create "$name" "$(label_color_for "$name")")
  fi
  [ -z "$id" ] && { logf "could not resolve label $name"; return 1; }
  cache_put "$LABELS" "$name" "$id"
  echo "$id"
}

# Shared by the bind arm and by open. A function, not a re-exec: open would
# otherwise depend on the script being +x, which packaging can get wrong.
do_bind() {
  local sid="$1" key="$2" who="${3:-iso}" plan="${4:-}" promote="${5:-1}" br proj st row entries
  [ -n "$sid" ] && [ -n "$key" ] || { logf "bind needs <session_id> <key>"; return 1; }
  br=$(iso_current_branch)
  proj=$(project_for "$PWD")
  printf '{"issue":"%s"}' "$key" > "$(session_file "$sid")" 2>/dev/null
  # Merge into the row, never replace it. The ledger row is an open object -
  # other arms and future ones write fields do_bind knows nothing about, and a
  # wholesale rewrite dropped them silently.
  row=$(ledger_get "$key"); [ -n "$row" ] || row='{}'
  entries=$(plan_entries "$key")
  # bind means "this is the plan being worked now", so the given plan must end up
  # current. addplan and replan have already settled the outgoing entry with
  # their own state by the time they call this, so it is a no-op for them; a bare
  # `bind` gets addplan's reading, and `replan` is the explicit way to say the
  # previous plan was wrong instead.
  if [ -n "$plan" ]; then
    entries=$(printf '%s' "$entries" | jq -c --arg p "$plan" '
      if ((map(select(.state == "current")) | .[0].path // "") == $p) then .
      else ( (map(select(.path == $p)) | .[0].body // "") as $keep
             | map(if .state == "current" then .state = "done" else . end)
             | map(select(.path != $p))
             + [{path:$p, state:"current", body:$keep}] )
      end' 2>/dev/null)
    [ -n "$entries" ] || entries=$(jq -nc --arg p "$plan" '[{path:$p, state:"current", body:""}]')
  fi
  # `since` is when this ticket first took a branch, and only the first bind
  # writes it. The reconciler needs it to tell this ticket's merge from an older
  # one made from the same branch name.
  ledger_put "$key" "$(printf '%s' "$row" | jq -c \
    --arg r "$proj" --arg b "$br" --arg o "$who" --argjson e "$entries" \
    --arg t "$(utc_now)" \
    '. + {repo:$r, branch:$b, project:$r, opened_by:$o, plan:$e, since:(.since // $t)}' 2>/dev/null)"
  # Branch on the ticket, not only in the local ledger: the board should stay
  # readable without the local ledger, and from another machine.
  if [ -n "$br" ]; then
    ensure_property "$PROP_BRANCH" text \
      && { tk_issue_property "$key" "$PROP_BRANCH" "$br" \
           || logf "branch property set failed on $key"; }
  fi

  # `bind` attaches a session to work already underway, so it promotes.
  # `open` does not: /iso-plan leaves the ticket at todo and /iso-write owns the
  # move to in_progress. Promoting here would write a status nobody asked for.
  if [ "$promote" = "1" ]; then
    st=$(tk_issue_get_status "$key")
    case "$st" in
      backlog|todo) set_status "$key" in_progress && logf "bind $key: $st -> in_progress" ;;
    esac
  fi
  return 0
}

# Section heading from a plan filename. Derived, never passed in: one more flag
# on addplan is one more thing a caller gets wrong, and the filename already
# carries the name someone chose for this plan.
plan_label() {
  local base="${1##*/}"
  base="${base%.md}"
  base=$(printf '%s' "$base" \
    | sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}-//; s/^(feat|fix|chore|refactor|docs?|test|perf|style|build)-//')
  printf '%s' "${base//-/ }"
}

# The whole ticket description, rendered from the plan array. Pure: no board
# read, no remote state, so the same entries always produce the same bytes and a
# damaged description is repaired by rendering it again. This is what makes a
# multi-plan body safe - the alternative, read-modify-write against the board,
# is what deleted the first plan on FIRE-20.
# Markers are single codepoints on purpose: the variation-selector form of the
# triangle is a format character, and it does not survive every pipe it passes
# through on the way to the board.
# $1 session id, $2 agent kind, $3 intro prose (may be empty), $4 entries JSON.
render_body() {
  local sid="$1" agent="$2" intro="$3" entries="${4:-[]}"
  local out="" path state body label marker cur=""
  [ -n "$intro" ] && out="$intro"
  # The body travels in the same row, base64'd. Re-querying `$entries` per row
  # for a field the first query was already holding cost one jq fork per plan;
  # base64 because a body carries newlines and tabs, which @tsv cannot.
  while IFS=$'\t' read -r path state b64; do
    [ -n "$path" ] || continue
    case "$state" in
      done)       marker="✅" ;;
      superseded) marker="⊘"  ;;
      queued)     marker="⏳" ;;
      *)          marker="▶"  ; cur="$path" ;;
    esac
    label=$(plan_label "$path")
    body=$(printf '%s' "$b64" | base64 -d 2>/dev/null)
    if [ -n "$out" ]; then
      out=$(printf '%s\n\n## %s %s\n\n`%s` - %s' "$out" "$marker" "$label" "$path" "$state")
    else
      out=$(printf '## %s %s\n\n`%s` - %s' "$marker" "$label" "$path" "$state")
    fi
    [ -n "$body" ] && out=$(printf '%s\n\n%s' "$out" "$body")
  done <<< "$(printf '%s' "$entries" \
    | jq -r '.[]? | [.path, .state, ((.body // "") | @base64)] | @tsv' 2>/dev/null)"
  # Footer once, at the end - not once per section. Only the current plan gets a
  # runnable command; a `/iso-write` on a shipped or abandoned plan is a trap.
  printf '%s' "$out" | ticket_body "$sid" "$agent" "$cur"
}

# The ticket body a caller pipes in, plus the two resume blocks. Shared by `open`
# and `replan` so a replanned ticket is shaped exactly like a fresh one - a ticket
# whose footer depends on which verb last touched it is a ticket you have to read
# twice. $1 session id, $2 agent kind, $3 plan path (may be empty).
# Body on stdin; prints the finished description.
ticket_body() {
  local sid="$1" agent="$2" plan="${3:-}" desc="" resume root
  [ -t 0 ] || desc=$(cat 2>/dev/null | redact | head -c 8000 || true)
  # Resume block, appended after redaction so the command is never mangled.
  # The script already knows the session id, so this cannot be forgotten - and
  # a session uuid survives redact because its dashes break the hex run.
  # Only when claude is doing the work. --agent codex means the work happens in
  # a session this command cannot reach, and a resume line that resumes nothing
  # is worse than none - it reads as an offer.
  # Two blocks, not one line: resume the session, then paste the slash command
  # into it. Separate so each copies on its own - the resume is worth running
  # by itself to read the session back, and the invocation is what you paste
  # once you are in. The plan path is never retyped by hand either way.
  if [ "$agent" = "claude" ]; then
    # cd first: the ticket is read from anywhere, and `claude --resume` binds to
    # the directory it starts in. One line so it stays a single copy-paste.
    root=$(git rev-parse --show-toplevel 2>/dev/null || printf '.')
    resume=$(printf '%s\n\n```bash\ncd %s && claude --resume %s --dangerously-skip-permissions\n```' "$RESUME_HEADING" "$root" "$sid")
    if [ -n "$plan" ]; then
      resume=$(printf '%s\n\n**Then implement the plan:**\n\n```\n/iso-write %s\n```' "$resume" "$plan")
    fi
    if [ -n "$desc" ]; then desc=$(printf '%s\n\n---\n\n%s' "$desc" "$resume")
    else desc="$resume"; fi
  fi
  printf '%s' "$desc"
}

# A ticket the board holds for this branch and the ledger does not: one that
# landed before landed rows were kept, or one opened on another machine. The
# row is rebuilt, landed when the board says done. Its plan list is gone, so
# the description the board has now becomes one finished entry - the next
# render then keeps it instead of replacing it with the newest plan alone.
# Base branches are exempt, as in `open`: every repo has a `dev`, and tickets
# that were opened on it and never moved would all answer.
# Prints "<KEY>\t<status>", the board's answer, so the caller asks nothing twice.
adopt_ticket() {
  local br="$1" proj pid found key st desc
  iso_is_protected "$br" && return 1
  proj=$(project_for "$PWD")
  pid=$(project_id_lookup "$proj") || return 1
  # A cancelled ticket does not hold its branch: that work was abandoned.
  found=$(tk_issue_by_property "$PROP_BRANCH" "$br" "$pid" | awk -F'\t' '$2 != "cancelled"')
  IFS=$'\t' read -r key st <<< "$found"     # the first line; the rest is logged
  [ -n "$key" ] || return 1
  case "$found" in *$'\n'*)
    logf "adopt: several tickets carry $br: $(printf '%s' "$found" | cut -f1 | tr '\n' ' ')-- using $key" ;;
  esac
  # Unreadable is not empty: adopting with no body would let the next render
  # wipe a description this run never saw.
  desc=$(tk_issue_get_description "$key") \
    || { logf "adopt: could not read $key, not adopting"; return 1; }
  # Everything above the resume footer, which the render writes again.
  desc=$(printf '%s\n' "$desc" | awk -v heading="$RESUME_HEADING" '
    $0 == heading { exit }
    { line[++n] = $0 }
    END {
      while (n > 0 && line[n] ~ /^[[:space:]]*$/) n--
      if (n > 0 && line[n] == "---") n--
      while (n > 0 && line[n] ~ /^[[:space:]]*$/) n--
      for (i = 1; i <= n; i++) print line[i]
    }')
  # A live ticket is stamped now: whatever merged from this branch name before
  # this ledger knew the ticket is not its merge.
  ledger_put "$key" "$(jq -nc --arg r "$proj" --arg b "$br" --arg d "$desc" --arg s "$st" --arg t "$(utc_now)" '
    {repo:$r, branch:$b, project:$r, opened_by:"iso",
     plan:(if $d == "" then [] else [{path:"earlier-plans", state:"done", body:$d}] end)}
    + (if $s == "done" then {landed:true} else {since:$t} end)')"
  logf "adopt $key: the board says it carries $br, row rebuilt"
  printf '%s\t%s\n' "$key" "$st"
}

# The ticket for the branch checked out right now, or nothing. A landed ticket
# still answers: one branch carries one ticket for good, and a new plan on a
# branch that already shipped reopens it. Only a cancelled ticket does not
# count - that work was abandoned, not continued.
ticket_for_branch() {
  local br key st found
  br=$(iso_current_branch)
  [ -n "$br" ] || return 1
  if key=$(ticket_for "$br"); then
    st=$(tk_issue_get_status "$key")
  else
    # Captured first, read second: an `IFS=... read <<< "$(...)"` runs the
    # substitution under that IFS too, and a tab-only IFS stops
    # iso_is_protected from splitting its branch list.
    found=$(adopt_ticket "$br") || return 1
    IFS=$'\t' read -r key st <<< "$found"
  fi
  [ "$st" = "cancelled" ] && return 1
  printf '%s\t%s\n' "$key" "$st"
}

# Sourced by the self-check to exercise the functions in isolation. Without
# this the dispatch below runs and `exit 0` kills the sourcing shell, which
# would make the whole test file pass by printing nothing.
(return 0 2>/dev/null) && return 0

# Installed globally, so it runs in every directory the agent opens. Outside a
# repo there is no project to file against and no branch to reconcile, and a
# project minted for ~/Downloads is noise nobody asked for. Placed after the
# sourced-guard: the self-check sources this file and must not be gated.
# Installed globally, so it runs in every directory the agent opens. Outside a
# repo there is nothing to file against - but exiting without a word made a
# lookup run from the wrong directory indistinguishable from one that found
# nothing, which is one way a duplicate ticket gets minted.
if ! git rev-parse --show-toplevel >/dev/null 2>&1; then
  logf "not a git repo ($PWD), skipping ${1:-<none>}"
  exit 0
fi

# --- keeping the board on track with the work --------------------------------
# The chain opens and moves tickets at its own boundaries, so anything done
# outside it (a plan a planner wrote without the Tracking step, a PR opened by
# hand) never reached the board. `audit` finds that drift, `adopt-plan` and
# `adopt-pr` close it, and the session hook runs `audit --fix` so the board is
# repaired at the start of the next session instead of discovered months later.
KEY_RE='[A-Z][A-Z0-9]*-[0-9]+'

emoji_for_type() {
  case "$1" in
    feat) printf '✨' ;; fix) printf '🐛' ;; refactor) printf '♻️' ;;
    docs|doc) printf '📝' ;; test) printf '🧪' ;;
    chore|build|ci|perf|style) printf '⚙️' ;;
  esac
}

# "FIRE-9 feat(x): add the y" -> "✨ Add the y". A caller that can write a better
# sentence passes --title; this is the floor, not the target.
title_from_pr() {
  local t="$1" ty rest e
  t=$(printf '%s' "$t" | sed -E "s/^$KEY_RE //")
  ty=$(printf '%s' "$t" | sed -nE 's/^([a-z]+)(\([^)]*\))?!?: .*/\1/p')
  rest=$(printf '%s' "$t" | sed -E 's/^[a-z]+(\([^)]*\))?!?: //')
  rest="$(printf '%s' "${rest:0:1}" | tr '[:lower:]' '[:upper:]')${rest:1}"
  e=$(emoji_for_type "$ty")
  printf '%s' "${e:+$e }$rest"
}

# The sentence under "Summary" in a PR body, else nothing.
pr_summary() {
  printf '%s' "$1" | awk '/^###/ { if (on) exit; if ($0 ~ /[Ss]ummary/) { on=1; next } } on' \
    | sed '/^[[:space:]]*$/d' | head -6
}

plan_is_implemented() { grep -q '^\*\*Status:\*\* implemented' "$1" 2>/dev/null; }

# The window audit looks back over. Older drift is history, and reporting it on
# every session start would teach everyone to ignore the report.
audit_cutoff() {
  local d="${ISO_TRACKER_AUDIT_DAYS:-14}"
  date -u -v-"${d}"d +%Y-%m-%d 2>/dev/null || date -u -d "-$d days" +%Y-%m-%d
}

# Open the ticket and give it everything a ticket the chain made would have:
# Branch property, scope labels, ledger row. $1 status, $2 title, $3 priority,
# $4 scopes (space separated), $5 branch. Body on stdin. Prints the key.
create_tracked() {
  local status="$1" title="$2" priority="$3" scopes="$4" br="$5" pid key sc lid safe
  pid=$(project_id_for "$(project_for "$PWD")") || return 1
  safe=$(printf '%s' "$title" | redact | head -c 200)
  key=$(redact | tk_issue_create "$pid" "$status" "$safe" "${priority:-medium}" "$(current_user_name)")
  [ -n "$key" ] || return 1
  ensure_property "$PROP_BRANCH" text && tk_issue_property "$key" "$PROP_BRANCH" "$br"
  for sc in $scopes; do
    printf '%s' " $SCOPES " | grep -q " $sc " || { logf "adopt: unknown scope '$sc', dropping it"; continue; }
    lid=$(label_id_for "$sc") && [ -n "$lid" ] && tk_issue_label "$key" "$lid"
  done
  printf '%s' "$key"
}

# Put a plan on a ticket that already exists without starting it: a later phase
# of work that will happen on the same branch. One branch, one ticket - a plan
# for work on a branch that has a ticket never gets a ticket of its own.
# $1 key, $2 plan path, $3 state (queued, or done for a plan already
# implemented), $4 body. A current entry with no body of its own takes the
# description the board holds now (cut above the resume footer), because `open`
# wrote that description straight to the board and only the ledger knows it by
# path: re-rendering without this would delete the first plan's briefing.
queue_plan() {
  local key="$1" plan="$2" state="$3" body="$4" row entries desc first sid
  row=$(ledger_get "$key"); [ -n "$row" ] || return 1
  entries=$(plan_entries "$key")
  if printf '%s' "$entries" | jq -e --arg p "$plan" 'any(.[]; .path == $p)' >/dev/null 2>&1; then
    return 0
  fi
  desc=$(tk_issue_get_description "$key") || return 1
  first=$(printf '%s\n' "$desc" | awk -v h="$RESUME_HEADING" '
    index($0, h) { exit } { l[n++] = $0 }
    END { while (n > 0 && (l[n-1] == "" || l[n-1] == "---")) n--; for (i = 0; i < n; i++) print l[i] }')
  # A description that was rendered before already wears the current plan's
  # heading block ("## ▶ label", the path line); that is structure, not briefing.
  first=$(printf '%s\n' "$first" | awk '
    NR == 1 && /^## / { skip = 1; next }
    skip && /^`.*` - / { skip = 2; next }
    skip && /^[[:space:]]*$/ { next }
    { skip = 0; print }')
  sid=$(printf '%s' "$desc" | sed -n 's/.*claude --resume \([0-9a-f-]*\).*/\1/p' | head -1)
  entries=$(printf '%s' "$entries" | jq -c --arg p "$plan" --arg s "$state" --arg b "$body" --arg f "$first" '
    map(if .state == "current" and ((.body // "") == "") then .body = $f else . end)
    + [{path:$p, state:$s, body:$b}]') || return 1
  ledger_put "$key" "$(printf '%s' "$row" | jq -c --argjson e "$entries" '.plan = $e')"
  desc=$(render_body "${sid:-none}" "$([ -n "$sid" ] && echo claude || echo codex)" "" "$entries")
  [ -n "$desc" ] && { printf '%s' "$desc" | tk_issue_describe "$key" || logf "queue_plan: description update failed on $key"; }
  printf 'Plan queued - `%s` is the next piece of work on this branch. It is not started: the description carries it as upcoming.\n' \
    "$plan" | redact | tk_issue_comment "$key" || logf "queue_plan: comment failed on $key"
  return 0
}

# --- the ticket follows the work ----------------------------------------------
# Work can leave the branch its ticket sits on. FIRE-38's last phase was
# committed on a fresh branch: the old one had nothing left to merge, so the
# ticket could never close, and the audit had a second ticket (FIRE-50) opened
# for the same work. The plan file is what ties the two together.

# stdin: a unified diff. Prints the plan files that change was EXECUTING: it
# ticked a step or stamped a Status. Rewording a plan, or a docs sweep across
# many plans, is not working on them and moves nothing.
executed_plans() {
  awk -v d="$(iso_config_get paths.plans)/" '
    /^\+\+\+ / { f = $2; sub(/^b\//, "", f); next }
    index(f, d) == 1 && /^\+(\*\*Status:\*\* |[[:space:]]*- \[[xX]\])/ && !seen[f]++ { print f }'
}

# stdin: plan paths. Prints the one open ticket that holds them; nothing when
# there is none, or when there are several and choosing would be a guess.
carrier_ticket() {
  local f k found=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    k=$(ticket_for "$f" 2>/dev/null) || continue
    [ "$(ledger_get "$k" | jq -r '.landed // false')" = "true" ] && continue
    case " $found " in *" $k "*) ;; *) found="$found $k" ;; esac
  done
  set -- $found
  [ "$#" -gt 1 ] && logf "carrier: several tickets hold these plans:$found -- moving none"
  [ "$#" -eq 1 ] && printf '%s' "$1"
  return 0
}

# True when the branch has no commit the base is missing (or is gone): nothing
# on it is still waiting to merge.
branch_spent() {
  local br="$1" ib="$2" base ref n
  base="origin/$ib"; git rev-parse --verify --quiet "$base" >/dev/null 2>&1 || base="$ib"
  for ref in "$br" "origin/$br"; do
    git rev-parse --verify --quiet "$ref" >/dev/null 2>&1 || continue
    n=$(git rev-list --count "$base..$ref" 2>/dev/null) || return 1
    [ "$n" = "0" ] || return 1
  done
  return 0
}

# Point a ticket's ledger row and Branch property at another branch. $3 is the
# new `since`: merges older than it are not this ticket's.
move_branch() {
  local key="$1" newbr="$2" since="$3" row
  row=$(ledger_get "$key"); [ -n "$row" ] || return 1
  ledger_put "$key" "$(printf '%s' "$row" | jq -c --arg b "$newbr" --arg t "$since" \
    'if .branch == $b then . else .branch = $b | .since = $t end' 2>/dev/null)"
  ensure_property "$PROP_BRANCH" text \
    && { tk_issue_property "$key" "$PROP_BRANCH" "$newbr" \
         || logf "move_branch: branch property set failed on $key"; }
  return 0
}

# On a feature branch with no ticket, whose changes execute the plan of an open
# ticket whose own branch has nothing left to merge: that ticket moved here.
follow_ticket() {
  local br ib mb key old
  br=$(iso_current_branch)
  [ -n "$br" ] || return 0
  iso_is_protected "$br" && return 0
  ticket_for_branch >/dev/null 2>&1 && return 0
  ib=$(integration_branch "$PWD"); [ -n "$ib" ] || ib=dev
  mb=$(git merge-base HEAD "origin/$ib" 2>/dev/null || git merge-base HEAD "$ib" 2>/dev/null) || return 0
  key=$(git diff --no-ext-diff --no-color --src-prefix=a/ --dst-prefix=b/ "$mb" -- "$(iso_config_get paths.plans)" 2>/dev/null \
        | executed_plans | carrier_ticket)
  [ -n "$key" ] || return 0
  old=$(ledger_get "$key" | jq -r '.branch // empty')
  [ -n "$old" ] && [ "$old" != "$br" ] || return 0
  # A base branch holds tickets /iso-plan opened and /iso-write has not moved
  # yet; it is always "spent", and moving off it is exactly right.
  iso_is_protected "$old" || branch_spent "$old" "$ib" || return 0
  move_branch "$key" "$br" "$(utc_now)" || return 0
  logf "follow $key -> $br (was $old)"
  echo "move   $key: its plan is being worked on $br -- the ticket follows (was $old)"
}

# Bring the ticket of the current branch back in line with the plan files, and
# print one line per change. Runs after every commit (iso-commit) and on
# `audit --fix`, so a plan written, finished or stamped implemented never waits
# for someone to remember the ticket. Adds and repairs only; never comments.
#  - a plan file this branch touched that no ticket holds joins the branch
#    ticket (queued, or done when its file says implemented);
#  - a queued plan whose file now says implemented becomes done;
#  - a ticket still todo / in_progress / backlog whose current plan is
#    implemented moves to in_review.
sync_branch() {
  local key ib mb pdir f st qs body entries held row cp changed=0 doneps desc sid
  iso_is_protected "$(iso_current_branch)" && return 0
  follow_ticket
  key=$(ticket_for_branch | cut -f1); [ -n "$key" ] || return 0
  ib=$(integration_branch "$PWD"); [ -n "$ib" ] || ib=dev
  mb=$(git merge-base HEAD "origin/$ib" 2>/dev/null || git merge-base HEAD "$ib" 2>/dev/null || true)
  pdir=$(iso_config_get paths.plans)
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    case "${f##*/}" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-*.md) ;; *) continue ;; esac
    ticket_for "$f" >/dev/null 2>&1 && continue
    body=$(sed -n 's/^\*\*Goal:\*\* //p' "$f" | head -1 | redact)
    qs=queued; plan_is_implemented "$f" && qs="done"
    queue_plan "$key" "$f" "$qs" "$body" \
      && echo "plan   $key <- $f ($qs)"
  done < <( { [ -n "$mb" ] && git diff --name-only "$mb" -- "$pdir"; git ls-files -o --exclude-standard -- "$pdir"; } 2>/dev/null | sort -u )

  entries=$(plan_entries "$key"); doneps=""
  while IFS= read -r f; do
    [ -n "$f" ] && [ -f "$f" ] && plan_is_implemented "$f" && doneps="$doneps$f
"
  done < <(printf '%s' "$entries" | jq -r '.[] | select(.state == "queued") | .path')
  if [ -n "$doneps" ]; then
    row=$(ledger_get "$key")
    entries=$(printf '%s' "$entries" | jq -c --arg l "$doneps" '
      ($l | split("\n")) as $d
      | map(if .state == "queued" and (.path as $p | $d | index($p)) then .state = "done" else . end)')
    ledger_put "$key" "$(printf '%s' "$row" | jq -c --argjson e "$entries" '.plan = $e')"
    changed=1
    printf '%s' "$doneps" | while IFS= read -r f; do [ -n "$f" ] && echo "plan   $key: $f is implemented -- marked done"; done
  fi
  if [ "$changed" -eq 1 ]; then
    if printf '%s' "$entries" | jq -e 'any(.[]; .state == "current" and ((.body // "") == ""))' >/dev/null 2>&1; then
      logf "sync $key: current plan has no body on file, description not re-rendered"
    else
      desc=$(tk_issue_get_description "$key") || desc=""
      sid=$(printf '%s' "$desc" | sed -n 's/.*claude --resume \([0-9a-f-]*\).*/\1/p' | head -1)
      desc=$(render_body "${sid:-none}" "$([ -n "$sid" ] && echo claude || echo codex)" "" "$entries")
      [ -n "$desc" ] && { printf '%s' "$desc" | tk_issue_describe "$key" || logf "sync: description update failed on $key"; }
    fi
  fi
  cp=$(plan_current "$key")
  if [ -n "$cp" ] && [ -f "$cp" ] && plan_is_implemented "$cp"; then
    st=$(tk_issue_get_status "$key")
    case "$st" in
      todo|in_progress|backlog)
        set_status "$key" in_review && echo "status $key was $st but its plan is implemented -- moved to in_review" ;;
    esac
  fi
  return 0
}

# A board that cannot be written to is said out loud, once, before any write
# tries. Every write below is best-effort and exits 0 on failure, which is right
# for the run that called it and wrong for the person reading the result: an
# expired session used to look exactly like "tracking is off". The session hooks
# (end, reconcile) stay quiet - nobody is at the terminal to read them.
# `ready` is the same check as a verb, exit 3, for a skill that wants to ask the
# user to sign in rather than just report it.
case "${1:-}" in
  open|addplan|replan|progress|review|blocked|retro|comment|bind|done|rebranch|ready|adopt-plan|adopt-pr|attach|audit|sync|follow)
    if ! why=$(tk_ready 2>/dev/null); then
      logf "board not ready: $why (${1})"
      printf 'tracking: %s\n' "$why" >&2
      [ "${1}" = "ready" ] && exit 3
      exit 0
    fi
    [ "${1}" = "ready" ] && exit 0
    ;;
esac

case "${1:-}" in

  end)
    state_dir
    payload=$(cat 2>/dev/null || true)
    sid=$(printf '%s' "$payload" | jq -r '.session_id // empty' 2>/dev/null)
    issue=$(bound_issue "$sid")
    # Only the session file goes. A "session ended" comment on every stop buried
    # the real ones (plan added, plan queued, retro) in noise; the board says what
    # the work did, never that a terminal closed.
    [ -n "$issue" ] && rm -f "$(session_file "$sid")"
    ;;

  bind)
    state_dir
    do_bind "${2:-}" "${3:-}" "${4:-iso}" && echo "${3:-}"
    ;;

  # The three writes the iso-* chain makes at its own boundaries. Each takes a
  # plan path because that is the only identifier /iso-write and /iso-push both
  # hold; neither knows a session id or an issue key.
  # The merge is the one moment where "it shipped" and "someone still remembers
  # why" overlap. The reconciler can see a merge but never the story, so it
  # closes without a retro; this arm is the path that has both.
  # stdin: the retro body, as-is.
  retro)
    state_dir
    plan="${2:-}"
    key=$(ticket_for "$plan") \
      || { logf "retro: no ticket for plan ${plan:-<none>}"; exit 0; }
    body=""
    [ -t 0 ] || body=$(cat 2>/dev/null | redact | head -c 4000 || true)
    if [ -n "$body" ]; then
      printf '%s' "$body" | tk_issue_comment "$key" \
        || logf "retro: comment failed on $key"
    fi
    set_status "$key" "done" && logf "$key -> done (retro, plan ${plan##*/})"
    ;;

  # Is there a ticket for the branch I am on, landed or not? Prints "<KEY>\t<status>" or
  # nothing. /iso-plan asks this before writing a ticket: on a base branch it is
  # empty and a fresh ticket is opened, on a feature branch that already carries
  # work it names the ticket to replan against.
  ticket-for-branch)
    state_dir
    ticket_for_branch || exit 0
    ;;

  # The branch a ticket lives on changes after the ticket is opened: /iso-write
  # cuts one from the plan filename, /iso-push rescues commits off a protected
  # branch, /iso-commit gates before the commit lands. Both the ledger row and
  # the board have to follow, and the ledger is the one that bites - it is the
  # key ticket_for_branch resolves by, so a stale row makes the ticket
  # unfindable from the branch the work is actually on.
  # $2 identifies the ticket: a plan path, or the branch it is moving OFF.
  # Resolve BEFORE the ledger write; afterwards the old identifier matches
  # nothing and a second run would look like a miss.
  # No ticket comment: a branch move is bookkeeping, and one comment per move
  # buries the retro that actually matters.
  rebranch)
    state_dir
    ident="${2:-}"; newbr="${3:-}"
    [ -n "$ident" ] && [ -n "$newbr" ] \
      || { logf "rebranch needs <identifier> <new-branch>"; exit 0; }
    key=$(ticket_for "$ident") \
      || { logf "rebranch: no ticket for $ident"; exit 0; }
    # A new branch restarts the clock the reconciler reads: an older merge made
    # from that branch name is not this ticket's.
    move_branch "$key" "$newbr" "$(utc_now)"
    logf "rebranch $key -> $newbr (from $ident)"
    ;;

  # The read half. /iso-commit needs the ticket's branch to offer a resume and
  # holds no plan path, so it cannot reach the ledger any other way.
  branch-of)
    state_dir
    key=$(ticket_for "${2:-}") || exit 0
    ledger_get "$key" | jq -r '.branch // empty' 2>/dev/null
    ;;

  # A further plan on a branch that already has one. The previous plan shipped -
  # that is the whole difference from `replan`, where it was wrong. Both keep
  # every plan visible; only the state on the outgoing entry differs.
  # stdin: this plan's section body.
  addplan)
    state_dir
    sid="${2:-}"; plan=""; key=""; agent=claude; title=""; intro=""
    shift 2 2>/dev/null || shift $#
    while [ $# -gt 0 ]; do
      case "$1" in
        --plan)  plan="${2:-}";  shift 2 ;;
        --key)   key="${2:-}";   shift 2 ;;
        --agent) agent="${2:-}"; shift 2 ;;
        --title) title="${2:-}"; shift 2 ;;
        --intro) intro="${2:-}"; shift 2 ;;
        *) logf "addplan: ignoring unknown arg $1"; shift ;;
      esac
    done
    if [ -z "$sid" ] || [ -z "$plan" ]; then
      logf "addplan needs <session_id> --plan <path>"; exit 0
    fi
    if [ -z "$key" ]; then
      key=$(ticket_for_branch | cut -f1)
      if [ -z "$key" ]; then
        logf "addplan: no ticket for this branch -- open one instead"
        printf 'tracking: no ticket for this branch -- nothing to add to\n' >&2
        exit 0
      fi
    fi
    body=""
    [ -t 0 ] || body=$(cat 2>/dev/null | redact | head -c 8000 || true)
    was=$(plan_current "$key")
    plan_push "$key" "$plan" "done" "$body" \
      || { logf "addplan: no ledger row for $key"; exit 0; }
    desc=$(render_body "$sid" "$agent" "$intro" "$(plan_entries "$key")")
    if [ -n "$desc" ]; then
      printf '%s' "$desc" | tk_issue_describe "$key" \
        || logf "addplan: description update failed on $key"
    fi
    if [ -n "$title" ]; then
      safe=$(printf '%s' "$title" | redact | head -c 200)
      tk_issue_title "$key" "$safe" \
        && logf "$key retitled: $safe" \
        || logf "retitle failed on $key"
    fi
    printf 'Plan added - `%s` continues from `%s`, which is done. The description above carries both.\n' \
      "$plan" "${was:-<none>}" | redact | tk_issue_comment "$key" \
      || logf "addplan: comment failed on $key"
    st=$(tk_issue_get_status "$key")
    case "$st" in
      todo|backlog|in_review|blocked|done)
        set_status "$key" in_progress \
          && logf "$key -> in_progress (addplan, ${plan##*/}, was ${was:-<none>}, from $st)" ;;
      *) logf "$key addplan ${plan##*/} (was ${was:-<none>}, status $st unchanged)" ;;
    esac
    do_bind "$sid" "$key" claude "$plan" 0
    echo "$key"
    ;;

  # A second plan for work already ticketed. The first attempt was wrong, or it
  # came back from review needing a different approach - that is the same piece
  # of work, so it is the same ticket. A second ticket would split one story across
  # two rows and leave the first sitting in_review for good.
  # Back to todo, because a new plan means nothing has been implemented yet.
  # stdin: the new ticket body, same shape as `open`.
  replan)
    state_dir
    sid="${2:-}"; plan=""; key=""; agent=claude; intro=""; title=""
    shift 2 2>/dev/null || shift $#
    while [ $# -gt 0 ]; do
      case "$1" in
        --plan)  plan="${2:-}"; shift 2 ;;
        --key)   key="${2:-}";  shift 2 ;;
        --agent) agent="${2:-}"; shift 2 ;;
        --intro) intro="${2:-}"; shift 2 ;;
        --title) title="${2:-}"; shift 2 ;;
        *) logf "replan: ignoring unknown arg $1"; shift ;;
      esac
    done
    if [ -z "$sid" ] || [ -z "$plan" ]; then
      logf "replan needs <session_id> --plan <path>"; exit 0
    fi
    # An explicit --key wins: the caller was told which ticket by a human, and a
    # branch lookup that disagrees is the lookup being wrong, not the human.
    if [ -z "$key" ]; then
      key=$(ticket_for_branch | cut -f1)
      if [ -z "$key" ]; then
        logf "replan: no live ticket for this branch -- open a new one instead"
        printf 'tracking: no live ticket to replan -- opening a new one\n' >&2
        exit 0
      fi
    fi
    st=$(tk_issue_get_status "$key")
    case "$st" in
      done|cancelled)
        logf "replan: $key is $st -- that work shipped, open a new ticket"
        printf 'tracking: %s is %s, not replanning it\n' "$key" "$st" >&2
        exit 0 ;;
    esac
    body=""
    [ -t 0 ] || body=$(cat 2>/dev/null | redact | head -c 8000 || true)
    was=$(plan_current "$key")
    # Superseded, not deleted. The old arm replaced the whole description with
    # the new plan, so the abandoned one survived only as a filename in a
    # comment - which is how FIRE-20 lost its first plan.
    plan_push "$key" "$plan" superseded "$body" \
      || { logf "replan: no ledger row for $key"; exit 0; }
    desc=$(render_body "$sid" "$agent" "$intro" "$(plan_entries "$key")")
    if [ -n "$desc" ]; then
      printf '%s' "$desc" | tk_issue_describe "$key" \
        || logf "replan: description update failed on $key"
    fi
    if [ -n "$title" ]; then
      safe=$(printf '%s' "$title" | redact | head -c 200)
      tk_issue_title "$key" "$safe" \
        && logf "$key retitled: $safe" \
        || logf "retitle failed on $key"
    fi
    printf 'Replanned from `%s` - superseded by `%s`. Back to `todo`; both remain in the description above.\n' \
      "${was:-<none>}" "$plan" | redact | tk_issue_comment "$key" \
      || logf "replan: comment failed on $key"
    set_status "$key" todo \
      && logf "$key -> todo (replan, ${plan##*/}, was ${was:-<none>}, from $st)"
    do_bind "$sid" "$key" claude "$plan" 0
    echo "$key"
    ;;

  progress|review|blocked)
    state_dir
    case "$1" in
      progress) want=in_progress ;;
      review)   want=in_review ;;
      blocked)  want=blocked ;;
    esac
    move_plan_ticket "$want" "${2:-}"
    ;;

  open)
    state_dir
    sid="${2:-}"; title="${3:-}"; scope=""; priority=""; agent=claude; plan=""; intro=""
    shift 3 2>/dev/null || shift $#
    while [ $# -gt 0 ]; do
      case "$1" in
        --scope)  scope="$scope ${2:-}"; shift 2 ;;
        --plan)   plan="${2:-}"; shift 2 ;;
        --priority) priority="${2:-}"; shift 2 ;;
        --agent)    agent="${2:-}"; shift 2 ;;
        --intro)    intro="${2:-}"; shift 2 ;;
        *) logf "open: ignoring unknown arg $1"; shift ;;
      esac
    done
    if [ -z "$sid" ] || [ -z "$title" ]; then logf "open needs <session_id> <title>"; exit 0; fi
    # One branch, one ticket. The rule used to live in a SKILL.md, which held
    # exactly as long as the caller read the right document - and on 2026-08-28
    # one did not, producing a second row on a branch that already had one.
    # Redirect rather than refuse: a refusal hands the decision back to whoever
    # already skipped one, and a caller that cannot create a ticket may cut a
    # new branch instead. There is deliberately no --force-new.
    # Base branches are exempt. `dev` accumulates unrelated tickets by design -
    # /iso-plan opens on it and /iso-write rebranches afterwards - so a gate that
    # fired there would fold every plan written back-to-back into one ticket.
    # The invariant this enforces is about feature branches, which is where a
    # duplicate actually splits one story in two.
    cur_br=$(iso_current_branch)
    held=""; held_st=""
    if iso_is_protected "$cur_br"; then
      logf "open: $cur_br is a base branch, no branch gate applied"
    else
      found=$(ticket_for_branch)
      IFS=$'\t' read -r held held_st <<< "$found"
    fi
    # No plan to add: the by-hand form. The branch's ticket is still the answer,
    # reopened when it had landed. addplan cannot take this - it needs a plan -
    # and redirecting there did nothing at all and dropped the body, which is
    # kept as a comment because there is no plan section to put it in.
    if [ -n "$held" ] && [ -z "$plan" ]; then
      logf "open: $held already carries $cur_br (no plan given; title not applied: $title)"
      printf 'tracking: this branch is already tracked by %s -- using it (title left alone)\n' "$held" >&2
      body=""
      [ -t 0 ] || body=$(cat 2>/dev/null | redact | head -c 4000 || true)
      if [ -n "$body" ]; then
        printf '%s' "$body" | tk_issue_comment "$held" || logf "open: comment failed on $held"
      fi
      if [ "$held_st" = "done" ]; then
        set_status "$held" in_progress && logf "$held -> in_progress (open, no plan, was done)"
      fi
      do_bind "$sid" "$held" claude "" 0
      echo "$held"
      exit 0
    fi
    if [ -n "$held" ]; then
      # The title is deliberately NOT forwarded. It was written for a ticket
      # that is not going to exist, and applying it would rename the existing
      # ticket to describe only its newest plan - the drift this design removes.
      # Broadening a title is an explicit `addplan --title`, never a side effect.
      logf "open: redirect to addplan on $held (branch already tracked; title not applied: $title)"
      printf 'tracking: this branch is already tracked by %s -- adding the plan there (title left alone)\n' "$held" >&2
      # An args array, not word-splitting: an intro contains spaces and
      # ${intro:+--intro "$intro"} would shatter it into separate arguments.
      redirect=(addplan "$sid" --key "$held" --plan "$plan" --agent "$agent")
      [ -n "$intro" ] && redirect+=(--intro "$intro")
      # exec, so stdin is inherited unread and the piped body reaches addplan
      # intact. Nothing above this point may consume stdin.
      exec "$0" "${redirect[@]}"
    fi
    [ -z "$priority" ] && priority="medium"
    if ! printf '%s' " $PRIORITIES " | grep -q " $priority "; then
      logf "open: unknown priority '$priority', using medium (valid: $PRIORITIES)"
      priority="medium"
    fi

    # --scope may repeat and may carry a comma list: --scope fe,be --scope ci
    valid_scopes=""
    for sc in $(printf '%s' "$scope" | tr ',' ' '); do
      if printf '%s' " $SCOPES " | grep -q " $sc "; then
        case " $valid_scopes " in *" $sc "*) ;; *) valid_scopes="$valid_scopes $sc" ;; esac
      else
        logf "open: unknown scope '$sc', dropping it (valid: $SCOPES)"
      fi
    done

    proj=$(project_for "$PWD")
    pid=$(project_id_for "$proj") || { printf 'tracking: no board project for %s\n' "$proj" >&2; exit 0; }
    safe=$(printf '%s' "$title" | redact | head -c 200)

    # Description arrives on stdin: multi-line, no arg-quoting, and it still
    # goes through redact because it is the same trust boundary as a comment.
    #
    # --intro is a forwarding hook for the redirect above, not a second way to
    # write this body: `open` has no plan sections to sit above, so there is
    # nothing for an intro to introduce. Logged rather than dropped in silence,
    # because the same command line keeps the prose when the branch already
    # holds a ticket -- so a caller who reaches this arm has lost bytes it saw
    # survive the last time, and the log is the only place that can say so.
    [ -n "$intro" ] && logf "open: --intro ignored on a fresh ticket, put the prose on stdin"
    desc=$(ticket_body "$sid" "$agent" "$plan")

    # --status todo, not in_progress: do_bind does the promotion, and that is
    # the path that passes --no-start.
    # Assignee is the authenticated human, so this cannot enqueue an agent run;
    # the status promotion in do_bind passes --no-start for the same reason.
    who=$(current_user_name)
    key=$(printf '%s' "$desc" | tk_issue_create "$pid" todo "$safe" "$priority" "$who")
    if [ -z "$key" ]; then
      # Read before logf: the adapter sends the CLI's stderr to $LOG, so its last
      # line is the explanation (a rejected duplicate, a bad status) until logf
      # buries it under ours. The board answered, so this is not the session.
      why=$(tail -1 "$LOG" 2>/dev/null | cut -c1-200)
      logf "open failed for: $safe"
      printf 'tracking: could not open the ticket - %s\n' "${why:-no reason given}" >&2
      exit 0
    fi
    logf "open $key: $safe (project $proj, branch $(iso_current_branch), plan ${plan:-<none>})"

    # Scope label, best-effort: a missing label is cosmetic, not a reason to
    # leave the row unbound. The repo is already the project, so labelling by
    # repo would just restate it.
    for sc in $valid_scopes; do
      lid=$(label_id_for "$sc") && [ -n "$lid" ] \
        && { tk_issue_label "$key" "$lid" \
             || logf "label add $key $sc failed"; }
    done

    do_bind "$sid" "$key" claude "$plan" 0
    echo "$key"
    ;;

  done)
    state_dir
    sid="${2:-}"; key="${3:-}"
    [ -z "$key" ] && key=$(bound_issue "$sid")
    if [ -z "$key" ]; then logf "done: nothing bound"; exit 0; fi
    set_status "$key" "done" && logf "done $key (override)"
    echo "$key"
    ;;

  reconcile)
    state_dir
    repo_dir="$PWD"
    here=$(project_for "$repo_dir")
    ib=$(integration_branch "$repo_dir")
    if [ -z "$ib" ]; then logf "reconcile: no integration branch, skipping"; exit 0; fi

    # Nothing open means nothing to reconcile; a landed row is not open work.
    # Read before gh, because an empty ledger is the common case on session
    # start and gh costs ~0.5s.
    rows=$(jq -r 'to_entries[]
      | select((.value.landed // false) | not)
      | [.key, (.value.branch // ""), (.value.opened_by // "iso"),
         (.value.since // "-"), (.value.repo // "")] | @tsv' "$LEDGER" 2>/dev/null)
    [ -n "$rows" ] || exit 0

    # gh is the authoritative merge signal. This repo rebases onto dev before
    # merging, so ancestry alone cannot tell a rebase-merged branch from an
    # abandoned one. Without gh, cancellation is skipped for the whole run.
    prs=$(cd "$repo_dir" && gh pr list --state all --limit 200 \
            --json headRefName,state,mergedAt 2>/dev/null)
    gh_ok=0; [ -n "$prs" ] && gh_ok=1
    [ "$gh_ok" -eq 0 ] && logf "reconcile: gh unavailable - no cancellation this run"

    # One jq for the whole PR list, one for the whole ledger. Both used to be
    # re-parsed per row - the 200-record PR blob twice and the ledger four
    # times - which put ~7 jq processes per open ticket on every session start.
    # Now the loop forks nothing to read a field.
    pr_map=$(printf '%s' "$prs" | jq -r \
      '.[]? | [.headRefName, .state, (.mergedAt // "-")] | @tsv' 2>/dev/null)

    while IFS=$'\t' read -r key br who since rrepo; do
      [ -n "$key" ] || continue
      { [ -z "$br" ] || [ "$br" = "$ib" ]; } && continue

      # Only the checkout a row was opened in can say anything true about its
      # branch. Anywhere else that branch is simply absent, which the rules
      # below read as "gone" and cancel - a live ticket in another repo killed
      # by a session start over here. The .repo field was written on every row
      # from the start and read by nothing until now.
      { [ -n "$rrepo" ] && [ "$rrepo" != "$here" ]; } && continue

      pr_state=""; pr_merged="-"
      while IFS=$'\t' read -r p_br p_state p_merged; do
        [ "$p_br" = "$br" ] && { pr_state="$p_state"; pr_merged="$p_merged"; break; }
      done <<< "$pr_map"

      # No `PR` property is written here. The tracker links pull requests to the
      # ticket itself and has its own verb for listing them, so a property
      # holding the same URL was a second copy of that link, going stale on its
      # own the moment the PR moved.

      # `proof` is when the evidence for "merged" came to be: the PR's merge
      # time, or on the ancestry path the time the branch reached the base.
      merged=0; proof="-"
      [ "$pr_state" = "MERGED" ] && { merged=1; proof="$pr_merged"; }
      # Ancestry alone is not shipping. A branch with no commits of its own is
      # an ancestor of the base for a reason that has nothing to do with having
      # landed, so `--is-ancestor` is true and the row would close having
      # shipped nothing. A merged PR is checked above and stays authoritative.
      #
      # Comparing the two tips used to be that guard, and it only caught the branch
      # cut moments ago. Let the base move on and the tips differ, so a branch
      # that never carried a commit sailed through: FIRE-19 closed three weeks
      # early that way, its work still uncommitted, while dev advanced beneath
      # it. `on_base_line` asks the question the tips cannot.
      # Resolved once and reused by the branch-gone check below, which asked git
      # the same question about the same ref a second time.
      br_sha=$(git -C "$repo_dir" rev-parse --verify --quiet "$br" 2>/dev/null)
      if [ "$merged" -eq 0 ] && [ -n "$br_sha" ] && ! on_base_line "$repo_dir" "$br_sha" "$ib"; then
        git -C "$repo_dir" merge-base --is-ancestor "$br" "$ib" 2>/dev/null && merged=1
        # Only when the local base has not already answered yes. Written as an
        # `if`, not `[ ] || git ... && merged=1`: that chain parses as
        # `(A || B) && C` and is a puzzle to read for one saved fork.
        if [ "$merged" -eq 0 ]; then
          git -C "$repo_dir" merge-base --is-ancestor "$br" "origin/$ib" 2>/dev/null && merged=1
        fi
        if [ "$merged" -eq 1 ]; then
          # When the branch LANDED, not when its tip was committed: the oldest
          # commit on the base's own line that holds the tip is the merge that
          # brought it in. A ticket bound after its last commit closes on that.
          at=$(git -C "$repo_dir" rev-list --first-parent --ancestry-path "$br_sha..$ib" 2>/dev/null | tail -1)
          [ -n "$at" ] || at=$(git -C "$repo_dir" rev-list --first-parent --ancestry-path "$br_sha..origin/$ib" 2>/dev/null | tail -1)
          proof=$(TZ=UTC git -C "$repo_dir" log -1 \
            --date=format-local:%Y-%m-%dT%H:%M:%SZ --format=%cd "${at:-$br_sha}" 2>/dev/null)
        fi
      fi

      # A branch name outlives its landing. A ticket opened on a branch that
      # already merged once would close at the next session start on that old
      # merge, with its own work still uncommitted: FIRE-31 closed 100 minutes
      # after it opened, on PR #85, so its PR carried no ticket and it got no
      # retro. Proof older than the moment this ticket took the branch is some
      # earlier landing's, whichever path found it. Both stamps are UTC `...Z`,
      # so they compare as text. A row written before `since` existed keeps the
      # old behaviour.
      # shellcheck disable=SC2071  # two timestamps compared as text, on purpose
      if [ "$merged" -eq 1 ] && [ "$since" != "-" ] && [ -n "$proof" ] && [ "$proof" != "-" ] \
         && [[ "$proof" < "$since" ]]; then
        logf "reconcile $key: $br merged $proof, before this ticket took the branch ($since) - left open"
        continue
      fi

      if [ "$merged" -eq 1 ]; then
        set_status "$key" "done" && logf "reconcile $key -> done (branch $br merged)"
        continue
      fi

      # Branch gone is the sole cancellation condition. "Nothing shipped" is the
      # done rule above, already evaluated - restating it here would be a second
      # copy that drifts out of sync with the rule it copies.
      if [ -z "$br_sha" ] \
         && ! git -C "$repo_dir" rev-parse --verify --quiet "origin/$br" >/dev/null 2>&1; then
        if [ "$gh_ok" -eq 1 ] && [ "$who" = "claude" ]; then
          set_status "$key" cancelled && logf "reconcile $key -> cancelled (branch $br gone)"
        else
          logf "reconcile $key: branch $br gone, not cancelling (opened_by=$who gh_ok=$gh_ok)"
        fi
      fi
    done <<< "$rows"
    ;;
  # A skill reporting to a human wants that report on the ticket too, so it
  # survives the terminal. Body on stdin rather than in argv: a summary is
  # multi-line, and argv is the one place a newline gets mangled.
  #
  # Through redact for the same reason retro is: this crosses from the machine
  # to a board other people read, and a phase transcript can quote anything the
  # working tree contains.
  #
  # Says something and closes nothing. retro, three arms up, is the same shape
  # plus a status transition — that is deliberately not here.
  comment)
    state_dir
    key="${2:-}"
    [ -n "$key" ] || { logf "comment needs <key>"; exit 0; }
    body=""
    [ -t 0 ] || body=$(cat 2>/dev/null | redact | head -c 4000 || true)
    [ -n "$body" ] || { logf "comment: empty body for $key"; exit 0; }
    printf '%s' "$body" | tk_issue_comment "$key" \
      || logf "comment failed on $key"
    ;;

  # A plan that exists with no ticket: opens one at todo (in_review when the plan
  # is already stamped implemented), on the integration branch like /iso-plan
  # does, so /iso-write's rebranch moves it. Idempotent on the plan path.
  # Body on stdin; without one, the plan's own **Goal:** line.
  adopt-plan)
    state_dir
    plan="${2:-}"; shift 2 2>/dev/null || shift $#
    title=""; scope=""; priority=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --title)    title="${2:-}"; shift 2 ;;
        --scope)    scope="$scope ${2:-}"; shift 2 ;;
        --priority) priority="${2:-}"; shift 2 ;;
        *) logf "adopt-plan: ignoring unknown arg $1"; shift ;;
      esac
    done
    scope=$(printf '%s' "$scope" | tr ',' ' ')
    [ -f "$plan" ] || { printf 'tracking: adopt-plan: no such plan %s\n' "$plan" >&2; exit 0; }
    held=$(ticket_for "$plan" 2>/dev/null)
    if [ -n "$held" ]; then echo "$held"; exit 0; fi
    ib=$(integration_branch "$PWD"); [ -n "$ib" ] || ib=dev
    # One branch, one ticket, as in `open`: on a feature branch that already has
    # a ticket the plan joins it, queued, and no ticket is made. Only a base
    # branch (where /iso-plan runs) mints one per plan.
    cur_br=$(iso_current_branch)
    if ! iso_is_protected "$cur_br"; then
      onb=$(ticket_for_branch | cut -f1)
      if [ -n "$onb" ]; then
        body=""; [ -t 0 ] || body=$(cat 2>/dev/null | redact | head -c 8000)
        [ -n "$body" ] || body=$(sed -n 's/^\*\*Goal:\*\* //p' "$plan" | head -1 | redact)
        qs=queued; plan_is_implemented "$plan" && qs="done"
        queue_plan "$onb" "$plan" "$qs" "$body" \
          || { printf 'tracking: adopt-plan: could not queue %s on %s\n' "$plan" "$onb" >&2; exit 0; }
        logf "adopt-plan $onb: $plan queued on branch $cur_br"
        echo "$onb"; exit 0
      fi
    fi
    if [ -z "$title" ]; then
      title=$(sed -n 's/^# //p' "$plan" | head -1 | sed -E 's/ Implementation Plan$//')
      [ -n "$title" ] || title=$(plan_label "$plan")
    fi
    body=""; [ -t 0 ] || body=$(cat 2>/dev/null | redact | head -c 8000)
    [ -n "$body" ] || body=$(sed -n 's/^\*\*Goal:\*\* //p' "$plan" | head -1 | redact)
    full=$(printf '%s\n\n---\n\n**Then implement the plan:**\n\n```\n/iso-write %s\n```' "$body" "$plan")
    st=todo; plan_is_implemented "$plan" && st=in_review
    # todo first and the status moved after, the way every other path does it, so
    # the --no-start write is the only one that ever sets a status past todo.
    key=$(printf '%s' "$full" | create_tracked todo "$title" "$priority" "$scope" "$ib") \
      || { printf 'tracking: adopt-plan: could not open a ticket for %s\n' "$plan" >&2; exit 0; }
    ledger_put "$key" "$(jq -nc --arg r "$(project_for "$PWD")" --arg b "$ib" --arg p "$plan" --arg t "$(utc_now)" \
      '{repo:$r,branch:$b,project:$r,opened_by:"claude",plan:[{path:$p,state:"current",body:""}],since:$t}')"
    [ "$st" = todo ] || set_status "$key" "$st"
    logf "adopt-plan $key: $plan ($st)"
    echo "$key"
    ;;

  # A merged PR that has no ticket: opens one already done, from the PR itself,
  # with the PR linked. Idempotent on the branch. --plan attaches a plan path
  # (repeatable) so the plan file is not reported as untracked afterwards.
  adopt-pr)
    state_dir
    n="${2:-}"; shift 2 2>/dev/null || shift $#
    title=""; scope=""; priority=""; plans=""; forcenew=0
    while [ $# -gt 0 ]; do
      case "$1" in
        --title)    title="${2:-}"; shift 2 ;;
        --scope)    scope="$scope ${2:-}"; shift 2 ;;
        --priority) priority="${2:-}"; shift 2 ;;
        --plan)     plans="$plans ${2:-}"; shift 2 ;;
        --new)      forcenew=1; shift ;;
        *) logf "adopt-pr: ignoring unknown arg $1"; shift ;;
      esac
    done
    scope=$(printf '%s' "$scope" | tr ',' ' ')
    [ -n "$n" ] || { logf "adopt-pr needs <pr-number>"; exit 0; }
    pj=$(gh pr view "$n" --json number,title,headRefName,mergedAt,state,url,body 2>/dev/null)
    [ -n "$pj" ] || { printf 'tracking: adopt-pr: could not read PR #%s\n' "$n" >&2; exit 0; }
    [ "$(printf '%s' "$pj" | jq -r '.state' 2>/dev/null)" = "MERGED" ] \
      || { printf 'tracking: adopt-pr: PR #%s is not merged -- an open PR belongs to /iso-push\n' "$n" >&2; exit 0; }
    br=$(printf '%s' "$pj" | jq -r '.headRefName'); url=$(printf '%s' "$pj" | jq -r '.url')
    merged=$(printf '%s' "$pj" | jq -r '.mergedAt')
    held=$(jq -r --arg b "$br" 'to_entries[] | select(.value.branch == $b) | .key' "$LEDGER" 2>/dev/null | head -1)
    if [ -n "$held" ]; then
      tk_issue_prs "$held" | grep -q "^$n	" || tk_issue_pr_link "$held" "$url" || true
      echo "$held"; exit 0
    fi
    # A PR that executed the plan of an open ticket IS that ticket's work, moved
    # to another branch. A second ticket would strand the first for good.
    carrier=""
    [ "$forcenew" -eq 1 ] || carrier=$(gh pr diff "$n" 2>/dev/null | executed_plans | carrier_ticket)
    if [ -n "$carrier" ]; then
      move_branch "$carrier" "$br" "$merged"
      tk_issue_pr_link "$carrier" "$url" || logf "adopt-pr: link of #$n to $carrier not made"
      printf '%s\n' "🏁 **Landed** · PR [#$n]($url)" \
        "This ticket's plan shipped from \`$br\`." \
        | redact | tk_issue_comment "$carrier" || logf "adopt-pr: comment failed on $carrier"
      # Done only when no plan on the ticket is still unfinished.
      open_plans=""
      while IFS= read -r pp; do
        [ -n "$pp" ] && [ -f "$pp" ] && ! plan_is_implemented "$pp" && open_plans="$open_plans $pp"
      done < <(plan_entries "$carrier" | jq -r '.[] | select(.state == "current" or .state == "queued") | .path')
      if [ -z "$open_plans" ]; then
        set_status "$carrier" "done"
        printf 'tracking: PR #%s carries the plan of %s -- same work, no new ticket; %s is done\n' "$n" "$carrier" "$carrier" >&2
      else
        printf 'tracking: PR #%s carries the plan of %s -- same work, no new ticket; left open for:%s\n' "$n" "$carrier" "$open_plans" >&2
      fi
      logf "adopt-pr $carrier: #$n $br carries its plan"
      echo "$carrier"; exit 0
    fi
    [ -n "$title" ] || title=$(title_from_pr "$(printf '%s' "$pj" | jq -r '.title')")
    body=""; [ -t 0 ] || body=$(cat 2>/dev/null | redact | head -c 8000)
    [ -n "$body" ] || body=$(pr_summary "$(printf '%s' "$pj" | jq -r '.body // ""')" | redact)
    [ -n "$body" ] || body="$title"
    key=$(printf '%s' "$body" | create_tracked "done" "$title" "$priority" "$scope" "$br") \
      || { printf 'tracking: adopt-pr: could not open a ticket for PR #%s\n' "$n" >&2; exit 0; }
    printf '%s\n' "🏁 **Landed** · PR [#$n]($url)" \
      "Ticket opened after the merge, from the PR, to keep the board complete." \
      | redact | tk_issue_comment "$key" || logf "adopt-pr: comment failed on $key"
    pe='[]'
    for pp in $plans; do pe=$(printf '%s' "$pe" | jq -c --arg p "$pp" '. + [{path:$p,state:"done",body:""}]'); done
    ledger_put "$key" "$(jq -nc --arg r "$(project_for "$PWD")" --arg b "$br" --arg t "$merged" --argjson p "$pe" \
      '{repo:$r,branch:$b,project:$r,opened_by:"claude",plan:$p,since:$t,landed:true}')"
    tk_issue_pr_link "$key" "$url" || logf "adopt-pr: link of #$n to $key not made"
    logf "adopt-pr $key: #$n $br"
    echo "$key"
    ;;

  # Put plan files on a ticket that already exists, as finished entries, with no
  # status change and no comment: the work shipped under that ticket and only the
  # ledger did not know which plans it covered.
  attach)
    state_dir
    key="${2:-}"; shift 2 2>/dev/null || shift $#
    [ -n "$key" ] && [ -n "$(ledger_get "$key")" ] \
      || { printf 'tracking: attach: no ledger row for %s\n' "${key:-<none>}" >&2; exit 0; }
    for pp in "$@"; do
      ledger_put "$key" "$(ledger_get "$key" | jq -c --arg p "$pp" '
        .plan = ((.plan // []) | if type == "array" then . else [] end
                 | map(select(.path != $p)) + [{path:$p,state:"done",body:""}])')"
      logf "attach $key: $pp"
    done
    echo "$key"
    ;;

  # Read-only report of work the board does not know about, silent when there is
  # none. --fix also repairs what is safe to repair without a human: links PRs the
  # webhook missed, drops ledger rows whose ticket was deleted from the board, and
  # moves a ticket to in_review when its plan says implemented. Everything that
  # needs a sentence written (a plan or PR with no ticket) is named with the exact
  # command that closes it, never guessed at.
  audit)
    state_dir
    fix=0; [ "${2:-}" = "--fix" ] && fix=1
    repo_dir="$PWD"; here=$(project_for "$repo_dir")
    cutoff=$(audit_cutoff)
    lines=""
    add() { lines="$lines$1
"; }

    # 1. Rows whose ticket the board no longer has.
    while IFS=$'\t' read -r key rrepo; do
      [ -n "$key" ] || continue
      { [ -n "$rrepo" ] && [ "$rrepo" != "$here" ]; } && continue
      st=$(tk_issue_get_status "$key")
      [ -n "$st" ] && continue
      if [ "$fix" -eq 1 ]; then ledger_del "$key"; add "ghost  $key is gone from the board -- row dropped"
      else add "ghost  $key is gone from the board -- run: tracking.sh audit --fix"; fi
    done < <(jq -r 'to_entries[] | select((.value.landed // false) | not) | [.key, (.value.repo // "")] | @tsv' "$LEDGER" 2>/dev/null)

    # 2. Plans nobody ticketed.
    pdir=$(iso_config_get paths.plans)
    for f in "$pdir"/*.md; do
      [ -f "$f" ] || continue
      d=${f##*/}; d=${d:0:10}
      case "$d" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;; *) continue ;; esac
      # shellcheck disable=SC2071
      [[ "$d" < "$cutoff" ]] && continue
      ticket_for "$f" >/dev/null 2>&1 && continue
      if plan_is_implemented "$f"; then
        add "plan   $f is implemented but on no ticket -- run: tracking.sh attach <KEY> \"$f\"  (the ticket that shipped it), or adopt-pr <n> --plan \"$f\" if no ticket did"
      else
        add "plan   $f has no ticket -- run: tracking.sh adopt-plan \"$f\""
      fi
    done

    # 3. Merged PRs nobody ticketed, and 4. linked-PR health. One gh call.
    prs=$(cd "$repo_dir" && gh pr list --state merged --limit 40 \
            --json number,title,headRefName,mergedAt,url 2>/dev/null)
    seen=0
    while IFS=$'\t' read -r num ptitle pbr pmerged purl; do
      [ -n "$num" ] || continue
      # shellcheck disable=SC2071
      [[ "${pmerged:0:10}" < "$cutoff" ]] && continue
      iso_is_protected "$pbr" && continue
      case "$pbr" in release/*) continue ;; esac
      case "$ptitle" in "chore(cascade)"*|"chore(release)"*) continue ;; esac
      printf '%s' "$ptitle" | grep -qE "(^|[^A-Za-z0-9])$KEY_RE( |:|\$)" && continue
      owner=$(jq -r --arg b "$pbr" 'to_entries[] | select(.value.branch == $b) | .key' "$LEDGER" 2>/dev/null | head -1)
      if [ -z "$owner" ]; then
        add "pr     #$num $pbr merged ${pmerged:0:10} has no ticket -- run: tracking.sh adopt-pr $num"
        continue
      fi
      seen=$((seen+1)); [ "$seen" -gt 10 ] && continue
      tk_issue_prs "$owner" | grep -q "^$num	" && continue
      if [ "$fix" -eq 1 ]; then
        tk_issue_pr_link "$owner" "$purl"; rc=$?
        case "$rc" in
          0) add "link   $owner <- #$num linked" ;;
          2) add "webhook  $owner cannot link #$num: the board has not synced it, so GitHub is not delivering events -- see iso-issue-tracking, 'A ticket with no Pull requests block'" ;;
          *) add "link   $owner <- #$num could not be linked (see $LOG)" ;;
        esac
      else
        add "link   $owner has no link to merged PR #$num -- run: tracking.sh audit --fix"
      fi
    done < <(printf '%s' "$prs" | jq -r '.[]? | [.number, .title, .headRefName, .mergedAt, .url] | @tsv' 2>/dev/null)

    # 5. A ticket still todo or in_progress whose plan says implemented.
    while IFS=$'\t' read -r key rrepo; do
      [ -n "$key" ] || continue
      { [ -n "$rrepo" ] && [ "$rrepo" != "$here" ]; } && continue
      cp=$(plan_current "$key"); [ -n "$cp" ] && [ -f "$cp" ] && plan_is_implemented "$cp" || continue
      st=$(tk_issue_get_status "$key")
      case "$st" in todo|in_progress|backlog) ;; *) continue ;; esac
      if [ "$fix" -eq 1 ]; then set_status "$key" in_review && add "status $key was $st but its plan is implemented -- moved to in_review"
      else add "status $key is $st but its plan is implemented -- run: tracking.sh review \"$cp\""; fi
    done < <(jq -r 'to_entries[] | select((.value.landed // false) | not) | [.key, (.value.repo // "")] | @tsv' "$LEDGER" 2>/dev/null)

    if [ "$fix" -eq 1 ]; then
      while IFS= read -r l; do [ -n "$l" ] && add "$l"; done < <(sync_branch)
    fi

    # 6. A ticket that can no longer close by itself: in_review, its branch
    # merged and holding nothing more. reconcile leaves it open when the merge
    # is older than the reopening, and said so only in the log - FIRE-38 sat
    # like that for five days. Reported, never closed: finished work that is
    # still uncommitted looks the same, and only the session can tell.
    ib=$(integration_branch "$repo_dir"); [ -n "$ib" ] || ib=dev
    h="${ISO_TRACKER_STUCK_HOURS:-24}"
    stale=$(date -u -v-"${h}"H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "-$h hours" +%Y-%m-%dT%H:%M:%SZ)
    while IFS=$'\t' read -r key rrepo br since; do
      [ -n "$key" ] || continue
      { [ "$rrepo" != "-" ] && [ "$rrepo" != "$here" ]; } && continue
      { [ "$br" = "-" ] || iso_is_protected "$br"; } && continue
      # shellcheck disable=SC2071
      { [ "$since" != "-" ] && [[ "$since" > "$stale" ]]; } && continue
      num=$(printf '%s' "$prs" | jq -r --arg b "$br" '[.[]? | select(.headRefName == $b) | .number] | max // empty' 2>/dev/null)
      [ -n "$num" ] || continue
      branch_spent "$br" "$ib" || continue
      { [ "$(iso_current_branch)" = "$br" ] && [ -n "$(git status --porcelain 2>/dev/null)" ]; } && continue
      [ "$(tk_issue_get_status "$key")" = "in_review" ] || continue
      add "stuck  $key is in_review but all of $br is merged (#$num), so nothing will close it -- if none of its work is uncommitted, run: tracking.sh done '' $key ; if the work moved, run: tracking.sh rebranch $br <new-branch>"
    done < <(jq -r 'to_entries[] | select((.value.landed // false) | not) | [.key, (.value.repo // "-"), (.value.branch // "-"), (.value.since // "-")] | @tsv' "$LEDGER" 2>/dev/null)

    if [ -n "$lines" ]; then
      printf 'tracking: the board is off from the work. Each line names the command that closes it; run them, they only add to the board or repair it.\n%s' "$lines"
      logf "audit: $(printf '%s' "$lines" | grep -c .) item(s)"
    fi
    ;;

  # The ticket moves to the branch its plan is being worked on. iso-push runs it
  # before looking the branch's ticket up; sync runs it after every commit.
  follow)
    state_dir
    follow_ticket
    ;;

  # The ticket of this branch, brought in line with its plan files. iso-commit
  # runs it after every commit.
  sync)
    state_dir
    sync_branch
    ;;

  *) logf "unknown subcommand: ${1:-<none>}" ;;
esac

exit 0   # unconditional: a hook must never interfere with typing
