// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";

const migrationsDir = new URL("../../migrations/", import.meta.url);
const migrationNamePattern = /^(\d{8,14})_.*\.sql$/;

// Files before this cutoff are historical and already deployed. They must
// never be edited merely to retrofit this rule.
const TRANSACTION_RULE_CUTOFF = 20260731000000n;

const IMMUTABLE_LOCK_TIMEOUT_MIGRATION =
  "20260803120000_hoist_sync_rls_helpers.sql";
const IMMUTABLE_LEADING_LOCK_TIMEOUT = "SET lock_timeout = '5s';";

const PUBLIC_EXECUTE_WINDOW_REASON =
  "Management API autocommit can otherwise expose a PUBLIC-EXECUTE deploy window";

interface ScanResult {
  statements: string[];
  errors: string[];
}

function maskedCharacter(character: string): string {
  return character === "\n" || character === "\r" ? character : " ";
}

/**
 * Splits top-level SQL statements while masking comments, quoted strings and
 * dollar-quoted bodies. In particular, BEGIN/COMMIT and security statements
 * inside PL/pgSQL or scheduled SQL bodies must not look like migration-level
 * statements.
 */
function scanTopLevelStatements(sql: string): ScanResult {
  const statements: string[] = [];
  const errors: string[] = [];
  let current = "";
  let state:
    | "normal"
    | "line-comment"
    | "block-comment"
    | "single-quote"
    | "double-quote"
    | "dollar-quote" = "normal";
  let blockCommentDepth = 0;
  let dollarDelimiter = "";

  for (let index = 0; index < sql.length; index++) {
    const character = sql[index];
    const next = sql[index + 1] ?? "";

    if (state === "line-comment") {
      current += maskedCharacter(character);
      if (character === "\n") state = "normal";
      continue;
    }

    if (state === "block-comment") {
      if (character === "/" && next === "*") {
        current += "  ";
        blockCommentDepth++;
        index++;
      } else if (character === "*" && next === "/") {
        current += "  ";
        blockCommentDepth--;
        index++;
        if (blockCommentDepth === 0) state = "normal";
      } else {
        current += maskedCharacter(character);
      }
      continue;
    }

    if (state === "single-quote") {
      current += maskedCharacter(character);
      if (character === "'" && next === "'") {
        current += " ";
        index++;
      } else if (character === "\\" && next !== "") {
        current += maskedCharacter(next);
        index++;
      } else if (character === "'") {
        state = "normal";
      }
      continue;
    }

    if (state === "double-quote") {
      current += maskedCharacter(character);
      if (character === '"' && next === '"') {
        current += " ";
        index++;
      } else if (character === '"') {
        state = "normal";
      }
      continue;
    }

    if (state === "dollar-quote") {
      if (sql.startsWith(dollarDelimiter, index)) {
        current += " ".repeat(dollarDelimiter.length);
        index += dollarDelimiter.length - 1;
        state = "normal";
      } else {
        current += maskedCharacter(character);
      }
      continue;
    }

    if (character === "-" && next === "-") {
      current += "  ";
      index++;
      state = "line-comment";
      continue;
    }
    if (character === "/" && next === "*") {
      current += "  ";
      index++;
      blockCommentDepth = 1;
      state = "block-comment";
      continue;
    }
    if (character === "'") {
      current += " ";
      state = "single-quote";
      continue;
    }
    if (character === '"') {
      current += " ";
      state = "double-quote";
      continue;
    }
    if (character === "$") {
      const delimiter = sql.slice(index).match(
        /^\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$/,
      )?.[0];
      if (delimiter !== undefined) {
        dollarDelimiter = delimiter;
        current += " ".repeat(delimiter.length);
        index += delimiter.length - 1;
        state = "dollar-quote";
        continue;
      }
    }

    current += character;
    if (character === ";") {
      if (current.trim() !== "") statements.push(current.trim());
      current = "";
    }
  }

  if (current.trim() !== "") statements.push(current.trim());
  if (state === "block-comment") errors.push("unterminated block comment");
  if (state === "single-quote") {
    errors.push("unterminated single-quoted string");
  }
  if (state === "double-quote") errors.push("unterminated quoted identifier");
  if (state === "dollar-quote") {
    errors.push(`unterminated dollar-quoted body (${dollarDelimiter})`);
  }

  return { statements, errors };
}

function statementSummary(statement: string | undefined): string {
  if (statement === undefined) return "<no statement>";
  const compact = statement.replaceAll(/\s+/g, " ").trim();
  return compact.length <= 100 ? compact : `${compact.slice(0, 97)}...`;
}

function protectedStatementKind(statement: string): string | undefined {
  const match = statement.match(
    /^(GRANT|REVOKE|CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION|DROP\s+FUNCTION|CREATE\s+POLICY)\b/i,
  );
  return match?.[1].replaceAll(/\s+/g, " ").toUpperCase();
}

/**
 * This migration was already applied before the rule existed, so migration
 * immutability wins over moving its lock timeout. The exception matches only
 * its exact leading timeout and requires BEGIN to remain the next statement.
 */
function hasImmutableLeadingLockTimeout(
  file: string,
  sql: string,
  statements: string[],
): boolean {
  if (file !== IMMUTABLE_LOCK_TIMEOUT_MIGRATION) return false;

  const leadingStatement = sql.match(
    /^(?:(?:\s+)|(?:--[^\r\n]*(?:\r?\n|$))|(?:\/\*[\s\S]*?\*\/))*SET lock_timeout = '5s';/,
  )?.[0];
  return leadingStatement !== undefined &&
    leadingStatement.endsWith(IMMUTABLE_LEADING_LOCK_TIMEOUT) &&
    /^SET\s+lock_timeout\s*=\s*;$/i.test(statements[0] ?? "") &&
    /^BEGIN\s*;$/i.test(statements[1] ?? "");
}

