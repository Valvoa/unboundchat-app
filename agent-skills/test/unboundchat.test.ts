// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

const root = join(import.meta.dir, "../unboundchat");
const skill = readFileSync(join(root, "SKILL.md"), "utf8");
// Mirror Hermes' frontmatter envelope, not a new YAML subset. The optional
// parity check below runs the stock Python functions against the same cases.
function frontmatter(text: string): Record<string, unknown> {
  text = text.replace(/^\uFEFF+/, "");
  const closing = text.startsWith("---") ? /\n---\s*\n/.exec(text.slice(3)) : null;
  if (!closing) return {};
  try {
    const parsed = Bun.YAML.parse(text.slice(3, closing.index + 3));
    return parsed !== null && typeof parsed === "object" && !Array.isArray(parsed)
      ? parsed as Record<string, unknown> : {};
  } catch { return {}; }
}
function validName(value: unknown): boolean {
  if (typeof value !== "string") return false;
  const name = value.trim().toLowerCase();
  return /^[a-z][a-z0-9_-]*$/.test(name)
    && !["skill", "readme", "index", "unnamed-skill"].includes(name);
}
function publishable(text: string): boolean {
  const fm = frontmatter(text);
  return validName(fm.name) && typeof fm.description === "string"
    && fm.description.trim().length > 0;
}
const valid = ["unboundchat", "a_b-2", " Mixed-Case ", "a".repeat(100)];
const invalid = [null, 12, [], "", "SKILL", "readme", "index", "unnamed-skill",
  "../escape", "a/b", "a\\b", "has space", "has.dot", "1name", "-name", "a:b"];
const documents = [skill, "\uFEFF" + skill,
  "# Missing frontmatter\n", "---\nname: open\n", "---\n: : invalid{{\n---\n",
  "---\n- a\n- b\n---\n", "---\nname: sample\nmetadata:\n  hermes:\n    tags: [a, b]\n---\nBody\n"];

test("published skill has stock frontmatter and required fields", () => {
  expect(publishable(skill)).toBe(true);
  expect(frontmatter(skill).name).toBe("unboundchat");
  expect(skill.startsWith("---\n")).toBe(true);
  expect(publishable("---\nname: sample\n---\n")).toBe(false);
  expect(publishable("---\ndescription: Fine\n---\n")).toBe(false);
  expect(publishable("---\nname: sample\ndescription: 123\n---\n")).toBe(false);
  expect(publishable("---\nname: sample\ndescription: ''\n---\n")).toBe(false);
});
test("stock name rules and malformed frontmatter", () => {
  for (const name of valid) expect(validName(name)).toBe(true);
  for (const name of invalid) expect(validName(name)).toBe(false);
  for (const text of documents.slice(2, 6)) expect(frontmatter(text)).toEqual({});
  expect(frontmatter(documents[1])).toEqual(frontmatter(skill));
  expect(frontmatter(documents[6]).metadata).toEqual({ hermes: { tags: ["a", "b"] } });
});
const limits = { files: 50, single: 256 * 1024, total: 5120 * 1024 };
function fits(sizes: number[]): boolean {
  return sizes.length <= limits.files && sizes.every(size => size <= limits.single)
    && sizes.reduce((a, b) => a + b, 0) <= limits.total;
}
test("package stays within stock scan limits and contains only instructions", () => {
  const files = readdirSync(root, { recursive: true }).map(String)
    .filter(file => statSync(join(root, file)).isFile());
  expect(files.sort()).toEqual(["README.md", "SKILL.md"]);
  expect(fits(files.map(file => statSync(join(root, file)).size))).toBe(true);
  for (const file of files) expect(statSync(join(root, file)).mode & 0o111).toBe(0);
  expect(fits(Array(50).fill(1))).toBe(true);
  expect(fits(Array(51).fill(1))).toBe(false);
  expect(fits([limits.single])).toBe(true);
  expect(fits([limits.single + 1])).toBe(false);
  expect(fits(Array(20).fill(limits.single))).toBe(true);
  expect(fits([...Array(20).fill(limits.single), 1])).toBe(false);
});
test("health example is one JSON line with only public, typed fields", () => {
  const line = skill.split("\n").find(line => line.startsWith("UNBOUNDCHAT_HEALTH v1 {"));
  expect(line).toBeDefined();
  const data = JSON.parse(line!.slice("UNBOUNDCHAT_HEALTH v1 ".length));
  expect(data).toEqual({ disk: { free_bytes: null, total_bytes: null },
    memory: { available_bytes: null, total_bytes: null },
    hermes: { version: null, update_available: null }, gateway: { state: "unknown", relay: "unknown" } });
});

test.skipIf(!process.env.HERMES_SOURCE_ROOT)("matches real stock parsers, name rules and scan limits", () => {
  const python = process.env.HERMES_PYTHON ?? "python3";
  const probe = String.raw`
import ast, json, pathlib, re, sys
sys.path.insert(0, sys.argv[1])
import hermes_yaml as yaml
root = pathlib.Path(sys.argv[1])
ns = {"re": re, "yaml": yaml}
# Extract only pure functions/constants. Importing the CLI can create state.
for file, names in [
    ("hermes_cli/skills_hub.py", {"_VALID_NAME_RE", "_read_frontmatter", "_is_valid_installed_skill_name"}),
    ("tools/skills_hub_models.py", {"_parse_frontmatter"}),
    ("tools/skills_guard.py", {"MAX_FILE_COUNT", "MAX_TOTAL_SIZE_KB", "MAX_SINGLE_FILE_KB"})]:
    nodes = []
    for node in ast.parse((root / file).read_text()).body:
        assigned = {n.id for n in ast.walk(node) if isinstance(n, ast.Name) and isinstance(n.ctx, ast.Store)} if isinstance(node, ast.Assign) else set()
        if getattr(node, "name", None) in names or assigned & names:
            nodes.append(node)
    exec(compile(ast.Module(body=nodes, type_ignores=[]), file, "exec"), ns)
payload = json.load(sys.stdin)
print(json.dumps({"frontmatter": [ns["_parse_frontmatter"](s) for s in payload["documents"]],
    "cli": ns["_read_frontmatter"](payload["documents"][0]),
    "names": [ns["_is_valid_installed_skill_name"](n) for n in payload["names"]],
    "limits": [ns[n] for n in ["MAX_FILE_COUNT", "MAX_SINGLE_FILE_KB", "MAX_TOTAL_SIZE_KB"]]}))
`;
  const result = Bun.spawnSync([python, "-B", "-c", probe, process.env.HERMES_SOURCE_ROOT!], {
    stdin: new TextEncoder().encode(JSON.stringify({ documents, names: [...valid, ...invalid] })),
    env: { ...process.env, PYTHONDONTWRITEBYTECODE: "1" }, timeout: 10000,
  });
  expect(result.exitCode, result.stderr.toString()).toBe(0);
  const stock = JSON.parse(result.stdout.toString());
  expect(stock.frontmatter).toEqual(documents.map(frontmatter));
  expect(stock.cli).toEqual(frontmatter(skill));
  expect(stock.names).toEqual([...valid, ...invalid].map(validName));
  expect(stock.limits).toEqual([limits.files, limits.single / 1024, limits.total / 1024]);
});
