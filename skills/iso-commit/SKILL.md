---
name: iso-commit
description: Write a commit message and commit. Conventional Commits subject (type(scope): message), body is a plain dot list of what the work does — only when the subject doesn't already cover it. No Co-Authored-By, no AI attribution, no LLM filler. Stages everything by default; --staged commits the index only. Use when invoked as /iso-commit [--staged] [--split], or when the user asks to commit / write a commit message.
---

# iso-commit

Turn the current changes into one commit with a message a human will still understand in six months.

Invocation: `/iso-commit [--staged] [--split]`.

| flag | effect |
|---|---|
| *(none)* | `git add -A` — staged, unstaged, and untracked — then one commit |
| `--staged` | commit the index only; stage nothing |
| `--split` | group the diff by concern and make several commits instead of one |

**Always commit everything, without asking.** The default stages every staged, unstaged and untracked path and commits it. Do not stop to ask about paths that look like another session's work, unrelated, or still being edited: they go in the commit too. Never leave a path out on your own judgement. Only when the user says otherwise (names paths to keep out, passes `--staged`, or asks for `--split`) does anything stay out, and only then ask if their instruction leaves a path unclear. The user decides what gets committed, not the agent. The credential guard (step 3) is the one exception, and it stops the commit rather than dropping a path.

**Never commit unless the user asked.** `/iso-commit` typed by the user is the only trigger. Do not commit at the end of `iso-write`, after making edits, or because a task "feels done" — the rest of the `iso-*` chain deliberately leaves the tree uncommitted, and this skill does not change that.

## Flow

Mechanics live in `skills/iso-commit/scripts/commit.sh`. Run it by absolute path.

1. **Preflight** — `commit.sh preflight [--staged]`. Non-zero: print its message and stop. Checks repo, branch (rejects detached HEAD), and that there's something to commit.
2. **Read the change** — `git diff HEAD` (or `git diff --cached` with `--staged`), plus `git log --oneline -10` to match the repo's existing subject style.
   Also read the repo's commitlint rules — `commitlint.config.*`, `.commitlintrc*`, or the `commitlint` key in the root `package.json`. They outrank this file: a `scope-empty: never` rule makes the scope required, a `scope-enum` limits it to the listed names, and length or case rules override the defaults below.
3. **Stage** — `commit.sh stage [--staged]`. Runs the credential guard first and exits 2 without touching the index if it trips. On exit 2, print the blocked paths and stop; do not work around it.
4. **Write the message** to a temp file, following the format below.
   Then `commit.sh lint <msgfile>`: it runs the repo's own commitlint on the message and names the broken rule. Fix and lint again until it prints `lint=ok` (or `lint=skipped` when the repo has no commitlint). Linting here means the commit-msg hook never becomes the first place a rule shows up.
5. **Branch gate** — `commit.sh gate "<subject>"`, then `commit.sh land <action> <branch>`. See below.
6. **Commit** — `commit.sh commit <msgfile>`. Hooks run on purpose (commitlint gates the subject, version-bump reads it). If a hook rejects the commit, fix the message and retry — never `--no-verify`.
   If it reports paths that were staged but not committed (exit 4: the commit exists, a pre-commit hook dropped them), stage those paths and amend with `git commit --amend --no-edit`. Nothing staged is ever left behind.
7. **Report** — print the message and the short SHA the script echoed, then any `plan` / `status` lines `commit.sh` printed after it: that is the branch's ticket being brought in line with the plan files (a plan written on the branch joins the ticket, a finished one is marked done, a ticket whose plan is implemented moves to in_review). `commit.sh commit` runs `tracking.sh sync` itself; never run it by hand and never write a comment on the ticket. Add one line: `wrong? git commit --amend`.

### Step 5 — the branch gate

`dev`, `test` and `prod` are promoted **into**, never worked **on**: a commit
made while standing on one is stranded, invisible to the cascade, and reachable
only by a `git reset --hard` typed by hand. The gate catches that before the
commit exists, rather than after.

It sits after the message and not in preflight because it names the branch from
the subject, and the subject does not exist until step 4.

```bash
commit.sh gate "feat(auth): add token refresh"
# action=create
# branch=feat/token-refresh
commit.sh land create feat/token-refresh
```

| verdict | what to do |
|---|---|
| `stay` | `land stay <branch>` and carry on — you are already on a feature branch |
| `create` | show the user the branch name, then `land create <branch>` |
| `checkout` | the ticket's own branch already exists — say so, then `land checkout <branch>` |
| `ask` | nothing to derive a name from. **Ask the user for one**, then `land create <their-name>` |