function ruleFailure(file: string, rule: string, detail: string): string {
  return `${file}: ${rule} failed — ${detail}; ${PUBLIC_EXECUTE_WINDOW_REASON}.`;
}

function validateMigration(file: string, sql: string): string[] {
  const { statements, errors } = scanTopLevelStatements(sql);
  const failures = errors.map((error) =>
    ruleFailure(file, "top-level SQL scanner rule", error)
  );
  const beginIndexes: number[] = [];
  const commitIndexes: number[] = [];
  const immutableLeadingLockTimeout = hasImmutableLeadingLockTimeout(
    file,
    sql,
    statements,
  );

  for (const [index, statement] of statements.entries()) {
    if (/^BEGIN\s*;$/i.test(statement)) beginIndexes.push(index);
    if (/^COMMIT\s*;$/i.test(statement)) commitIndexes.push(index);
  }

  if (
    !/^BEGIN\s*;$/i.test(statements[0] ?? "") &&
    !immutableLeadingLockTimeout
  ) {
    failures.push(
      ruleFailure(
        file,
        "first-statement rule",
        `the first non-comment, non-blank statement must be BEGIN;, found "${
          statementSummary(statements[0])
        }"`,
      ),
    );
  }

  const lastStatement = statements.at(-1);
  if (!/^COMMIT\s*;$/i.test(lastStatement ?? "")) {
    failures.push(
      ruleFailure(
        file,
        "last-statement rule",
        `the last non-comment, non-blank statement must be COMMIT;, found "${
          statementSummary(lastStatement)
        }"`,
      ),
    );
  }

  if (beginIndexes.length !== 1 || commitIndexes.length !== 1) {
    failures.push(
      ruleFailure(
        file,
        "transaction-count rule",
        "expected exactly one top-level BEGIN; and one top-level COMMIT;, " +
          `found ${beginIndexes.length} BEGIN; and ${commitIndexes.length} COMMIT;`,
      ),
    );
  }

  if (beginIndexes.length === 1 && commitIndexes.length === 1) {
    const beginIndex = beginIndexes[0];
    const commitIndex = commitIndexes[0];
    if (
      immutableLeadingLockTimeout &&
      (beginIndex !== 1 || commitIndex !== statements.length - 1)
    ) {
      failures.push(
        ruleFailure(
          file,
          "immutable lock-timeout boundary rule",
          "the exact historical SET lock_timeout must be followed by BEGIN; " +
            "and the security-changing body must end at COMMIT;",
        ),
      );
    }
    for (const [index, statement] of statements.entries()) {
      const kind = protectedStatementKind(statement);
      if (
        kind !== undefined &&
        !(index > beginIndex && index < commitIndex)
      ) {
        failures.push(
          ruleFailure(
            file,
            "protected-statement boundary rule",
            `${kind} must sit between the migration's BEGIN; and COMMIT;, ` +
              `found "${statementSummary(statement)}" outside them`,
          ),
        );
      }
    }
  }

  return failures;
}

async function migrationsAtOrAfterCutoff(): Promise<string[]> {
  const files: string[] = [];
  for await (const entry of Deno.readDir(migrationsDir)) {
    const match = entry.isFile ? entry.name.match(migrationNamePattern) : null;
    if (
      match !== null &&
      BigInt(match[1]) >= TRANSACTION_RULE_CUTOFF
    ) {
      files.push(entry.name);
    }
  }
  return files.sort();
}

Deno.test("scanner accepts a transaction-wrapped migration fixture", () => {
  const fixture = `
    -- The body contains transaction and security keywords which are not
    -- migration-level statements.
    BEGIN;
    CREATE FUNCTION public.fixture() RETURNS VOID LANGUAGE plpgsql AS $body$
    BEGIN
      GRANT EXECUTE ON FUNCTION public.hidden() TO PUBLIC;
      COMMIT;
    END;
    $body$;
    REVOKE ALL ON FUNCTION public.fixture() FROM PUBLIC;
    COMMIT;
  `;

  assertEquals(validateMigration("<conforming fixture>", fixture), []);
});

Deno.test("scanner rejects a protected statement after COMMIT", () => {
  const fixture = `
    BEGIN;
    CREATE FUNCTION public.fixture() RETURNS VOID LANGUAGE plpgsql AS $$
    BEGIN
      COMMIT;
    END;
    $$;
    COMMIT;
    GRANT EXECUTE ON FUNCTION public.fixture() TO PUBLIC;
  `;

  const failures = validateMigration("<violating fixture>", fixture);
  assert(
    failures.some((failure) =>
      failure.includes("protected-statement boundary rule") &&
      failure.includes("GRANT")
    ),
    `negative fixture did not trigger the protected-statement rule:\n${
      failures.join("\n")
    }`,
  );
  assertEquals(
    failures.filter((failure) => failure.includes("transaction-count rule")),
    [],
    "BEGIN/COMMIT inside the dollar-quoted fixture body must be ignored",
  );
});

Deno.test("new migrations keep security changes in one transaction", async () => {
  const files = await migrationsAtOrAfterCutoff();
  assert(
    files.length > 0,
    `no migrations found at or after ${TRANSACTION_RULE_CUTOFF}; ` +
      "the transaction rule would not exercise a repository file",
  );

  const failures: string[] = [];
  for (const file of files) {
    const sql = await Deno.readTextFile(new URL(file, migrationsDir));
    failures.push(...validateMigration(file, sql));
  }

  assertEquals(
    failures,
    [],
    failures.length === 0
      ? undefined
      : `Migration transaction enforcement failed:\n${failures.join("\n")}`,
  );
});
