// Tests for templates/graphify-init.sh with stubbed uv, graphify and npx, in a
// throwaway HOME and repo. Nothing on the real machine is touched.

const assert = require("node:assert/strict");
const { test } = require("node:test");
const fs = require("node:fs");
const { join, dirname } = require("node:path");
const { tmpdir } = require("node:os");
const { spawnSync } = require("node:child_process");

const script = join(__dirname, "graphify-init.sh");

const GRAPHIFY = `#!/usr/bin/env bash
case "$1 $2" in
  "--version ") echo "graphify 9.9.9" ;;
  "install --platform")
    dir="$HOME/.$3/skills/graphify"; mkdir -p "$dir"
    echo new > "$dir/SKILL.md"; echo 9.9.9 > "$dir/.graphify_version"
    [ "$3" = claude ] && echo rewritten > "$HOME/.claude/CLAUDE.md" ;;
  "hook install")
    mkdir -p .githooks
    printf '#!/bin/sh\\n# graphify-hook-start\\nx\\n# graphify-hook-end\\n' > .githooks/post-commit
    printf '#!/bin/sh\\necho mine\\n# graphify-checkout-hook-start\\nx\\n# graphify-checkout-hook-end\\n' > .githooks/post-checkout
    git config core.hooksPath .githooks ;;
esac
exit 0
`;

function write(path, content, mode) {
  fs.mkdirSync(dirname(path), { recursive: true });
  fs.writeFileSync(path, content, mode ? { mode } : undefined);
}

test("ignores graphify-only hooks and the codex copy, refreshes a stale global skill", () => {
  const root = fs.mkdtempSync(join(tmpdir(), "iso-graphify-init-"));
  const home = join(root, "home");
  const dir = join(root, "repo");
  const bin = join(root, "bin");
  write(join(bin, "uv"), "#!/bin/sh\nexit 0\n", 0o755);
  write(join(bin, "npx"), "#!/bin/sh\nexit 0\n", 0o755);
  write(join(bin, "graphify"), GRAPHIFY, 0o755);
  write(join(home, ".agents/skills/graphify/SKILL.md"), "old\n");
  fs.mkdirSync(join(home, ".claude/skills"), { recursive: true });
  fs.symlinkSync("../../.agents/skills/graphify", join(home, ".claude/skills/graphify"));
  write(join(home, ".claude/CLAUDE.md"), "# graphify\nmy own line\n");
  fs.mkdirSync(dir);
  spawnSync("git", ["init", "-q"], { cwd: dir });

  const run = () =>
    spawnSync("bash", [script], {
      cwd: dir,
      encoding: "utf8",
      env: { PATH: `${bin}:/usr/bin:/bin`, HOME: home },
    });
  const first = run();
  assert.equal(first.status, 0, first.stderr);

  const ignored = fs.readFileSync(join(dir, ".gitignore"), "utf8").split("\n");
  assert.ok(ignored.includes(".codex/skills/graphify/"));
  assert.ok(ignored.includes(".githooks/post-commit"));
  assert.ok(!ignored.includes(".githooks/post-checkout"), "a hand-written hook stays tracked");

  const skill = join(home, ".claude/skills/graphify");
  assert.ok(!fs.lstatSync(skill).isSymbolicLink());
  assert.equal(fs.readFileSync(join(skill, "SKILL.md"), "utf8"), "new\n");
  assert.equal(
    fs.readFileSync(join(home, ".claude/CLAUDE.md"), "utf8"),
    "# graphify\nmy own line\n"
  );
  const backup = fs
    .readdirSync(join(home, ".agents"))
    .find((n) => n.startsWith("graphify-skill.bak-"));
  assert.equal(fs.readFileSync(join(home, ".agents", backup, "SKILL.md"), "utf8"), "old\n");

  assert.doesNotMatch(run().stdout, /global skill/, "a current skill is left alone");
});