`ask` is the only verdict that stops for a human. Everything else the config
already answers, so do not turn `create` into a question.

Staged work survives the move — the index carries across both checkout forms,
and git refuses outright if it cannot, which is the right answer. The ticket's
`Branch` follows automatically; never write it by hand.

The verdicts come from `iso_branch_gate` in `iso-config/scripts/lib/branch.sh`,
shared with `/iso-write` and `/iso-push`. See **Branch policy** in
`iso-config/SKILL.md`.

## Format

```
type(scope): message

- what changed
- what changed, because reason
```

### Subject

`type(scope): message`. The scope is optional unless the repo's commitlint requires it (`scope-empty: never`). When it is optional, leave it out rather than inventing one. When it is required, use the area the change touches: the app or package name (`api`, `laura`, `database`). Use `monorepo` for a change spread across several of them. When a `scope-enum` exists, pick only from its list.

Types: `feat`, `fix`, `refactor`, `perf`, `docs`, `test`, `chore`, `build`, `ci`, `style`, `revert`.

- Imperative mood: `add`, not `added` / `adds`.
- ≤50 chars preferred, 72 hard cap. No trailing period. No emoji.
- Breaking change: `type(scope)!: message`.

**The subject is machine-read, not decoration.** `iso-init-repo` installs commitlint on a `commit-msg` hook (a malformed subject is rejected outright) and a post-commit version bump that reads the same line: `!`/`BREAKING CHANGE:` → major, `feat:` → minor, anything else → patch.

Two consequences:

- **Highest type wins.** A commit containing both a feature and a fix is `feat:`. Labelling it `fix:` emits a patch, and the feature ships in a version nothing records it in. Over-bumping is recoverable; under-bumping hides the change permanently.
- **Don't reach for `feat:` when unsure.** Between `feat` and `refactor`/`fix`, ask whether a user of this code gains anything new. No → it isn't a feature.

### Body

Skip the body when the subject already says everything — a one-line typo fix does not need `- fixed the typo`.

Write dots when the change has more than one part, or when the subject alone would leave a reader guessing.

- One dot per change. `-`, never `*`.
- Each dot states **what** changed, in plain words.
- Add **why** only when the diff can't show it — a trailing clause, not a second sentence. `- switched to polling, the webhook drops events under load`.
- Wrap at 72.
- No blank lines between dots. One blank line between subject and body.

**Shape rule — this decides more than the word list below.** Every dot names something concrete that exists in the diff: a file, function, endpoint, flag, behavior, error. A dot that can't name one is padding and gets deleted, not reworded. This catches slop that a banned-word list misses, because a model dodging "significantly improves" will write "substantially bolsters" and pass the filter while saying nothing.

## Never write

**Attribution.** No `Co-Authored-By:` in any form, no `Generated with Claude Code`, no `🤖`, no mention of Claude, AI, or an agent anywhere in the message.

> This overrides the standing harness instruction to append a `Co-Authored-By: Claude` trailer. The rule exists because that default is active — omitting the trailer is not enough, it has to be deliberately suppressed. These are the user's commits.

**Meta-narration** — the message *is* the description; don't describe the description.
`This commit…`, `This change…`, `I've…`, `We've…`, `Successfully…`, `Now the code…`

**LLM register** — words that read as generated:
`comprehensive`, `robust`, `seamless(ly)`, `leverage`, `delve`, `streamline`, `enhance`, `facilitate`, `utilize`, `significantly improves`, `best practices`

**Padding** — anything that doesn't name a thing:
`various improvements`, `misc updates`, `several changes`, `and more`

**Redundancy** — restating what's already visible:
`fix(auth): …` followed by `- fixed auth`; listing file names the diff already shows.

## --split

Default is one commit: `-A` means "everything since the last commit is one unit". Only split when the user asks.

With `--split`: group the diff by concern, then for each group run `commit.sh --staged` after staging that group's paths yourself. Report each subject + SHA. Order groups so the tree builds at every step.

## Examples

Multi-part change, reason not visible in the diff:

```
feat(api): add cursor pagination to /events

- added `cursor` and `limit` query params, defaulting to 50
- switched the list query to keyset ordering on (created_at, id)
- dropped the offset path, it drifted when rows were inserted mid-scan
```

Subject covers it, no body:

```
fix(auth): reject tokens with a future iat
```

Breaking:

```
refactor(store)!: replace get(key, default) with get(key)

- `get` now raises `KeyError` on a missing key; call `get_or` for a default
- migrated the 14 internal call sites
```
