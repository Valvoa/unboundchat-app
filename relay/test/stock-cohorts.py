# SPDX-License-Identifier: MIT
"""Exact stock task inventory and fail-closed selector union verification."""
import argparse
import ast
from collections import Counter
import hashlib
import json
from pathlib import Path

COHORTS = ('lifecycle', 'rich', 'linked', 'public')


def validate_selectors(selectors):
    if Counter(selectors) != Counter(COHORTS):
        raise ValueError('stock_cohort_union_incomplete_or_duplicate')


def canonical_ast(value):
    """Explicit AST data, independent of Python's ast.dump presentation defaults."""
    if isinstance(value, ast.AST):
        # Empty optional fields have no meaning here. Sorting also avoids
        # depending on the interpreter's AST field declaration order.
        return [type(value).__name__,
                [[name, canonical_ast(field)] for name, field in sorted(ast.iter_fields(value))
                 if field is not None and field != []]]
    if isinstance(value, list):
        return [canonical_ast(item) for item in value]
    # Include the scalar type: e.g. True and 1 must remain distinct literals.
    return [type(value).__name__, repr(value)]


def assertion_inventory(source):
    tree = ast.parse(source)
    return Counter(hashlib.sha256(json.dumps(canonical_ast(node), separators=(',', ':')).encode()).hexdigest()
                   for node in ast.walk(tree) if isinstance(node, ast.Assert))


def verify_proof(source, baseline):
    # Frozen union: 362 original checks, six capacity-retry checks and three
    # timeout contracts. Two text-attempt checks use the reviewed API adapter.
    # All 372 assertions, including repeats, must survive. Whitespace/line moves
    # do not change their identities. Each nested scenario has one lexical owner.
    if assertion_inventory(source) != Counter(baseline):
        raise ValueError('stock_original_assertion_inventory_changed')
    tree = ast.parse(source)
    run = next(n for n in tree.body if isinstance(n, ast.AsyncFunctionDef) and n.name == 'run')
    functions = {n.name: n for n in run.body if isinstance(n, ast.AsyncFunctionDef)}
    for name in ('prove_linked_controls', 'prove_public_handoff'):
        if name not in functions or not any(isinstance(n, ast.Assert) for n in ast.walk(functions[name])):
            raise ValueError('stock_scenario_missing')
    # Validate the actual dispatch choices, not a separately maintained CLI list.
    main = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == 'main')
    choices = [k.value for n in ast.walk(main) if isinstance(n, ast.Call)
               for k in n.keywords if k.arg == 'choices']
    if len(choices) != 1 or ast.literal_eval(choices[0]) != ('all', 'rich', 'linked', 'public'):
        raise ValueError('stock_scenario_dispatch_changed')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', nargs='+', choices=COHORTS)
    args = parser.parse_args()
    root = Path(__file__).parent
    verify_proof((root / 'stock-hermes-v2026.8.31.py').read_text(),
                 json.loads((root / 'stock-proof-assertions.json').read_text()))
    if args.check is not None:
        validate_selectors(args.check)
    print(json.dumps({'cohorts': [{'id': c, 'command': ['bash', 'relay/test/run-stock-hermes.sh', '--cohort=' + c]}
                                for c in COHORTS], 'originalAssertions': 372}))


if __name__ == '__main__':
    main()
