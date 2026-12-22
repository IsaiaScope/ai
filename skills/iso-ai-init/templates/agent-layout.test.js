// Tests for templates/agent-layout.js, on throwaway repos.

const assert = require("node:assert/strict");
const { test } = require("node:test");
const fs = require("node:fs");
const { join, dirname } = require("node:path");
const { tmpdir } = require("node:os");
const { spawnSync } = require("node:child_process");

const script = join(__dirname, "agent-layout.js");

const REGISTRATION =
  "# graphify\n- **graphify** (`.claude/skills/graphify/SKILL.md`) - any input to knowledge graph. Trigger: `/graphify`\nWhen the user types `/graphify`, use the installed graphify skill or instructions before doing anything else.\n";
const SECTION = "## graphify\n\nThis project has a knowledge graph.\n\n- query it first\n";

function repo(files = {}) {
  const root = fs.mkdtempSync(join(tmpdir(), "iso-agent-layout-"));
  for (const [path, content] of Object.entries(files)) {
    fs.mkdirSync(dirname(join(root, path)), { recursive: true });
    fs.writeFileSync(join(root, path), content);
  }
  return root;
}

const run = (root) => spawnSync("node", [script], { cwd: root, encoding: "utf8" });
const read = (root, path) => fs.readFileSync(join(root, path), "utf8");
const count = (text, needle) => text.split(needle).length - 1;

test("own text from both CLAUDE.md files lands in AGENTS.md once, before graphify", () => {
  const root = repo({
    "CLAUDE.md": `# Mine\n\nUse tabs.\n\n${SECTION}`,
    ".claude/CLAUDE.md": `${REGISTRATION}\n# Local\n\nNever push.\n`,
    "AGENTS.md": SECTION,
  });
  assert.equal(run(root).status, 0);
  const agents = read(root, "AGENTS.md");
  assert.equal(read(root, "CLAUDE.md"), "@AGENTS.md\n");
  assert.ok(!fs.existsSync(join(root, ".claude/CLAUDE.md")));
  assert.equal(count(agents, "Use tabs."), 1);
  assert.equal(count(agents, "Never push."), 1);
  assert.equal(count(agents, "## graphify"), 1);
  assert.ok(!agents.includes("# graphify\n- **graphify**"));
  // graphify replaces from its heading to the next "## ", so nothing of ours may follow it
  assert.ok(agents.indexOf("Never push.") < agents.indexOf("## graphify"));
  assert.ok(agents.indexOf("## Guides") < agents.indexOf("## graphify"));
});

test("a second run changes nothing, even after graphify writes into the pointer again", () => {
  const root = repo({ "CLAUDE.md": "Use tabs.\n", "AGENTS.md": SECTION });
  run(root);
  const first = read(root, "AGENTS.md");
  fs.appendFileSync(join(root, "CLAUDE.md"), `\n${SECTION}`);
  fs.writeFileSync(join(root, ".claude/CLAUDE.md"), REGISTRATION);
  assert.equal(run(root).status, 0);
  assert.equal(read(root, "AGENTS.md"), first);
  assert.equal(read(root, "CLAUDE.md"), "@AGENTS.md\n");
});

test("a symlink between CLAUDE.md and AGENTS.md keeps the content", () => {
  for (const [real, link] of [
    ["AGENTS.md", "CLAUDE.md"],
    ["CLAUDE.md", "AGENTS.md"],
  ]) {
    const root = repo({ [real]: "Use tabs.\n" });
    fs.symlinkSync(real, join(root, link));
    assert.equal(run(root).status, 0);
    assert.ok(!fs.lstatSync(join(root, "AGENTS.md")).isSymbolicLink(), `${link} -> ${real}`);
    assert.equal(count(read(root, "AGENTS.md"), "Use tabs."), 1);
    assert.equal(read(root, "CLAUDE.md"), "@AGENTS.md\n");
  }
});

test("creates the guide skeleton and ignore lines, leaving existing guides alone", () => {
  const root = repo({ "docs/guides/tooling.md": "mine\n", ".gitignore": "node_modules" });
  run(root);
  assert.equal(read(root, "docs/guides/tooling.md"), "mine\n");
  assert.ok(fs.existsSync(join(root, "docs/agents/README.md")));
  assert.deepEqual(read(root, ".gitignore").split("\n"), [
    "node_modules",
    ".claude/*.local.json",
    ".superpowers/",
    ".worktrees",
    "._*",
    "",
  ]);
});

test("moves .agents/skills into .claude/skills, including npx-style per-skill links", () => {
  const root = repo({ ".agents/skills/a/SKILL.md": "a\n", ".agents/skills/b/SKILL.md": "b\n" });
  fs.mkdirSync(join(root, ".claude/skills"), { recursive: true });
  fs.symlinkSync("../../.agents/skills/a", join(root, ".claude/skills/a"));
  assert.equal(run(root).status, 0);
  assert.equal(fs.readlinkSync(join(root, ".agents/skills")), "../.claude/skills");
  assert.ok(!fs.lstatSync(join(root, ".claude/skills/a")).isSymbolicLink());
  assert.equal(read(root, ".agents/skills/a/SKILL.md"), "a\n");
  assert.equal(read(root, ".agents/skills/b/SKILL.md"), "b\n");
});

test("flips a .claude/skills that links to .agents/skills", () => {
  const root = repo({ ".agents/skills/a/SKILL.md": "a\n" });
  fs.mkdirSync(join(root, ".claude"));
  fs.symlinkSync("../.agents/skills", join(root, ".claude/skills"));
  assert.equal(run(root).status, 0);
  assert.ok(!fs.lstatSync(join(root, ".claude/skills")).isSymbolicLink());
  assert.equal(read(root, ".agents/skills/a/SKILL.md"), "a\n");
});

test("a skill name clash stops and overwrites nothing", () => {
  const root = repo({
    ".agents/skills/a/SKILL.md": "agents\n",
    ".agents/skills/b/SKILL.md": "b\n",
    ".claude/skills/a/SKILL.md": "claude\n",
  });
  const result = run(root);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /both .*: a/);
  assert.equal(read(root, ".agents/skills/a/SKILL.md"), "agents\n");
  assert.equal(read(root, ".agents/skills/b/SKILL.md"), "b\n");
  assert.equal(read(root, ".claude/skills/a/SKILL.md"), "claude\n");
});
