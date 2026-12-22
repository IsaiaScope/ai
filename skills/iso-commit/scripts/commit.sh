#!/usr/bin/env bash
# iso-commit mechanics: preflight, secret guard, staging, commit.
# Message authoring lives in SKILL.md — this script never writes prose.
set -euo pipefail

die() { printf 'iso-commit: %s\n' "$1" >&2; exit 1; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
. "$HERE/../../iso-config/scripts/lib/sibling.sh"
# shellcheck source=/dev/null
. "$(iso_sibling iso-config scripts/lib/config.sh)"
# shellcheck source=/dev/null
. "$(iso_sibling iso-config scripts/lib/branch.sh)"
# shellcheck source=/dev/null
. "$(iso_sibling iso-config scripts/lib/track.sh)"

# Files that must never be swept in by `git add -A`.
# ponytail: filename patterns only — no content scanning. Catches the common
# accident (committing a real .env / private key), not a determined mistake.
SECRET_RE='(^|/)\.env(\.local|\.production|\.development)?$|\.pem$|\.key$|\.p12$|\.pfx$|\.jks$|\.keystore$|(^|/)id_(rsa|dsa|ecdsa|ed25519)$|(^|/)\.npmrc$|(^|/)\.netrc$|(^|/)credentials\.json$|(^|/)\.aws/credentials$|(^|/)secrets?\.(ya?ml|json|toml)$'
SECRET_ALLOW_RE='\.(example|sample|template|dist)$|\.env\.example'

# ---------------------------------------------------------------- preflight
# Repo? On a branch (not detached)? Anything to commit?
cmd_preflight() {
  git rev-parse --git-dir >/dev/null 2>&1 \
    || die "not a git repository"

  # symbolic-ref resolves an unborn branch (fresh repo, no commits yet) and
  # fails on detached HEAD — exactly the split we want. rev-parse can't do both.
  local branch
  branch=$(git symbolic-ref --short HEAD 2>/dev/null) \
    || die "detached HEAD — check out a branch before committing"

  local mode="${1:---all}"
  if [ "$mode" = "--staged" ]; then
    git diff --cached --quiet && die "nothing staged (--staged mode)"
  else
    [ -n "$(git status --porcelain)" ] || die "working tree clean — nothing to commit"
  fi

  printf '%s\n' "$branch"
}

# ------------------------------------------------------------------- candidates
# Files this run would commit, one per line. Read before staging so the guard
# can abort while the index is still untouched.
cmd_candidates() {
  local mode="${1:---all}"
  if [ "$mode" = "--staged" ]; then
    git diff --cached --name-only
  else
    { git status --porcelain --untracked-files=all | sed 's/^...//'; } | sed 's/.* -> //'
  fi
}

# ----------------------------------------------------------------------- guard
# Abort if any candidate looks like a credential. Exit 2 = blocked.
cmd_guard() {
  local mode="${1:---all}" hits
  hits=$(cmd_candidates "$mode" | grep -Ev "$SECRET_ALLOW_RE" | grep -E "$SECRET_RE" || true)
  if [ -n "$hits" ]; then
    printf 'iso-commit: refusing to commit — these look like credentials:\n' >&2
    printf '  %s\n' $hits >&2
    printf '\nGitignore them, or stage the rest yourself and re-run with --staged.\n' >&2
    exit 2
  fi
}

# ----------------------------------------------------------------------- stage
cmd_stage() {
  local mode="${1:---all}"
  cmd_guard "$mode"
  [ "$mode" = "--staged" ] || git add -A
  git diff --cached --quiet && die "nothing staged after add"
  git diff --cached --name-only
}

# ----------------------------------------------------------------------- gate
# Where should this commit land? Prints the verdict; SKILL.md renders the
# prompt, because a script cannot ask a question. It runs after the message is
# drafted, not in preflight: the branch name comes from the subject, and the
# subject does not exist yet at preflight time.
cmd_gate() {
  local subject="${1:-}" cur tb proposed=""
  cur=$(git symbolic-ref --short HEAD 2>/dev/null) || cur=""
  tb=$(iso_track branch-of "$cur" 2>/dev/null)
  [ -n "$subject" ] && proposed=$(iso_branch_from_subject "$subject")
  iso_branch_gate "$cur" "$tb" "$proposed"
}

# ----------------------------------------------------------------------- land
# Carry out the gate's verdict, then point the ticket at where we ended up.
# The index survives both checkout forms, so the commit that follows still has
# its staged work; git refuses the checkout outright if it cannot carry it, and
# that refusal is the right answer.
cmd_land() {
  local action="${1:?usage: commit.sh land <action> <branch>}"
  local target="${2:?usage: commit.sh land <action> <branch>}"
  local cur
  cur=$(git symbolic-ref --short HEAD 2>/dev/null) || cur=""
  case "$action" in
    stay)     ;;
    checkout) git checkout -q "$target" ;;
    create)   git checkout -q -b "$target" ;;
    *) die "unknown gate action: $action" ;;
  esac
  [ "$cur" = "$target" ] || iso_track rebranch "$cur" "$target" >/dev/null 2>&1
  printf '%s\n' "$target"
}

