#!/usr/bin/env bash
# Self-check for tracking.sh. Run: bash tracking.test.sh
# ponytail: asserts only on logic that could silently do harm — a redaction
# leak, a misresolved branch, a status write that starts an agent. No framework.
set -uo pipefail

SH="$(cd "$(dirname "$0")" && pwd)/tracking.sh"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
check() { [ "$2" = "$3" ] && ok "$1" || { bad "$1"; printf '       want=%q got=%q\n' "$3" "$2"; }; }
contains() { case "$2" in *"$1"*) return 0;; *) return 1;; esac; }

export ISO_TRACKER_STATE_DIR; ISO_TRACKER_STATE_DIR=$(mktemp -d)
# shellcheck source=/dev/null
. "$SH" >/dev/null 2>&1 || true
type redact >/dev/null 2>&1 || { echo "FATAL: sourcing did not define redact"; exit 1; }

echo "redact"
for secret in \
  "mul_d1df3554902c5cb1e167e3075e4d7d23740db963" \
  "sk-ant-api03-AAAAAAAAAAAAAAAAAAAA" \
  "ghp_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
  "AKIAIOSFODNN7EXAMPLE" \
  "AGE-SECRET-KEY-1QQPQZRHFVEXAMPLEEXAMPLEEXAMPLE" \
  "deadbeefdeadbeefdeadbeefdeadbeef" ; do
  out=$(printf 'x %s y' "$secret" | redact)
  if contains "$secret" "$out"; then bad "leaks $secret"; else ok "redacts ${secret:0:14}"; fi
done
check "keeps ordinary text" "$(printf 'fix auth bug' | redact)" "fix auth bug"
check "redacts inline in a sentence" \
  "$(printf 'token is mul_aaaaaaaaaaaaaaaaaaaa ok' | redact)" "token is [redacted] ok"

