// SPDX-License-Identifier: MIT
/** Pinned pre-split registrations: selectors must form a disjoint exact union. */
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import ts from "typescript";

export function registrations(source: string): string[] {
  const file = ts.createSourceFile("fixture.ts", source, ts.ScriptTarget.Latest, true);
  const result: string[] = [];
  function visit(node: ts.Node, suites: string[]) {
    if (ts.isExpressionStatement(node) && ts.isCallExpression(node.expression)) {
      const expression = node.expression;
      const callee = expression.expression.getText(file);
      if (/^(it|test)(\.|$)/.test(callee)) {
        result.push(createHash("sha256").update(JSON.stringify(suites) + node.getText(file)).digest("hex"));
        return;
      }
      if (callee === "describe") {
        const name = expression.arguments[0]?.getText(file) ?? "";
        for (const argument of expression.arguments.slice(1)) visit(argument, [...suites, name]);
        return;
      }
    }
    ts.forEachChild(node, (child) => visit(child, suites));
  }
  visit(file, []);
  return result;
}

export function checkGroups(root: string): void {
  const groups: {
    suite: string; selectors: string[]; registrations: string[];
    source?: string; sourceSha256?: string; parts?: string[];
  }[] =
    JSON.parse(readFileSync(resolve(root, "test/fixture-groups.json"), "utf8"));
  const selectors = new Set<string>();
  for (const group of groups) {
    const actual: string[] = [];
    const parts: string[] = [];
    for (const selector of group.selectors) {
      if (selectors.has(selector)) throw Error(`duplicate_fixture_selector ${selector}`);
      selectors.add(selector);
      const source = readFileSync(resolve(root, selector), "utf8");
      if (group.source) {
        const file = ts.createSourceFile(selector, source, ts.ScriptTarget.Latest, true);
        const [import_, statement] = file.statements;
        if (file.statements.length !== 2 || !import_ || !ts.isImportDeclaration(import_) ||
            import_.getText(file) !== 'import { retentionInvariantWalk } from "./retention-invariant-walk";' ||
            !statement || !ts.isExpressionStatement(statement) || !ts.isCallExpression(statement.expression)) {
          throw Error(`invalid_invariant_fixture_selector ${selector}`);
        }
        const call = statement.expression;
        const part = call.arguments[3];
        if (call.expression.getText(file) !== "retentionInvariantWalk" || call.arguments.length !== 4 ||
            JSON.stringify(call.arguments.slice(0, 3).map(argument => argument.getText(file))) !==
              JSON.stringify(["undefined", "true", "undefined"]) || !part || !ts.isStringLiteral(part)) {
          throw Error(`invalid_invariant_fixture_selector ${selector}`);
        }
        parts.push(part.text);
        continue;
      }
      const found = registrations(source);
      if (!found.length) throw Error(`empty_fixture_selector ${selector}`);
      actual.push(...found);
    }
    if (group.source) {
      const source = readFileSync(resolve(root, group.source), "utf8");
      if (createHash("sha256").update(source).digest("hex") !== group.sourceSha256 ||
          JSON.stringify(parts.sort()) !== JSON.stringify([...(group.parts ?? [])].sort()) ||
          new Set(parts).size !== parts.length) {
        throw Error(`fixture_group_union_mismatch ${group.suite}`);
      }
      actual.push(...registrations(source));
    }
    const expected = [...group.registrations].sort();
    if (JSON.stringify(actual.sort()) !== JSON.stringify(expected) ||
        new Set(actual).size !== actual.length) {
      throw Error(`fixture_group_union_mismatch ${group.suite}`);
    }
    console.log(`fixture_group_union_ok suite=${group.suite} selectors=${group.selectors.length} registrations=${actual.length}`);
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  checkGroups(resolve(dirname(fileURLToPath(import.meta.url)), ".."));
}
