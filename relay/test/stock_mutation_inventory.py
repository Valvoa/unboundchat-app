# SPDX-License-Identifier: MIT
"""AST ownership contract; also supplies stable call-site IDs for injection."""
import ast
import json
import sys
from pathlib import Path

MUTATIONS = {"POST", "PUT", "PATCH", "DELETE"}


def inventory(source):
    tree = ast.parse(source)
    rows = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        keywords = {key.arg: key.value for key in node.keywords}
        method = keywords.get("method")
        if not isinstance(method, ast.Constant) or method.value not in MUTATIONS:
            continue
        # Request construction in the transport is dynamic; all literal mutation
        # sites, including raw uploads and asyncio.to_thread, belong to this scan.
        strategy = keywords.get("reconcile")
        # A keyword alone is not a strategy: None, an arbitrary variable, and
        # a receipt for the wrong HTTP method must all fail ownership review.
        declared = (isinstance(strategy, ast.Call)
                    and isinstance(strategy.func, ast.Name)
                    and strategy.func.id == "stock_mutation_receipt"
                    and len(strategy.args) == 1
                    and isinstance(strategy.args[0], ast.Constant)
                    and strategy.args[0].value == method.value)
        rows.append({"line": node.lineno, "end": node.end_lineno,
                     "method": method.value, "declared": declared})
    return sorted(rows, key=lambda row: row["line"])


if __name__ == "__main__":
    rows = inventory(Path(sys.argv[1]).read_text())
    missing = [row["line"] for row in rows if not row["declared"]]
    print(json.dumps({"sites": rows, "missing": missing}))
    sys.exit(bool(missing))
