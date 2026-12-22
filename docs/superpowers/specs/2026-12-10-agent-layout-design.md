# iso-ai-init: shared agent layout

## Intent

A repo set up by `iso-ai-init` should have the agent layout `allonfire` has: one
instruction file that every coding agent reads, one skills folder, and detail
kept in guides that are read on demand.

Today it leaves graphify text in `CLAUDE.md`, `AGENTS.md` and
`.claude/CLAUDE.md`, a Codex skill copy that git does not ignore, and graphify
hooks holding a machine path inside a tracked `.githooks/`.

## Goals

- `AGENTS.md` is the only instruction file. `CLAUDE.md` is only `@AGENTS.md`.
- Skills live in `.claude/skills/`; `.agents/skills` is a symlink to it.
- A guide skeleton: `docs/guides/`, `docs/agents/`, and a table in `AGENTS.md`.
- The global graphify skill matches the installed CLI.
- Re-running is safe and changes nothing the second time.

## Non-goals

- MCP mirror files (`.mcp.json`, `.codex/config.toml`, `opencode.json`).
- Stack rules, impeccable, framework skills, `skills-lock.json`.
- Changes to `iso-init-repo`.

Anti-goal: losing a line a person wrote in an existing instruction file.

## Approaches

1. **A deterministic step in the runner (chosen).** A new
   `templates/agent-layout.js` runs after graphify and tidies what is there.
   It follows the skill's existing design and can be tested.
2. Prose in `SKILL.md` telling the agent to move the files. Different result
   each run, and no test can hold it.
3. Templates written only when a file is missing. Leaves existing repos as
   they are, which misses the point.

## Design

### New step `agent-layout` (repo scope, after `graphify`)

**Instructions.** Take `CLAUDE.md` and `.claude/CLAUDE.md`. Drop the blocks
graphify generated. Append whatever remains to `AGENTS.md`, unless it is
already there. Write `CLAUDE.md` as `@AGENTS.md` and delete
`.claude/CLAUDE.md`. If `CLAUDE.md` is a symlink to `AGENTS.md`, replace the
link with the pointer and leave `AGENTS.md` alone. `AGENTS.md` ends with one
`## graphify` section.

It runs after graphify on every run because graphify 0.9.129 writes its section
into any `CLAUDE.md` that exists, the pointer included.

**Skills.** Create `.claude/skills/` and the `.agents/skills` symlink. If
`.agents/skills` is a real folder, move its skills into `.claude/skills/`. On a
name clash, stop and report it; overwrite nothing.

**Guides.** When missing, create:

- `docs/guides/tooling.md`: the layout rules above, so the table has one real
  row.
- `docs/agents/README.md`: one line, so git keeps the folder.
- In `AGENTS.md`: "Before touching an area, read its guide", the guide table,
  and "A new rule goes in its guide; this file gains a line only when every
  edit needs it."

Existing guides and an existing table are left as they are.

**Ignore lines.** `.claude/*.local.json`, `.superpowers/`, `.worktrees`, `._*`.

### Fixes in `graphify-init.sh`

- Ignore `.codex/skills/graphify/`.
- After `graphify hook install`, ignore a hook file only when it is untracked
  and holds nothing but graphify's own block. A hook a person wrote stays
  tracked.
- When the global skill's `.graphify_version` differs from the CLI's, run
  `graphify install` for `claude` and `codex`. The installer rewrites the
  `/graphify` line in `~/.claude/CLAUDE.md`, so save that file and restore it.
- If the global skill is an old `npx skills` copy (no `.graphify_version`),
  move it aside first.

### Elsewhere in the `ai` repo

- `scripts/install.js`: drop the `safishamsi/graphify` pack, which installed
  the stale copy. Update the pack list in `AGENTS.md`.
- `iso-ai-init/SKILL.md`: describe the new step. Suggest
  `/setup-matt-pocock-skills` when `docs/agents/issue-tracker.md` is missing,
  not when the folder is.

## Checks

A node test beside the other `iso-ai-init` tests, on a temporary repo:

- own text in both `CLAUDE.md` files ends up in `AGENTS.md`, once;
- a second run changes nothing;
- a skill name clash stops without overwriting.

Then run `/iso-ai-init` on `sae-audio-devices` and read the diff.

## Left to the builder

Wording of the templates, and making sure the test is in `test.command`.
