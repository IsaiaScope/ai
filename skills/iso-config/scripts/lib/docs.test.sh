#!/usr/bin/env bash
# Self-check for docs.sh, the project-documentation gate iso-plan and iso-write
# share. Run: bash docs.test.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
pass=0; fail=0
ok()    { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad()   { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
check() { [ "$2" = "$3" ] && ok "$1" || bad "$1 (want $3, got $2)"; }
has()   { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: $2" ;; esac; }
lacks() { case "$2" in *"$3"*) bad "$1: $2" ;; *) ok "$1" ;; esac; }

. "$HERE/config.sh"
. "$HERE/docs.sh"

r=$(mktemp -d); cd "$r" || exit 1
git init -q -b dev .
mkdir -p docs/adr docs/guides docs/superpowers/plans packages/ui/src apps/api
printf '# Agent guide\n\nRead the guides first.\n' > AGENTS.md
printf '# Words\n\n- **Member**: a person with a Role.\n' > CONTEXT.md
printf '# Constants live in one nested object\n\nA path is never a string literal, tests included.\nThis rule is wrapped\nacross two lines of the guide.\n' > docs/guides/conventions.md
printf '# Use Liquibase for schema changes\n\nDatabase changes are Liquibase changesets.\n' > docs/adr/0001-liquibase.md
printf '# Old plan\n' > docs/superpowers/plans/2026-01-01-feat-x.md
printf '# The ui package\n\nComponents are named AOF.\n' > packages/ui/README.md
printf '# Root readme\n' > README.md
printf '# The api service\n' > apps/api/README.md
printf 'x\n' > packages/ui/src/button.tsx
printf 'junk\n' > 'docs/guides/._conventions.md'
git add -A -f . >/dev/null 2>&1; git commit -qm base

echo "candidates"
got=$(docs_candidates packages/ui/src/button.tsx)
for w in AGENTS.md CONTEXT.md docs/guides/conventions.md docs/adr/0001-liquibase.md packages/ui/README.md; do
  has "lists $w" "$got" "$w"
done
lacks "plans are not documentation" "$got" "docs/superpowers"
lacks "AppleDouble sidecars are skipped" "$got" "._conventions"
lacks "a package the change does not touch stays out" "$got" "apps/api/README.md"
lacks "the root README is not demanded" "$(printf '%s\n' "$got" | grep -x 'README.md')x" "README.md"
has "a new file in a new folder still finds its package" "$(docs_candidates packages/ui/src/new/deep.ts)" "packages/ui/README.md"

echo "plan paths"
P=docs/superpowers/plans/2026-12-01-feat-y.md
cat > "$P" <<'PLAN'
# Y Implementation Plan

**Goal:** y.

**Files:**
- Create: `packages/ui/src/new.tsx`
- Modify: `apps/api/src/routes.ts:12-40`
- Test: `packages/ui/src/new.test.tsx`
- Delete: `apps/api/src/old.ts`
PLAN
check "reads Create, Modify, Delete and Test paths, without line hints" \
  "$(docs_plan_paths "$P" | tr '\n' ' ')" "apps/api/src/old.ts apps/api/src/routes.ts packages/ui/src/new.test.tsx packages/ui/src/new.tsx "

echo "gate"
out=$(docs_check "$P" 2>&1); check "no section fails" "$?" "1"
has "says the section is missing" "$out" "Documentation checked"

section() { { sed -n '1,/^- Delete:/p' "$P"; printf '\n## Documentation checked\n\n'; cat; } > "$P.new"; mv "$P.new" "$P"; }
good() { cat <<'S'
- `AGENTS.md` — applied: read order
  > Read the guides first.
- `CONTEXT.md` — applied: uses the word Member
  > **Member**: a person with a Role.
- `docs/guides/conventions.md` — applied: paths composed in tests (task 1)
  > A path is never a string literal, tests included.
  > This rule is wrapped across two lines of the guide.
- `packages/ui/README.md` — applied: component name
  > Components are named AOF.
- `apps/api/README.md` — applied: route layout
  > # The api service
- Not applicable: `docs/adr/0001-liquibase.md` — this change
  touches no database schema
S
}
good | section
out=$(docs_check "$P" 2>&1); check "a complete section passes" "$?" "0"

good | grep -v '0001-liquibase\|touches no database' | section
out=$(docs_check "$P" 2>&1); check "an unaccounted ADR fails" "$?" "1"
has "names the ADR" "$out" "docs/adr/0001-liquibase.md"

good | sed 's/A path is never a string literal, tests included./Paths should preferably be shared constants./' | section
out=$(docs_check "$P" 2>&1); check "an invented quote fails" "$?" "1"
has "says which document" "$out" "docs/guides/conventions.md"

good | grep -v '> Components are named AOF.' | section
out=$(docs_check "$P" 2>&1); check "applied without a quote fails" "$?" "1"
has "names it" "$out" "packages/ui/README.md"

good | sed 's/> Components are named AOF./> AOF/' | section
out=$(docs_check "$P" 2>&1); check "a quote too short to prove anything fails" "$?" "1"

good | sed 's/ — this change$//; s/^  touches no database schema$//' | section
out=$(docs_check "$P" 2>&1); check "not applicable without a reason fails" "$?" "1"

{ good | grep -v 'CONTEXT.md\|Member'; echo '- Not applicable: `CONTEXT.md` — no domain words are involved here'; } | section
out=$(docs_check "$P" 2>&1); check "instruction and glossary files cannot be waved off" "$?" "1"

echo "review and stamp"
good | section
printf 'z\n' > packages/ui/src/new.tsx
out=$(docs_stamp "$P" 2>&1); check "stamp refuses without a compliance review" "$?" "1"
has "says so" "$out" "Compliance review"
grep -q '^\*\*Status:\*\*' "$P" && bad "a refused stamp still wrote Status" || ok "a refused stamp writes nothing"

printf '\n## Compliance review\n\nReviewer: fresh subagent\n\n- [ ] `new.tsx`: literal path (conventions.md)\n' >> "$P"
docs_stamp "$P" >/dev/null 2>&1; check "an open finding blocks the stamp" "$?" "1"
sed -i.bak 's/^- \[ \] `new.tsx`.*/- [x] `new.tsx`: literal path (conventions.md), fixed/' "$P"; rm -f "$P.bak"
docs_stamp "$P" >/dev/null 2>&1; check "a clean review stamps" "$?" "0"
grep -q '^\*\*Status:\*\* implemented (uncommitted) @ ' "$P" && ok "the stamp keeps the shape tracking reads" || bad "no Status line"
check "the stamp sits under the Goal" "$(grep -n '^\*\*Status' "$P" | cut -d: -f1)" \
  "$(( $(grep -n '^\*\*Goal' "$P" | cut -d: -f1) + 2 ))"
docs_stamp "$P" >/dev/null 2>&1
check "stamping twice keeps one Status line" "$(grep -c '^\*\*Status' "$P")" "1"

# a file changed but never planned still pulls its package's documents in
mkdir -p apps/worker; printf '# worker rules\n' > apps/worker/README.md; printf 'q\n' > apps/worker/job.ts
out=$(docs_stamp "$P" 2>&1); check "unplanned changes widen the gate" "$?" "1"
has "names the new document" "$out" "apps/worker/README.md"

cd /; rm -rf "$r"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
