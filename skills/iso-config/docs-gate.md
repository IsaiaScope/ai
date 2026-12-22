# The documentation gate

The project the run is in decides how its code and plans are written: its agent
instructions, glossary, ADRs, guides and package READMEs. Passing tests is not
compliance. `/iso-plan` and `/iso-write` both pass this gate before they report
a finished result.

**The documents outrank the plan, the spec and your own habits.** Code in a plan
is a draft until it matches them. Where a plan and a document disagree, or a
document leaves the decision open, ask with `AskUserQuestion`; a departure the
user accepts is written down as `waived by user:` with their reason, and an ADR
it overturns is updated or superseded in the same run.

## 1. Scope

`plan.sh docs <plan>` / `write.sh docs <plan>` prints every document in scope,
each with its first heading: instruction files, `CONTEXT.md`, every ADR, every
guide under `docs/`, and the instruction files and READMEs above each file the
plan names or the tree has changed. The list comes from the repository, so it is
complete; do not trim it from memory.

## 2. Read

Read each document that bears on the change **whole**. A grep that lands on a
heading misses the rule in the paragraph under it. The title decides whether an
ADR bears on the change; when the title leaves doubt, open it. Also read the
installed framework's bundled docs when the change uses that framework, and look
at two or three existing files of the same kind as each one you will write:
match how this project does it.

## 3. Record

The plan carries this section. Every listed path appears in it, in backticks.

```markdown
## Documentation checked

- `docs/guides/conventions.md` — applied: constants sit in the owner's nested object (tasks 1, 4)
  > Constants are one nested object per owner
- `docs/adr/0007-images-through-the-api.md` — applied: the upload goes through the API (task 3)
  > A signed link is the only way an App reads a stored picture.
- Not applicable: `docs/adr/0002-redis.md`, `docs/guides/vps-backups.md` — no cache or server work in this change
```

- An **applied** entry says what the document changed in this work, and quotes
  at least one of its rules on `>` lines, copied exactly. One quote per line;
  quote each rule that shaped a task.
- A **Not applicable** entry lists paths and one real reason. Group paths only
  when the same reason is true of each. Instruction files and `CONTEXT.md`
  always apply.
- The check reads the quotes against the files. It cannot judge the code; step 4
  does.

## 4. Fresh review

The author reads their own work as compliant, so someone else checks it.
Dispatch **one fresh subagent** (never a fork: it would inherit the reasoning
under review) with:

- the artefact: the plan file (`/iso-plan`), or `git diff HEAD` plus the new
  untracked files (`/iso-write`);
- the paths marked applied, and the full list from step 1;
- this task: "Find every place this breaks a rule in these documents, or does
  something differently from how existing code of the same kind in this
  repository does it. Open the documents yourself, including any you think were
  wrongly marked not applicable. For each finding give the file and line, the
  document, the exact rule quoted, and the fix. Report no style preference that
  no document or existing pattern supports."

Where the harness has no subagents, do the same pass yourself after rereading
the applied documents, and say so on the `Reviewer:` line.

Fix every finding (test-first when behaviour changes), then record it:

```markdown
## Compliance review

Reviewer: fresh subagent

- [x] `upload.ts:14` literal path; conventions.md, "A path is never a string literal"; fixed
- [x] `form.tsx:30` bare useForm; waived by user: third-party widget owns the form
```

With nothing found, write `No violations found.` under the `Reviewer:` line. A
finding stays `- [ ]` until it is fixed or the user waives it.

## 5. Check

`plan.sh docs-check <plan>` verifies the record (`/iso-plan`).
`write.sh stamp <plan>` verifies the record against the files actually changed
and the review, and only then writes the `**Status:** implemented` line
(`/iso-write`). Each prints one line per problem. Fix the cause: read the missed
document, repair the code. A quote picked to satisfy the check, or a document
moved to "Not applicable" to silence it, is the failure this gate exists to stop.