# ------------------------------------------------------------------------ lint
# Runs the repo's own commitlint on the message before anything commits, so a
# repo rule the skill's defaults don't know (a required scope, an allowed-scope
# list, a subject length) fails here with the rule's name instead of at the
# commit-msg hook. No commitlint in the repo means nothing to check against.
cmd_lint() {
  local msgfile="${1:-}"
  [ -f "$msgfile" ] || die "usage: commit.sh lint <message-file>"
  local top bin
  top=$(git rev-parse --show-toplevel)
  bin="$top/node_modules/.bin/commitlint"
  if [ ! -x "$bin" ]; then
    printf 'lint=skipped (no commitlint installed in this repo)\n'
    return 0
  fi
  (cd "$top" && "$bin" --edit "$msgfile") \
    || die "commitlint rejected the message: fix the rule it names, then lint again"
  printf 'lint=ok\n'
}

# ---------------------------------------------------------------------- commit
# Message comes from a file so multi-line bodies survive verbatim.
# Hooks run on purpose: commitlint must gate the subject, version-bump must fire.
cmd_commit() {
  local msgfile="${1:-}"
  [ -n "$msgfile" ] && [ -f "$msgfile" ] || die "usage: commit.sh commit <message-file>"
  [ -s "$msgfile" ] || die "message file is empty"
  local staged
  staged=$(git diff --cached --name-only | sort)
  git commit -F "$msgfile"

  # A pre-commit hook (lint-staged restoring its backup, a formatter) can
  # unstage a path between `stage` and the commit. Everything staged goes in by
  # default, so a path that silently fell out is reported below, not left for a
  # later `git status` to turn up.
  #
  # Against the FIRST parent: `diff-tree HEAD` prints nothing for a merge
  # commit, so concluding a merge reported every staged path as dropped. And
  # only a path that still differs from the commit: a formatter hook that put a
  # file back to HEAD left nothing to commit, so nothing was dropped.
  local committed missing="" p
  if git rev-parse --verify --quiet 'HEAD^' >/dev/null; then
    committed=$(git diff --name-only 'HEAD^' HEAD | sort)
  else
    committed=$(git diff-tree --root --no-commit-id --name-only -r HEAD | sort)
  fi
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ -z "$(git status --porcelain -- "$p")" ] || missing="$missing  $p"$'\n'
  done < <(comm -23 <(printf '%s\n' "$staged") <(printf '%s\n' "$committed"))

  # SKILL.md states the no-attribution rule and the message is written to obey
  # it -- but the message file is not the last word on what lands. A
  # `prepare-commit-msg` hook, a `commit.template`, or `trailer.*` config can
  # all append to it, and `--no-verify` does not stop prepare-commit-msg. So
  # the rule is checked against the COMMIT, which is the thing that ships.
  #
  # Anchored to trailer shapes on purpose: a commit that legitimately says
  # "fix the claude parser" in its body is not a violation.
  # One pattern, two greps. Spelling it twice let the test and the report drift:
  # tighten one copy and the guard fires while the "offending line" print finds
  # nothing to show.
  local landed attr_re='^co-authored-by:.*claude|^generated with .*claude|noreply@anthropic\.com|🤖'
  landed=$(git --no-pager log -1 --format=%B)
  if printf '%s\n' "$landed" | grep -qiE "$attr_re"; then
    printf 'commit.sh: attribution was added to the message after it was written\n' >&2
    printf '%s\n' "$landed" | grep -inE "$attr_re" >&2
    # NOT a bare `git commit --amend`: amend re-runs prepare-commit-msg, which
    # is the injector this guard exists for, so the obvious advice loops --
    # amend, hook re-appends, still dirty. Disabling the hook path is what
    # actually clears it.
    die "these are your commits. fix with: git -c core.hooksPath=/dev/null commit --amend"
  fi

  git --no-pager log -1 --format='%h %s'

  # The commit may have written, finished or stamped a plan: bring the branch's
  # ticket in line, so the board never waits for someone to remember it. Lines
  # printed here say what changed. Never fails a commit that already exists.
  iso_track sync 2>&1 || true

  # Last, and with its own exit code: the commit exists and passed the check
  # above, so this is a report on what it left out, not a failed commit.
  if [ -n "$missing" ]; then
    printf 'commit.sh: staged but not committed (a hook dropped them):\n%s' "$missing" >&2
    printf 'iso-commit: stage them and amend: git add <paths> && git commit --amend --no-edit\n' >&2
    exit 4
  fi
}

case "${1:-}" in
  preflight)  shift; cmd_preflight "$@" ;;
  candidates) shift; cmd_candidates "$@" ;;
  guard)      shift; cmd_guard "$@" ;;
  stage)      shift; cmd_stage "$@" ;;
  gate)       shift; cmd_gate "$@" ;;
  land)       shift; cmd_land "$@" ;;
  lint)       shift; cmd_lint "$@" ;;
  commit)     shift; cmd_commit "$@" ;;
  *) die "usage: commit.sh {preflight|candidates|guard|stage|gate|land|lint|commit} [args]" ;;
esac
