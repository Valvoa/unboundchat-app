// SPDX-License-Identifier: MIT
/** Conservative import-surface ratchet; never executes relay modules. */
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import ts from "typescript";

type UnusedExport = { path: string; line: number; symbol: string };

// Imports count as consumers even when their local bindings are unused. Namespace
// imports, dynamic imports and export stars conservatively consume the whole
// target surface: computed property access can select any export. Qualified
// import types consume only the named export.
function unusedExports(
  sources: Map<string, string>,
  entries: Map<string, Set<string>>,
): UnusedExport[] {
  const options: ts.CompilerOptions = {
    target: ts.ScriptTarget.ESNext,
    module: ts.ModuleKind.ESNext,
    moduleResolution: ts.ModuleResolutionKind.Bundler,
    allowJs: true,
    noLib: true,
    noResolve: false,
    skipLibCheck: true,
  };
  const host = ts.createCompilerHost(options);
  host.fileExists = path => sources.has(path);
  host.readFile = path => sources.get(path);
  host.getSourceFile = (path, languageVersion) => {
    const text = sources.get(path);
    return text === undefined ? undefined : ts.createSourceFile(path, text, languageVersion, true);
  };
  host.directoryExists = path => [...sources.keys()].some(file => file.startsWith(`${path}/`));
  const program = ts.createProgram([...sources.keys()], options, host);
  const checker = program.getTypeChecker();
  const consumed = new Map<ts.Symbol, Set<string>>();
  function consume(specifier: ts.Node, names?: string[], excludeDefault = false) {
    const resolved = ts.isStringLiteralLike(specifier)
      ? ts.resolveModuleName(specifier.text, specifier.getSourceFile().fileName, options, host).resolvedModule : undefined;
    const target = resolved && program.getSourceFile(resolved.resolvedFileName);
    const module = checker.getSymbolAtLocation(specifier) ?? (target && checker.getSymbolAtLocation(target));
    if (!module) {
      if (ts.isStringLiteralLike(specifier) && specifier.text.startsWith(".") &&
          resolve(dirname(specifier.getSourceFile().fileName), specifier.text).includes("/relay/src/")) {
        throw Error(`unresolved_source_import ${specifier.getSourceFile().fileName}: ${specifier.text}`);
      }
      return;
    }
    const used = consumed.get(module) ?? new Set<string>();
    for (const name of names ?? checker.getExportsOfModule(module).map(symbol => symbol.name)) {
      if (!excludeDefault || name !== "default") used.add(name);
    }
    consumed.set(module, used);
  }
  function importLiteral(expression: ts.Expression, seen = new Set<ts.Node>()): ts.StringLiteralLike | undefined {
    if (seen.has(expression)) return undefined;
    seen.add(expression);
    if (ts.isStringLiteralLike(expression)) return expression;
    if (ts.isIdentifier(expression)) {
      const declaration = checker.getSymbolAtLocation(expression)?.valueDeclaration;
      if (declaration && ts.isVariableDeclaration(declaration) && declaration.initializer &&
          ts.isVariableDeclarationList(declaration.parent) && declaration.parent.flags & ts.NodeFlags.Const) {
        return importLiteral(declaration.initializer, seen);
      }
    }
    const url = ts.isPropertyAccessExpression(expression) && expression.name.text === "href"
      ? expression.expression : expression;
    if (ts.isNewExpression(url) && url.expression.getText() === "URL" &&
        url.arguments?.[1]?.getText() === "import.meta.url") {
      const path = url.arguments[0];
      if (path) return importLiteral(path, seen);
    }
    return undefined;
  }
  // Audited package/build-output loads in the qualification runner. Everything
  // else must resolve statically, including const-bound paths outside relay/.
  const artifactImports = new Set([
    "resolve(relay, 'node_modules/esbuild/lib/main.js')",
    "pathToFileURL(resolve(out, 'validated-caller.mjs'))",
    "resolve(relay, 'node_modules/ws/wrapper.mjs')",
  ]);
  for (const file of program.getSourceFiles()) {
    function visit(node: ts.Node): void {
      if (ts.isImportDeclaration(node)) {
        const clause = node.importClause;
        const bindings = clause?.namedBindings;
        if (bindings && ts.isNamespaceImport(bindings)) consume(node.moduleSpecifier);
        else consume(node.moduleSpecifier, [
          ...(clause?.name ? ["default"] : []),
          ...(bindings && ts.isNamedImports(bindings)
            ? bindings.elements.map(element => (element.propertyName ?? element.name).text) : []),
        ]);
      } else if (ts.isExportDeclaration(node) && node.moduleSpecifier) {
        consume(node.moduleSpecifier, node.exportClause && ts.isNamedExports(node.exportClause)
          ? node.exportClause.elements.map(element => (element.propertyName ?? element.name).text)
          : undefined, !node.exportClause);
      } else if (ts.isCallExpression(node) && (node.expression.kind === ts.SyntaxKind.ImportKeyword ||
          ts.isIdentifier(node.expression) && node.expression.text === "require")) {
        const argument = node.arguments[0];
        const literal = argument && importLiteral(argument);
        if (literal) consume(literal);
        else if (!file.fileName.endsWith("/relay/operator/run-a3-media-qualification.mjs") ||
            !argument || !artifactImports.has(argument.getText(file))) {
          throw Error(`nonliteral_source_import ${file.fileName}`);
        }
      } else if (ts.isImportTypeNode(node) && ts.isLiteralTypeNode(node.argument)) {
        let qualifier = node.qualifier;
        while (qualifier && ts.isQualifiedName(qualifier)) qualifier = qualifier.left;
        consume(node.argument.literal, qualifier ? [qualifier.text] : undefined);
      } else if (ts.isExternalModuleReference(node) && node.expression) {
        consume(node.expression);
      }
      ts.forEachChild(node, visit);
    }
    visit(file);
  }
  const result: UnusedExport[] = [];
  for (const file of program.getSourceFiles()) {
    if (!file.fileName.includes("/relay/src/") || !file.fileName.endsWith(".ts")) continue;
    const module = checker.getSymbolAtLocation(file);
    if (!module) continue;
    const used = consumed.get(module) ?? new Set<string>();
    for (const name of entries.get(file.fileName) ?? []) used.add(name);
    for (const symbol of checker.getExportsOfModule(module)) {
      if (used.has(symbol.name)) continue;
      // Re-exported symbols can be declared in a different file. Locate the
      // exposing export statement when there is no local declaration.
      const declaration = symbol.declarations?.find(node => node.getSourceFile() === file);
      const position = declaration?.getStart(file) ?? file.statements.find(node => ts.isExportDeclaration(node))?.getStart(file) ?? 0;
      result.push({ path: file.fileName, line: file.getLineAndCharacterOfPosition(position).line + 1, symbol: symbol.name });
    }
  }
  return result.sort((a, b) => a.path.localeCompare(b.path) || a.line - b.line || a.symbol.localeCompare(b.symbol));
}

