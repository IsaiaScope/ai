#!/usr/bin/env node
//
// agent-layout.js — one agent layout for every agent, run in the repo root.
//
// AGENTS.md holds the instructions and CLAUDE.md only points at it, skills live
// in .claude/skills with .agents/skills linking there, and detail goes in guides.
// Runs after graphify-init.sh on every init: graphify writes its section into any
// CLAUDE.md that exists, the pointer included. Safe to re-run.

const fs = require("node:fs");
const { join } = require("node:path");

const POINTER = "@AGENTS.md\n";
const GRAPHIFY_HEADING = /^## graphify[ \t]*$/m;

const TOOLING = `# Tooling

## Any coding agent

Shared instructions go in \`AGENTS.md\`; each \`CLAUDE.md\` beside one is only
\`@AGENTS.md\`. Skills live in \`.claude/skills/\`; \`.agents/skills\` is a symlink to
it, where Codex and other agents look. Only Claude Code reads
\`.claude/settings.json\` and \`.claude/agents/\`.
`;

const GUIDES = `## Guides

Before touching an area, read its guide. A new rule goes in its guide; this
file gains a line only when every edit needs it.

| When you work on | Read |
|---|---|
| agent files, skills, MCP | \`docs/guides/tooling.md\` |
`;

const lstat = (path) => fs.lstatSync(path, { throwIfNoEntry: false });
const read = (path) => (fs.existsSync(path) ? fs.readFileSync(path, "utf8") : "");
const realpath = (path) => (fs.existsSync(path) ? fs.realpathSync(path) : "");

// Never write through a symlink: it would land in the link's target.
function replaceFile(path, content) {
  fs.rmSync(path, { force: true });
  fs.writeFileSync(path, content);
}

// The registration is three known lines. The section is graphify's own: its
// installer replaces it wholesale, so an H1 or H2 is where a person's text starts.
function stripGraphify(text) {
  const kept = [];
  let inSection = false;
  for (const line of text.split("\n")) {
    if (/^#{1,2} /.test(line)) {
      inSection = GRAPHIFY_HEADING.test(line);
    }
    if (inSection || line === "# graphify" || line.trim() === "@AGENTS.md") {
      continue;
    }
    if (line.startsWith("- **graphify** (") || line.startsWith("When the user types `/graphify`")) {
      continue;
    }
    kept.push(line);
  }
  return kept.join("\n").trim();
}

// graphify replaces from its heading to the next "## ", so additions go above it.
function insert(agents, block) {
  const at = agents.search(GRAPHIFY_HEADING);
  const head = (at < 0 ? agents : agents.slice(0, at)).trimEnd();
  const tail = at < 0 ? "" : agents.slice(at).trim();
  return `${[head, block.trim(), tail].filter(Boolean).join("\n\n")}\n`;
}

function instructions() {
  const sources = ["CLAUDE.md", ".claude/CLAUDE.md"];
  const linked = sources.map(realpath).filter(Boolean);
  if (lstat("AGENTS.md")?.isSymbolicLink() && linked.includes(realpath("AGENTS.md"))) {
    replaceFile("AGENTS.md", read("AGENTS.md"));
  }

  let agents = read("AGENTS.md");
  for (const source of sources) {
    if (realpath(source) === realpath("AGENTS.md")) {
      continue;
    }
    const own = stripGraphify(read(source));
    // AGENTS.md without a graphify section keeps the one CLAUDE.md has.
    if (!GRAPHIFY_HEADING.test(agents) && GRAPHIFY_HEADING.test(read(source))) {
      agents = `${[agents.trim(), read(source).slice(read(source).search(GRAPHIFY_HEADING)).trim()].filter(Boolean).join("\n\n")}\n`;
    }
    if (own && !agents.includes(own)) {
      agents = insert(agents, own);
    }
  }
  if (!/^## Guides[ \t]*$/m.test(agents)) {
    agents = insert(agents, GUIDES);
  }

  if (agents !== read("AGENTS.md")) {
    fs.writeFileSync("AGENTS.md", agents);
  }
  replaceFile("CLAUDE.md", POINTER);
  fs.rmSync(".claude/CLAUDE.md", { force: true });
}

function skills() {
  const shared = ".claude/skills";
  const link = ".agents/skills";
  fs.mkdirSync(".claude", { recursive: true });
  fs.mkdirSync(".agents", { recursive: true });

  if (lstat(link)?.isDirectory()) {
    if (lstat(shared)?.isSymbolicLink() && realpath(shared) === realpath(link)) {
      fs.unlinkSync(shared); // rmSync refuses a link to a directory
    }
    fs.mkdirSync(shared, { recursive: true });
    // exFAT drives carry a ._ sidecar beside every file; it is not a skill.
    const names = fs
      .readdirSync(link)
      .filter((name) => !name.startsWith("._") && name !== ".DS_Store");
    // npx skills leaves .claude/skills/<name> linking to the .agents copy.
    const isBackLink = (name) =>
      lstat(join(shared, name))?.isSymbolicLink() &&
      realpath(join(shared, name)) === realpath(join(link, name));
    const clashes = names.filter((name) => lstat(join(shared, name)) && !isBackLink(name));
    if (clashes.length) {
      throw new Error(
        `in both ${shared} and ${link}: ${clashes.join(", ")}. Keep one of each, then re-run.`
      );
    }
    for (const name of names) {
      if (lstat(join(shared, name))) {
        fs.unlinkSync(join(shared, name));
      }
      fs.renameSync(join(link, name), join(shared, name));
    }
    fs.rmSync(link, { recursive: true });
  }

  fs.mkdirSync(shared, { recursive: true });
  if (!lstat(link)) {
    fs.symlinkSync("../.claude/skills", link);
  }
}

function guides() {
  fs.mkdirSync("docs/guides", { recursive: true });
  fs.mkdirSync("docs/agents", { recursive: true });
  if (!fs.existsSync("docs/guides/tooling.md")) {
    fs.writeFileSync("docs/guides/tooling.md", TOOLING);
  }
  if (!fs.readdirSync("docs/agents").some((name) => !name.startsWith("."))) {
    fs.writeFileSync("docs/agents/README.md", "Per-repo setup that agent skills read.\n");
  }
}

function ignoreLines() {
  const current = read(".gitignore");
  const have = new Set(current.split("\n"));
  const missing = [".claude/*.local.json", ".superpowers/", ".worktrees", "._*"].filter(
    (line) => !have.has(line)
  );
  if (!missing.length) {
    return;
  }
  const gap = current && !current.endsWith("\n") ? "\n" : "";
  fs.writeFileSync(".gitignore", `${current}${gap}${missing.join("\n")}\n`);
}

try {
  skills();
  instructions();
  guides();
  ignoreLines();
  console.log("agent-layout: AGENTS.md + CLAUDE.md pointer, .agents/skills link, guide skeleton");
} catch (error) {
  console.error(`agent-layout: ${error.message}`);
  process.exit(1);
}
