// SPDX-License-Identifier: MIT
/* Diagnostic only; SQLite public-domain extension ABI. No system SQLite link.
 * The exact live SQLCipher connection provides every function pointer.
 * FULLSCAN_STEP counts full-table cursor advances, not all indexed row visits.
 */
#include "sqlite3ext.h"
#include <stdint.h>
#include <string.h>
SQLITE_EXTENSION_INIT1
static void measure(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
  sqlite3 *db = sqlite3_user_data(ctx);
  int opcode = sqlite3_value_int(argv[0]);
  int reset = sqlite3_value_int(argv[1]);
  const char *exact = argc == 3 ? (const char *)sqlite3_value_text(argv[2]) : 0;
  if (argc != 3 || (reset != 0 && reset != 1) ||
      !(opcode == 0 || opcode == SQLITE_STMTSTATUS_FULLSCAN_STEP ||
        opcode == SQLITE_STMTSTATUS_SORT || opcode == SQLITE_STMTSTATUS_AUTOINDEX ||
        opcode == SQLITE_STMTSTATUS_VM_STEP || opcode == SQLITE_STMTSTATUS_RUN)) {
    sqlite3_result_error(ctx, "Invalid diagnostic metric request", -1);
    return;
  }
  int found = 0;
  sqlite3_int64 total = 0;
  for (sqlite3_stmt *s = sqlite3_next_stmt(db, 0); s; s = sqlite3_next_stmt(db, s)) {
    const char *sql = sqlite3_sql(s);
    if (!sql || strstr(sql, "unbound_stmt_metric") ||
        (exact && strcmp(sql, exact))) continue;
    found++;
    if (opcode) total += sqlite3_stmt_status(s, opcode, reset);
  }
  sqlite3_result_int64(ctx, opcode ? (found ? total : -1) : found);
}
int sqlite3_unboundstmtprobe_init(sqlite3 *db, char **err, const sqlite3_api_routines *api) {
  (void)err;
  if (!api || !api->next_stmt || !api->stmt_status || !api->sql) return SQLITE_MISUSE;
  SQLITE_EXTENSION_INIT2(api);
  return sqlite3_create_function_v2(db, "unbound_stmt_metric", 3,
    SQLITE_UTF8 | SQLITE_DIRECTONLY, db, measure, 0, 0, 0);
}