function verifyCounter(): void {
  const root = "/fixture/relay/src/";
  const sources = new Map([
    [`${root}values.ts`, "export const named = 1, dead = 2; export type Shape = {}; export default 3;"],
    ["/fixture/relay/test/use.ts", 'import value, { named as alias } from "../src/values"; export type { Shape } from "../src/values";'],
    [`${root}entry.ts`, "export default {}; export class Bound {} export const stray = 1;"],
  ]);
  const entries = new Map([[`${root}entry.ts`, new Set(["default", "Bound"])]]);
  const actual = unusedExports(sources, entries).map(item => item.symbol).sort();
  if (JSON.stringify(actual) !== JSON.stringify(["dead", "stray"])) throw Error(`counter_fixture_failed ${actual}`);
  sources.set("/fixture/relay/test/use.ts", 'type Shape = import("../src/values").Shape;');
  if (unusedExports(sources, entries).filter(item => item.path.endsWith("values.ts")).length !== 3) {
    throw Error("counter_qualified_type_fixture_failed");
  }
  for (const source of [
    'import * as values from "../src/values";',
    'const values = import("../src/values");',
    'const path = "../src/values"; const values = import(path);',
    'const values = import(new URL("../src/values.ts", import.meta.url).href);',
    'const values = require("../src/values");',
    'type Values = typeof import("../src/values");',
    'export * as values from "../src/values";',
  ]) {
    sources.set("/fixture/relay/test/use.ts", source);
    if (unusedExports(sources, entries).some(item => item.path.endsWith("values.ts"))) throw Error("counter_namespace_fixture_failed");
  }
  sources.set("/fixture/relay/test/use.ts", 'export * from "../src/values";');
  const star = unusedExports(sources, entries).filter(item => item.path.endsWith("values.ts"));
  if (star.length !== 1 || star[0]?.symbol !== "default") throw Error("counter_star_default_fixture_failed");
}

function main(): void {
  verifyCounter();
  const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
  const paths = execFileSync("git", ["ls-files", "-z", "--cached", "--others", "--exclude-standard"], { cwd: root, encoding: "utf8" }).split("\0").filter(Boolean);
  const sources = new Map(paths.filter(path => /\.[cm]?[jt]sx?$/.test(path))
    .map(path => [resolve(root, path), readFileSync(resolve(root, path), "utf8")] as const)
    .filter(([path, text]) => path.startsWith(resolve(root, "relay") + "/") || text.includes("relay/src")));
  const entries = new Map<string, Set<string>>();
  for (const path of paths.filter(path => /(^|\/)wrangler[^/]*\.jsonc$/.test(path) && path.startsWith("relay/"))) {
    const parsed = ts.parseConfigFileTextToJson(path, readFileSync(resolve(root, path), "utf8"));
    if (parsed.error) throw Error(`invalid_wrangler_config ${path}`);
    const config = parsed.config;
    if (typeof config.main !== "string") continue;
    const entry = resolve(root, dirname(path), config.main);
    const names = entries.get(entry) ?? new Set<string>();
    names.add("default");
    for (const binding of config.durable_objects?.bindings ?? []) {
      if (!binding.script_name) names.add(binding.class_name);
    }
    entries.set(entry, names);
  }
  const unused = unusedExports(sources, entries);
  const baseline = JSON.parse(readFileSync(resolve(root, "relay/test/unused-exports-baseline.json"), "utf8")).unusedExports;
  if (!Number.isSafeInteger(baseline) || baseline < 0) throw Error("invalid_unused_exports_baseline");
  for (const item of unused) console.log(`${relative(root, item.path)}:${item.line} ${item.symbol}`);
  console.log(`unused_exports count=${unused.length} baseline=${baseline}`);
  if (unused.length > baseline) process.exitCode = 1;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) main();