echo "project_for"
tmp=$(mktemp -d)
check "no remote -> scratch" "$( cd "$tmp" && git init -q -b main . && project_for "$tmp" )" "scratch"
( cd "$tmp" && git remote add origin https://github.com/IsaiaScope/ai-agent.git )
check "https remote -> basename"  "$(project_for "$tmp")" "ai-agent"
( cd "$tmp" && git remote set-url origin git@github.com:IsaiaScope/ai-agent.git )
check "ssh remote -> basename"    "$(project_for "$tmp")" "ai-agent"
check "outside any repo -> scratch" "$(project_for /)" "scratch"

echo "integration_branch"
r=$(mktemp -d)
# -b main on purpose: this repo's init.defaultBranch is dev, which would seed
# the fixture with the very branch the first assertion says is absent.
( cd "$r" && git init -q -b main . && git commit -q --allow-empty -m x )
check "no dev/develop -> not dev" "$(integration_branch "$r" | grep -c '^dev$')" "0"
( cd "$r" && git branch dev )
check "dev wins"     "$(integration_branch "$r")" "dev"
( cd "$r" && git branch -D dev >/dev/null 2>&1; git branch develop )
check "develop next" "$(integration_branch "$r")" "develop"

echo "iso_current_branch"
# A detached head has no branch. `rev-parse --abbrev-ref HEAD` answers with the
# literal string "HEAD", which four call sites used to bind and resolve tickets
# by -- so this asserts the empty answer, not a pretty one.
cb=$(mktemp -d)
( cd "$cb" && git init -q -b main . && git commit -q --allow-empty -m x ) >/dev/null 2>&1
check "on a branch"   "$( cd "$cb" && iso_current_branch )" "main"
( cd "$cb" && git checkout -q --detach HEAD ) >/dev/null 2>&1
check "detached is empty" "$( cd "$cb" && iso_current_branch )" ""
check "and resolves no ticket" "$( cd "$cb" && ticket_for_branch >/dev/null 2>&1; echo $? )" "1"
rm -rf "$cb"

echo "ledger"
ledger_put WOR-1 '{"repo":"scratch","branch":"b","project":"p","opened_by":"claude"}'
check "put then get"          "$(ledger_get WOR-1 | jq -r .branch)" "b"
check "opened_by round-trips" "$(ledger_get WOR-1 | jq -r .opened_by)" "claude"
ledger_put WOR-2 '{"repo":"scratch","branch":"c","project":"p","opened_by":"iso"}'
# shellcheck disable=SC2154  # assigned in tracking.sh, sourced at the top
check "two rows"              "$(jq -r 'keys|length' "$LEDGER")" "2"
ledger_del WOR-1
check "del removes one"       "$(jq -r 'keys|length' "$LEDGER")" "1"
check "del leaves other"      "$(ledger_get WOR-2 | jq -r .branch)" "c"
check "get on missing key is empty" "$(ledger_get NOPE)" ""


echo "plan entries"
S15=$(mktemp -d)
pe() { ISO_TRACKER_STATE_DIR="$S15" bash -c '. "'"$SH"'"; '"$*"''; }

# A legacy row written before this change holds a bare string. It must read as
# one current entry, with no migration script anywhere.
pe 'ledger_put OLD-1 "{\"repo\":\"r\",\"branch\":\"b\",\"plan\":\"docs/p/one.md\"}"'
check "string plan coerces to one entry" "$(pe 'plan_entries OLD-1 | jq -r "length"')" "1"
check "coerced entry is current"         "$(pe 'plan_entries OLD-1 | jq -r ".[0].state"')" "current"
check "coerced entry keeps the path"     "$(pe 'plan_entries OLD-1 | jq -r ".[0].path"')" "docs/p/one.md"

# An empty string is not a plan. It must not become an entry with an empty path.
pe 'ledger_put OLD-2 "{\"repo\":\"r\",\"branch\":\"b\",\"plan\":\"\"}"'
check "empty string plan is no entries" "$(pe 'plan_entries OLD-2 | jq -r "length"')" "0"
check "a row with no plan key is no entries" \
  "$(pe 'ledger_put OLD-3 "{\"repo\":\"r\"}"; plan_entries OLD-3 | jq -r "length"')" "0"

# addplan semantics: the outgoing current plan becomes done.
pe 'plan_push OLD-1 docs/p/two.md done "second body"'
check "push appends"                 "$(pe 'plan_entries OLD-1 | jq -r "length"')" "2"
check "previous current became done" "$(pe 'plan_entries OLD-1 | jq -r ".[0].state"')" "done"
check "new entry is current"         "$(pe 'plan_entries OLD-1 | jq -r ".[1].state"')" "current"
check "new entry keeps its body"     "$(pe 'plan_entries OLD-1 | jq -r ".[1].body"')" "second body"
check "plan_current names it"        "$(pe 'plan_current OLD-1')" "docs/p/two.md"

# replan semantics: the outgoing current plan becomes superseded, and is kept.
pe 'plan_push OLD-1 docs/p/three.md superseded "third"'
check "replan supersedes, does not delete" "$(pe 'plan_entries OLD-1 | jq -r ".[1].state"')" "superseded"
check "superseded body survives"           "$(pe 'plan_entries OLD-1 | jq -r ".[1].body"')" "second body"
check "three entries now"                  "$(pe 'plan_entries OLD-1 | jq -r "length"')" "3"

# Re-adding a plan already on the row moves it, never duplicates it.
pe 'plan_push OLD-1 docs/p/two.md done "again"'
check "re-adding does not duplicate" \
  "$(pe 'plan_entries OLD-1 | jq -r "[.[] | select(.path==\"docs/p/two.md\")] | length"')" "1"
check "re-added plan is current" "$(pe 'plan_current OLD-1')" "docs/p/two.md"

# The ledger row is an open object. A bind merges with `. +`, so a field do_bind
# knows nothing about has to survive it.
pe 'ledger_put PR-1 "{\"repo\":\"scratch\",\"branch\":\"b\",\"opened_by\":\"claude\",\"extra\":\"keep-me\"}"'
( cd "$tmp" && ISO_TRACKER_STATE_DIR="$S15" PATH=/usr/bin:/bin bash -c '. "'"$SH"'"; do_bind s1 PR-1 claude "" 0' ) >/dev/null 2>&1
check "bind preserves unknown fields" "$(pe 'ledger_get PR-1 | jq -r ".extra"')" "keep-me"

check "plan_push on a missing row fails" "$(pe 'plan_push NOPE-1 x done ""' >/dev/null 2>&1; echo $?)" "1"
rm -rf "$S15"

echo "ticket_for with plan arrays"
S16=$(mktemp -d); rr2=$(mktemp -d)
( cd "$rr2" && git init -q -b main . && git remote add origin https://github.com/IsaiaScope/scratch.git )
tf() { ( cd "$rr2" && ISO_TRACKER_STATE_DIR="$S16" bash -c '. "'"$SH"'"; '"$*"'' ); }

tf 'ledger_put ARR-1 "{\"repo\":\"scratch\",\"branch\":\"feat/x\",\"opened_by\":\"claude\",\"plan\":[{\"path\":\"docs/superpowers/plans/a.md\",\"state\":\"done\",\"body\":\"\"},{\"path\":\"docs/superpowers/plans/b.md\",\"state\":\"current\",\"body\":\"\"}]}"'
check "resolves by branch"                  "$(tf 'ticket_for feat/x')" "ARR-1"
check "resolves by the current plan"        "$(tf 'ticket_for docs/superpowers/plans/b.md')" "ARR-1"
check "resolves by an older plan"           "$(tf 'ticket_for docs/superpowers/plans/a.md')" "ARR-1"
check "an unknown plan resolves to nothing" "$(tf 'ticket_for docs/superpowers/plans/zz.md')" ""

# The FIRE-20/FIRE-21 case: two live rows, one branch, same repo. head -1 hid
# this completely. One key is still returned - callers expect one - but the
# duplicate must be announced.
tf 'ledger_put ARR-2 "{\"repo\":\"scratch\",\"branch\":\"feat/x\",\"opened_by\":\"claude\",\"plan\":[]}"'
check "still returns exactly one key" "$(tf 'ticket_for feat/x' | wc -l | tr -d ' ')" "1"
err=$( cd "$rr2" && ISO_TRACKER_STATE_DIR="$S16" bash -c '. "'"$SH"'"; ticket_for feat/x' 2>&1 >/dev/null )
contains "ARR-1" "$err" && contains "ARR-2" "$err" \
  && ok "a duplicate branch is announced on stderr, naming both" \
  || bad "duplicate rows on one branch went unreported"
grep -q 'ARR-2' "$S16/log" && ok "the duplicate is logged" || bad "duplicate not logged"

# A row scoped out by repo must announce itself, or "wrong checkout" and "new
# work" are indistinguishable - and only one of them should open a ticket.
tf 'ledger_put FAR-9 "{\"repo\":\"elsewhere\",\"branch\":\"feat/far\",\"opened_by\":\"claude\",\"plan\":[]}"'
check "another repo's row still resolves to nothing" "$(tf 'ticket_for feat/far')" ""
err2=$( cd "$rr2" && ISO_TRACKER_STATE_DIR="$S16" bash -c '. "'"$SH"'"; ticket_for feat/far' 2>&1 >/dev/null )
contains "another checkout" "$err2" && ok "a scoped-out match is announced" || bad "scoped-out match was silent"
rm -rf "$S16" "$rr2"

echo "render_body"
S17=$(mktemp -d); rr3=$(mktemp -d)
( cd "$rr3" && git init -q -b main . && git commit -q --allow-empty -m x )
rb() { ( cd "$rr3" && ISO_TRACKER_STATE_DIR="$S17" bash -c '. "'"$SH"'"; '"$*"'' ); }

check "label strips date and type" "$(rb 'plan_label docs/superpowers/plans/2026-08-28-feat-editor-script.md')" "editor script"
check "label survives no prefix"   "$(rb 'plan_label docs/superpowers/plans/script-layer.md')" "script layer"

ENT='[{"path":"docs/p/2026-08-27-script-layer.md","state":"done","body":"first prose"},{"path":"docs/p/2026-08-28-feat-editor-script.md","state":"current","body":"third prose"},{"path":"docs/p/2026-08-28-feat-x.md","state":"superseded","body":"abandoned"}]'
out=$(rb 'render_body s1 claude "the umbrella" '"'$ENT'"'')

contains "the umbrella" "$out"  && ok "intro is rendered"         || bad "intro missing"
contains "script layer" "$out"  && ok "done section rendered"     || bad "done section missing"
contains "editor script" "$out" && ok "current section rendered"  || bad "current section missing"
contains "abandoned" "$out"     && ok "a superseded body is kept" || bad "superseded body was dropped"
check "exactly one /iso-write line" "$(printf '%s' "$out" | grep -c '^/iso-write ')" "1"
contains "/iso-write docs/p/2026-08-28-feat-editor-script.md" "$out" \
  && ok "the /iso-write line names the current plan" || bad "wrong plan in the /iso-write line"
check "exactly one resume block" "$(printf '%s' "$out" | grep -c 'claude --resume')" "1"
check "three section headings" "$(printf '%s' "$out" | grep -c '^## ')" "3"

# Idempotence: the whole point of rendering rather than patching.
out2=$(rb 'render_body s1 claude "the umbrella" '"'$ENT'"'')
check "render is idempotent" "$out" "$out2"

# codex does the work in a session this command cannot reach, so no resume line.
outc=$(rb 'render_body s1 codex "" '"'$ENT'"'')
contains "claude --resume" "$outc" && bad "resume offered for a codex session" || ok "no resume line for codex"
contains "third prose" "$outc" && ok "sections still render for codex" || bad "codex render lost the sections"

# No entries at all: open with no plan must still produce the footer.
oute=$(rb 'render_body s1 claude "" "[]"')
contains "claude --resume s1" "$oute" && ok "empty entries still render a resume block" || bad "empty render lost the footer"
rm -rf "$S17" "$rr3"

echo "addplan"
S18=$(mktemp -d); g18=$(mktemp -d)
( cd "$g18" && git init -q -b main . && git remote add origin https://github.com/IsaiaScope/scratch.git \
  && git commit -q --allow-empty -m x && git checkout -q -b feat/many )

ap() { ( cd "$g18" && ISO_TRACKER_STATE_DIR="$S18" bash "$SH" "$@" ); }

ISO_TRACKER_STATE_DIR="$S18" bash -c '. "'"$SH"'"; ledger_put FIRE-50 "{\"repo\":\"scratch\",\"branch\":\"feat/many\",\"opened_by\":\"claude\",\"plan\":[{\"path\":\"docs/p/one.md\",\"state\":\"current\",\"body\":\"first\"}]}"'

got=$(printf 'second body\n' | ap addplan s5 --plan docs/p/two.md)
check "addplan returns the existing key" "$got" "FIRE-50"
check "the previous plan is done" \
  "$(ISO_TRACKER_STATE_DIR="$S18" bash -c '. "'"$SH"'"; plan_entries FIRE-50 | jq -r ".[0].state"')" "done"
check "the new plan is current" \
  "$(ISO_TRACKER_STATE_DIR="$S18" bash -c '. "'"$SH"'"; plan_current FIRE-50')" "docs/p/two.md"

# A token in the piped body must never be stored in the ledger - the ledger is
# what the body is rendered from.
printf 'tok mul_abcdefghijklmnop1234 x\n' | ap addplan s6 --plan docs/p/three.md >/dev/null 2>&1
ISO_TRACKER_STATE_DIR="$S18" bash -c '. "'"$SH"'"; plan_entries FIRE-50' | grep -q 'mul_abcdefghijklmnop1234' \
  && bad "a token was stored in the ledger" || ok "the stored body was redacted"

# No live ticket for this branch: addplan is not a create path.
( cd "$g18" && git checkout -q -b feat/orphan )
out=$(printf 'x\n' | ap addplan s7 --plan docs/p/four.md 2>&1)
check "addplan on an unknown branch exits 0" "$?" "0"
contains "no ticket for this branch" "$out" && ok "says why it did nothing" || bad "silent on a missing ticket"
( cd "$g18" && git checkout -q feat/many )

check "addplan with no --plan exits 0" "$(printf 'x\n' | ap addplan s8 >/dev/null 2>&1; echo $?)" "0"
rm -rf "$S18" "$g18"

echo "replan keeps history"
S19=$(mktemp -d); g19=$(mktemp -d)
( cd "$g19" && git init -q -b main . && git remote add origin https://github.com/IsaiaScope/scratch.git \
  && git commit -q --allow-empty -m x && git checkout -q -b feat/redo )
ISO_TRACKER_STATE_DIR="$S19" bash -c '. "'"$SH"'"; ledger_put FIRE-60 "{\"repo\":\"scratch\",\"branch\":\"feat/redo\",\"opened_by\":\"claude\",\"plan\":[{\"path\":\"docs/p/wrong.md\",\"state\":\"current\",\"body\":\"the wrong approach\"}]}"'

printf 'the right approach\n' | ( cd "$g19" && ISO_TRACKER_STATE_DIR="$S19" bash "$SH" \
  replan s9 --plan docs/p/right.md ) >/dev/null 2>&1

check "the abandoned plan is superseded, not gone" \
  "$(ISO_TRACKER_STATE_DIR="$S19" bash -c '. "'"$SH"'"; plan_entries FIRE-60 | jq -r ".[0].state"')" "superseded"
rm -rf "$S19" "$g19"

echo "open redirects on a held branch"
S20=$(mktemp -d); g20=$(mktemp -d)
( cd "$g20" && git init -q -b main . && git remote add origin https://github.com/IsaiaScope/scratch.git \
  && git commit -q --allow-empty -m x && git checkout -q -b feat/held )

# THE regression test. The exact FIRE-20/FIRE-21 case: a live ticket already
# holds this branch, and `open` is called anyway.
ISO_TRACKER_STATE_DIR="$S20" bash -c '. "'"$SH"'"; ledger_put FIRE-70 "{\"repo\":\"scratch\",\"branch\":\"feat/held\",\"opened_by\":\"claude\",\"plan\":[{\"path\":\"docs/p/first.md\",\"state\":\"current\",\"body\":\"first\"}]}"'
got=$(printf 'second\n' | ( cd "$g20" && ISO_TRACKER_STATE_DIR="$S20" bash "$SH" \
  open s10 "a second title" --plan docs/p/second.md --scope be ) 2>/dev/null)

check "open returns the existing key" "$got" "FIRE-70"
check "the ledger still has one row for this branch" \
  "$(jq -r '[to_entries[] | select(.value.branch=="feat/held")] | length' "$S20/tracked.json")" "1"
check "the second plan landed on the existing ticket" \
  "$(ISO_TRACKER_STATE_DIR="$S20" bash -c '. "'"$SH"'"; plan_current FIRE-70')" "docs/p/second.md"
err=$(printf 'x\n' | ( cd "$g20" && ISO_TRACKER_STATE_DIR="$S20" bash "$SH" \
  open s11 "third" --plan docs/p/third.md ) 2>&1 >/dev/null)
contains "FIRE-70" "$err" && ok "the redirect is announced on stderr" || bad "the redirect was silent"
grep -q 'redirect' "$S20/log" && ok "the redirect is logged" || bad "redirect not logged"

# There is no escape hatch. --force-new must be treated as an unknown flag.
got=$(printf 'x\n' | ( cd "$g20" && ISO_TRACKER_STATE_DIR="$S20" bash "$SH" \
  open s13 "forced" --force-new --plan docs/p/forced.md ) 2>/dev/null)
check "--force-new still redirects" "$got" "FIRE-70"
check "--force-new does not add a second row" \
  "$(jq -r '[to_entries[] | select(.value.branch=="feat/held")] | length' "$S20/tracked.json")" "1"
rm -rf "$S20" "$g20"

echo "outside a repo"
S22=$(mktemp -d)
# Outside a repo the script still exits 0, but no longer vanishes without trace.
out=$( cd / && ISO_TRACKER_STATE_DIR="$S22" PATH="/usr/bin:/bin" bash "$SH" ticket-for-branch >/dev/null 2>&1; echo $? )
check "outside a repo still exits 0" "$out" "0"
grep -q 'not a git repo' "$S22/log" && ok "a non-repo invocation is logged" || bad "non-repo invocation is invisible"
rm -rf "$S22"
echo "exit contract"
PATH=/usr/bin:/bin bash "$SH" end </dev/null >/dev/null 2>&1
check "end with no gh on PATH exits 0" "$?" "0"
PATH=/usr/bin:/bin bash "$SH" bogus-subcommand >/dev/null 2>&1
check "unknown subcommand exits 0" "$?" "0"
bash "$SH" >/dev/null 2>&1
check "no subcommand exits 0" "$?" "0"

echo "end"
S2=$(mktemp -d)
printf '{"issue":"WOR-43"}' > "$S2/session-s3.json"
printf '{"session_id":"s3"}' | ISO_TRACKER_STATE_DIR="$S2" PATH=/usr/bin:/bin bash "$SH" end >/dev/null 2>&1
[ -f "$S2/session-s3.json" ] && bad "end left the session file behind" || ok "end removes the session file"

# A session that ends leaves no comment on the ticket: the board says what the
# work did, never that a terminal closed.
BINE=$(mktemp -d)
printf '#!/usr/bin/env bash\necho "$@" >> "%s/calls"\n' "$BINE" > "$BINE/gh"; chmod +x "$BINE/gh"
printf '{"issue":"WOR-43"}' > "$S2/session-s4.json"
printf '{"session_id":"s4"}' | ISO_TRACKER_STATE_DIR="$S2" PATH="$BINE:/usr/bin:/bin" bash "$SH" end >/dev/null 2>&1
sleep 0.3
[ -s "$BINE/calls" ] && bad "end wrote to the board: $(cat "$BINE/calls")" || ok "end writes nothing to the ticket"
[ -f "$S2/session-s4.json" ] && bad "end left s4 behind" || ok "end still removes the session file"
rm -rf "$BINE"

printf '{"session_id":"s9"}' | ISO_TRACKER_STATE_DIR="$S2" PATH=/usr/bin:/bin bash "$SH" end >/dev/null 2>&1
check "end on an unbound session exits 0" "$?" "0"

printf 'not json at all' | ISO_TRACKER_STATE_DIR="$S2" bash "$SH" end >/dev/null 2>&1
check "malformed payload exits 0" "$?" "0"
rm -rf "$S2"

echo "open / bind / done (offline)"
S3=$(mktemp -d)
ISO_TRACKER_STATE_DIR="$S3" PATH=/usr/bin:/bin bash "$SH" bind "" "" >/dev/null 2>&1
check "bind with no args exits 0" "$?" "0"
ISO_TRACKER_STATE_DIR="$S3" PATH=/usr/bin:/bin bash "$SH" open s9 "" >/dev/null 2>&1
check "open with no title exits 0" "$?" "0"
ISO_TRACKER_STATE_DIR="$S3" PATH=/usr/bin:/bin bash "$SH" open s9 "a title" >/dev/null 2>&1
check "open with no tracker project exits 0" "$?" "0"
check "open with no tracker project writes no ledger row" \
  "$(jq -r 'keys|length' "$S3/tracked.json" 2>/dev/null)" "0"
grep -q "could not resolve project\|open failed" "$S3/log" \
  && ok "the failure was logged" || bad "silent failure, nothing logged"
ISO_TRACKER_STATE_DIR="$S3" PATH=/usr/bin:/bin bash "$SH" "done" s9 >/dev/null 2>&1
check "done with nothing bound exits 0" "$?" "0"

rm -rf "$S3"

echo "reconcile guards"
S4=$(mktemp -d); rr=$(mktemp -d)
( cd "$rr" && git init -q -b main . && git commit -q --allow-empty -m x && git branch dev )
ISO_TRACKER_STATE_DIR="$S4" bash -c '. "'"$SH"'"; ledger_put WOR-100 "{\"repo\":\"scratch\",\"branch\":\"ghost\",\"project\":\"p\",\"opened_by\":\"claude\"}"'
ISO_TRACKER_STATE_DIR="$S4" bash -c '. "'"$SH"'"; ledger_put WOR-101 "{\"repo\":\"scratch\",\"branch\":\"ghost\",\"project\":\"p\",\"opened_by\":\"iso\"}"'
check "two ledger rows seeded" "$(jq -r 'keys|length' "$S4/tracked.json")" "2"

( cd "$rr" && ISO_TRACKER_STATE_DIR="$S4" PATH=/usr/bin:/bin bash "$SH" reconcile ) >/dev/null 2>&1
check "reconcile without gh exits 0" "$?" "0"
grep -q "gh unavailable" "$S4/log" && ok "interlock logged" || bad "interlock not logged"
grep -q -- "-> cancelled" "$S4/log" && bad "cancelled while gh was unavailable" || ok "no cancellation without gh"
check "claude-owned row survives (gh down)" "$(jq -r '."WOR-100".opened_by' "$S4/tracked.json")" "claude"
check "iso-owned row survives"              "$(jq -r '."WOR-101".opened_by' "$S4/tracked.json")" "iso"
grep -q "not cancelling" "$S4/log" && ok "deferral was logged per row" || bad "deferral not logged"

# A row whose branch IS the integration branch must never be touched.
ISO_TRACKER_STATE_DIR="$S4" bash -c '. "'"$SH"'"; ledger_put WOR-102 "{\"repo\":\"scratch\",\"branch\":\"dev\",\"project\":\"p\",\"opened_by\":\"claude\"}"'
( cd "$rr" && ISO_TRACKER_STATE_DIR="$S4" PATH=/usr/bin:/bin bash "$SH" reconcile ) >/dev/null 2>&1
check "integration-branch row skipped" "$(jq -r 'has("WOR-102")' "$S4/tracked.json")" "true"

# A commitless branch points at the integration tip, so `merge-base --is-ancestor`
# is vacuously true. Closing on that marks work `done` that never shipped.
MB=$(mktemp -d)
( cd "$rr" && git branch feat/empty )   # same tip as dev — nothing committed on it
ISO_TRACKER_STATE_DIR="$S4" bash -c '. "'"$SH"'"; ledger_put WOR-103 "{\"repo\":\"scratch\",\"branch\":\"feat/empty\",\"project\":\"p\",\"opened_by\":\"claude\"}"'
( cd "$rr" && ISO_TRACKER_STATE_DIR="$S4" PATH="$MB:/usr/bin:/bin" bash "$SH" reconcile ) >/dev/null 2>&1
check "commitless branch not closed" "$(jq -r 'has("WOR-103")' "$S4/tracked.json")" "true"
grep -q 'WOR-103 -> done' "$S4/log" && bad "closed a branch with no commits" || ok "no done for a commitless branch"

# The stale variant of the same bug. A branch cut from dev and left with no
# commits of its own, while dev moved on: its tip is an OLDER dev commit, so the
# tips differ and a tip-inequality guard lets it through, yet it is still an
# ancestor of dev and still shipped nothing. FIRE-19 closed three weeks early
# this way, while its work sat uncommitted.
( cd "$rr" && git branch feat/stale dev && git checkout -q dev \
    && git commit -q --allow-empty -m "dev moves on" )
ISO_TRACKER_STATE_DIR="$S4" bash -c '. "'"$SH"'"; ledger_put WOR-105 "{\"repo\":\"scratch\",\"branch\":\"feat/stale\",\"project\":\"p\",\"opened_by\":\"claude\"}"'
( cd "$rr" && ISO_TRACKER_STATE_DIR="$S4" PATH="$MB:/usr/bin:/bin" bash "$SH" reconcile ) >/dev/null 2>&1
check "stale commitless branch not closed" "$(jq -r 'has("WOR-105")' "$S4/tracked.json")" "true"
grep -q 'WOR-105 -> done' "$S4/log" && bad "closed a stale branch that shipped nothing" || ok "no done for a stale commitless branch"

# The same commitless branch on a LONG base. `on_base_line` pipes
# `git rev-list` into `grep -q`, which exits at the first match; git is still
# writing, takes SIGPIPE, and under `set -o pipefail` the pipeline reports 141.
# A match then reads as "not on the base line" and the ancestry check closes
# the ticket. A three-commit scratch base fits in the pipe buffer and hides it:
# FIRE-28 closed that way on allonfire's real dev, with nothing committed.
rl=$(mktemp -d)
( cd "$rl" && git init -q -b dev . \
    && { for i in $(seq 1 3000); do
           printf 'commit refs/heads/dev\ncommitter t <t@t> %s +0000\ndata 1\nx\n\n' "$i"
         done; } | git fast-import --quiet \
    && git branch feat/long-empty dev )
ISO_TRACKER_STATE_DIR="$S4" bash -c '. "'"$SH"'"; ledger_put WOR-106 "{\"repo\":\"scratch\",\"branch\":\"feat/long-empty\",\"project\":\"p\",\"opened_by\":\"claude\"}"'
( cd "$rl" && ISO_TRACKER_STATE_DIR="$S4" PATH="$MB:/usr/bin:/bin" bash "$SH" reconcile ) >/dev/null 2>&1
check "commitless branch on a long base not closed" "$(jq -r 'has("WOR-106")' "$S4/tracked.json")" "true"
grep -q 'WOR-106 -> done' "$S4/log" && bad "SIGPIPE read a first-parent match as a miss" || ok "no done on a long base"
rm -rf "$rl"

# The other half: a branch that really did land must still close.
( cd "$rr" && git checkout -q -b feat/landed dev && git commit -q --allow-empty -m shipped \
    && git checkout -q dev && git merge -q --no-ff -m merge feat/landed )
ISO_TRACKER_STATE_DIR="$S4" bash -c '. "'"$SH"'"; ledger_put WOR-104 "{\"repo\":\"scratch\",\"branch\":\"feat/landed\",\"project\":\"p\",\"opened_by\":\"claude\"}"'
( cd "$rr" && ISO_TRACKER_STATE_DIR="$S4" PATH="$MB:/usr/bin:/bin" bash "$SH" reconcile ) >/dev/null 2>&1
# Closed, and the row kept as landed: the branch still belongs to this ticket.
check "genuinely merged branch still closes" "$(jq -r '."WOR-104".landed' "$S4/tracked.json")" "true"
rm -rf "$MB"

# Idempotence: running twice must not change the ledger.
before=$(jq -Sc . "$S4/tracked.json")
( cd "$rr" && ISO_TRACKER_STATE_DIR="$S4" PATH=/usr/bin:/bin bash "$SH" reconcile ) >/dev/null 2>&1
check "reconcile is idempotent" "$(jq -Sc . "$S4/tracked.json")" "$before"

check "no integration branch -> skips" \
  "$( d=$(mktemp -d); cd "$d" && git init -q -b main . >/dev/null 2>&1; \
      ISO_TRACKER_STATE_DIR="$S4" PATH=/usr/bin:/bin bash "$SH" reconcile >/dev/null 2>&1; echo $? )" "0"
# Empty ledger must not reach the network at all.
S5=$(mktemp -d)
( cd "$rr" && ISO_TRACKER_STATE_DIR="$S5" PATH=/usr/bin:/bin bash "$SH" reconcile ) >/dev/null 2>&1
check "empty ledger reconcile exits 0" "$?" "0"
grep -q "gh unavailable" "$S5/log" 2>/dev/null \
  && bad "empty ledger still probed gh" || ok "empty ledger short-circuits before gh"
rm -rf "$S5"

rm -rf "$S4"

echo "one ledger, many repos"
# The ledger is a single file shared by every checkout on the machine, so every
# row is offered to every reconcile run. A foreign row's branch does not exist
# here, which the cancellation rule reads as "gone" - that is how a session
# start in one repo cancelled a live ticket in another, and how an unscoped
# branch lookup wrote one repo's branch name onto the other repo's ticket.
# The gh stub is required: with no gh there is no cancellation to guard against.
S6=$(mktemp -d); GB=$(mktemp -d)
printf '#!/usr/bin/env bash\nprintf "[]"\n' > "$GB/gh";      chmod +x "$GB/gh"
# Same branch name in both rows, because that is the real collision: every repo
# has a dev, and a row parked on one matched whoever asked first.
ISO_TRACKER_STATE_DIR="$S6" bash -c '. "'"$SH"'"; ledger_put FAR-1 "{\"repo\":\"elsewhere\",\"branch\":\"feat/shared\",\"project\":\"p\",\"opened_by\":\"claude\"}"'
ISO_TRACKER_STATE_DIR="$S6" bash -c '. "'"$SH"'"; ledger_put NEAR-1 "{\"repo\":\"scratch\",\"branch\":\"feat/shared\",\"project\":\"p\",\"opened_by\":\"claude\"}"'

check "a shared branch name resolves to this repo's ticket" \
  "$( cd "$rr" && ISO_TRACKER_STATE_DIR="$S6" bash -c '. "'"$SH"'"; ticket_for feat/shared' )" "NEAR-1"
check "a branch only another repo holds resolves to nothing" \
  "$( cd "$rr" && ISO_TRACKER_STATE_DIR="$S6" bash -c '. "'"$SH"'"; ledger_put FAR-2 "{\"repo\":\"elsewhere\",\"branch\":\"feat/lonely\",\"project\":\"p\",\"opened_by\":\"claude\"}"; ticket_for feat/lonely' )" ""

( cd "$rr" && ISO_TRACKER_STATE_DIR="$S6" PATH="$GB:/usr/bin:/bin" bash "$SH" reconcile ) >/dev/null 2>&1
check "another repo's row survives"   "$(jq -r 'has("FAR-1")'  "$S6/tracked.json")" "true"
# The control. Without it the first assertion also passes when cancellation is
# simply broken, which is not what is being fixed.
check "this repo's own row still cancels" "$(jq -r 'has("NEAR-1")' "$S6/tracked.json")" "false"
rm -rf "$S6" "$GB"

echo "a branch that already landed once"
# FIRE-31: opened on a branch whose earlier PR had merged, closed at the next
# session start on that PR. The branch tip is the old PR's head, so gh and
# ancestry both say "merged"; only the ticket's `since` tells them apart.
S7=$(mktemp -d); GB=$(mktemp -d)
printf '#!/usr/bin/env bash\nprintf %%s '"'"'[{"headRefName":"feat/landed","state":"MERGED","mergedAt":"2026-10-09T08:41:34Z"}]'"'"'\n' > "$GB/gh"; chmod +x "$GB/gh"
ISO_TRACKER_STATE_DIR="$S7" bash -c '. "'"$SH"'"; ledger_put NEW-1 "{\"repo\":\"scratch\",\"branch\":\"feat/landed\",\"project\":\"p\",\"opened_by\":\"claude\",\"since\":\"2026-10-09T11:38:37Z\"}"'
ISO_TRACKER_STATE_DIR="$S7" bash -c '. "'"$SH"'"; ledger_put OLD-1 "{\"repo\":\"scratch\",\"branch\":\"feat/landed\",\"project\":\"p\",\"opened_by\":\"claude\",\"since\":\"2026-09-30T08:15:04Z\"}"'
( cd "$rr" && ISO_TRACKER_STATE_DIR="$S7" PATH="$GB:/usr/bin:/bin" bash "$SH" reconcile ) >/dev/null 2>&1
# Not `has`: a closed row is kept as landed, so its presence proves nothing.
check "a ticket opened after the branch's last merge stays open" "$(jq -r '."NEW-1" | (.landed // false | tostring)' "$S7/tracked.json")" "false"
check "a ticket opened before that merge still closes"            "$(jq -r '."OLD-1".landed' "$S7/tracked.json")" "true"
# A landed row is finished work. Its branch being gone must not cancel it.
ISO_TRACKER_STATE_DIR="$S7" bash -c '. "'"$SH"'"; ledger_put LAND-1 "{\"repo\":\"scratch\",\"branch\":\"feat/deleted-since\",\"project\":\"p\",\"opened_by\":\"claude\",\"landed\":true}"'
( cd "$rr" && ISO_TRACKER_STATE_DIR="$S7" PATH="$GB:/usr/bin:/bin" bash "$SH" reconcile ) >/dev/null 2>&1
check "a landed row is left alone by the reconciler" "$(jq -r '."LAND-1".landed' "$S7/tracked.json")" "true"
# Without gh the verdict comes from ancestry, and the guard has to hold there
# too: the branch tip was committed long before this ticket took the branch.
NB=$(mktemp -d)
ISO_TRACKER_STATE_DIR="$S7" bash -c '. "'"$SH"'"; ledger_put ANC-1 "{\"repo\":\"scratch\",\"branch\":\"feat/landed\",\"project\":\"p\",\"opened_by\":\"claude\",\"since\":\"2099-01-01T00:00:00Z\"}"'
( cd "$rr" && ISO_TRACKER_STATE_DIR="$S7" PATH="$NB:/usr/bin:/bin" bash "$SH" reconcile ) >/dev/null 2>&1
check "with gh down, an old merge still cannot close a newer ticket" "$(jq -r '."ANC-1" | (.landed // false | tostring)' "$S7/tracked.json")" "false"
# The proof on that path is when the branch landed, not when its tip was
# committed: a ticket bound after its last commit must still close on the merge.
( cd "$rr" && git checkout -q -b feat/late dev \
    && GIT_COMMITTER_DATE="2020-01-01T00:00:00Z" git commit -q --allow-empty -m "old tip" \
    && git checkout -q dev && git merge -q --no-ff -m "merge late" feat/late )
ISO_TRACKER_STATE_DIR="$S7" bash -c '. "'"$SH"'"; ledger_put LATE-1 "{\"repo\":\"scratch\",\"branch\":\"feat/late\",\"project\":\"p\",\"opened_by\":\"claude\",\"since\":\"2021-01-01T00:00:00Z\"}"'
( cd "$rr" && ISO_TRACKER_STATE_DIR="$S7" PATH="$NB:/usr/bin:/bin" bash "$SH" reconcile ) >/dev/null 2>&1
check "with gh down, a ticket bound after its last commit closes on the merge" "$(jq -r '."LATE-1" | (.landed // false | tostring)' "$S7/tracked.json")" "true"
rm -rf "$NB"
rm -rf "$S7" "$GB"


rm -rf "$rr"

echo "scope colours"
# shellcheck disable=SC2154  # assigned in tracking.sh, sourced at the top
n_scopes=$(printf '%s' "$SCOPES" | wc -w | tr -d ' ')
n_colors=$(for x in $SCOPES; do label_color_for "$x"; done | sort -u | wc -l | tr -d ' ')
check "every scope has a distinct colour" "$n_colors" "$n_scopes"


rm -rf "$tmp" "$r"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
