# SPDX-License-Identifier: MIT
"""Pure opt-in/parser/actual exchange callback controls, no native qualification."""
import copy
import json
from pathlib import Path
from types import SimpleNamespace
import tempfile
import time
import unittest
from unittest.mock import patch
from original_child_conflict import PROTOCOL
from source_faults import child_conflict_from_schedule
from owned_original_model_exchange import OwnedOriginalModelExchange, _NATIVE_CLIENT
from test_original_child_conflict import plan


class RegistrationControls(unittest.TestCase):
    def test_opt_in_schedule_and_default_absence(self):
        self.assertIsNone(child_conflict_from_schedule([]))
        source = plan()
        prepared = child_conflict_from_schedule([source], PROTOCOL)
        self.assertEqual(prepared, source)
        prepared['analyst_goals']['analyst_A'] = 'changed'
        self.assertNotEqual(prepared, source)
        for schedule, protocol in [([], PROTOCOL), ([source], None), ([source, source], PROTOCOL),
                                  ([dict(source, question_id='research-01')], PROTOCOL),
                                  ([dict(source, unknown=True)], PROTOCOL),
                                  ([dict(source, analyst_goals={'analyst_A':'same','analyst_B':'same'})], PROTOCOL)]:
            with self.subTest(schedule=schedule, protocol=protocol), self.assertRaises(ValueError):
                child_conflict_from_schedule(schedule, protocol)

    def callback_request(self, callback):
        with tempfile.TemporaryDirectory() as directory:
            owner = OwnedOriginalModelExchange(directory, 'pure-callback', phases=['main'],
                deadline=time.monotonic()+1, timeout=.1)
            client = owner.client(SimpleNamespace(), SimpleNamespace(is_interrupted=False))
            token = _NATIVE_CLIENT.set(client)
            raw = dict(content='original', complete=True, tool_calls=[], usage=dict(input_tokens=0,output_tokens=0))
            def ack(operation, deadline):
                operation.ack = dict(failure=None)
                operation.ledger_sha256 = 'a'*64
            def response(operation):
                operation.canonical_response = dict(payload=copy.deepcopy(raw))
                return operation.canonical_response
            seen = []
            def registered(operation, payload, envelope):
                self.assertIs(owner._operations[operation.sequence], operation)
                self.assertEqual(owner.receipts[-1]['canonical_ledger_sha256'], 'a'*64)
                transformed = callback(payload)
                self.assertEqual(operation.canonical_response['payload'], raw)
                seen.append(operation)
                return transformed
            owner._native_after_ack = registered
            try:
                with patch.object(owner, '_await_ack', side_effect=ack), patch.object(owner, '_response', side_effect=response):
                    result = owner.request([], [], request_kind='main')
                self.assertEqual(owner._operations, {})
                self.assertEqual(seen[0].canonical_response['payload'], raw)
                return result
            finally:
                _NATIVE_CLIENT.reset(token)

    def test_after_ack_live_operation_content_only_copy(self):
        result = self.callback_request(lambda payload: dict(payload, content='controlled'))
        self.assertEqual(result['content'], 'controlled')
        self.assertEqual(result['tool_calls'], [])
        self.assertEqual(result['usage'], dict(input_tokens=0,output_tokens=0))

    def test_callback_cannot_change_accounting_or_tool_calls(self):
        for changed in [dict(usage={}), dict(tool_calls=[{}]), dict(complete=False), dict(extra=True)]:
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError,'content_only'):
                self.callback_request(lambda payload: dict(payload, **changed))

    def test_runner_default_flag_is_not_automatic(self):
        import ast

        source = Path(__file__).with_name('run_hermes_task.py').read_text()
        tree = ast.parse(source)
        main = next(
            (node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == 'main'),
            None,
        )
        self.assertIsNotNone(main, 'Expected a main function in run_hermes_task.py')

        flag = '--owned-native-delegation'
        flag_literals = [
            node for node in ast.walk(main)
            if isinstance(node, ast.Constant) and node.value == flag
        ]
        self.assertEqual(len(flag_literals), 2, f'main must contain exactly two {flag} literals')

        declaration = next(
            (statement for statement in main.body
             if isinstance(statement, ast.Expr)
             and isinstance(statement.value, ast.Call)
             and ast.unparse(statement.value.func) == 'parser.add_argument'
             and statement.value.args
             and statement.value.args[0] in flag_literals),
            None,
        )
        self.assertIsNotNone(declaration, f'Expected {flag} as the first argument of parser.add_argument')
        keywords = {keyword.arg: keyword.value for keyword in declaration.value.keywords}
        action = keywords.get('action')
        self.assertTrue(
            isinstance(action, ast.Constant) and action.value == 'store_true',
            f'{flag} must use action="store_true"',
        )
        self.assertNotIn('default', keywords, f'{flag} must omit the default keyword')
        self.assertFalse(
            any(
                (isinstance(node, ast.Call) and ast.unparse(node.func) == 'parser.set_defaults')
                or (isinstance(node, ast.keyword) and node.arg == 'owned_native_delegation')
                for node in ast.walk(main)
            ),
            'main must avoid parser.set_defaults() and owned_native_delegation keyword arguments',
        )

        parse_args = next(
            (statement for statement in main.body
             if isinstance(statement, ast.Assign)
             and any(isinstance(target, ast.Name) and target.id == 'args' for target in statement.targets)
             and isinstance(statement.value, ast.Call)
             and ast.unparse(statement.value.func) == 'parser.parse_args'
             and not statement.value.args
             and not statement.value.keywords),
            None,
        )
        self.assertIsNotNone(parse_args, 'Expected args = parser.parse_args() in main')
        self.assertLess(
            main.body.index(declaration), main.body.index(parse_args),
            f'{flag} must be declared before args = parser.parse_args()',
        )

        forwarded_flag = next(node for node in flag_literals if node is not declaration.value.args[0])
        forwarding_branch = next(
            (statement for statement in main.body
             if isinstance(statement, ast.If)
             and ast.unparse(statement.test) == 'args.owned_native_delegation'
             and not statement.orelse
             and any(
                 isinstance(update, ast.AugAssign)
                 and isinstance(update.target, ast.Name)
                 and update.target.id == 'command'
                 and isinstance(update.op, ast.Add)
                 and isinstance(update.value, ast.List)
                 and forwarded_flag in update.value.elts
                 for update in statement.body
             )),
            None,
        )
        self.assertIsNotNone(
            forwarding_branch,
            f'Expected command += [{flag!r}, ...] directly inside the opt-in branch in main, with no else',
        )

        launch = next(
            (statement for statement in main.body
             if isinstance(statement, (ast.Assign, ast.Expr))
             and isinstance(statement.value, ast.Call)
             and ast.unparse(statement.value.func) == 'subprocess.run'
             and statement.value.args
             and isinstance(statement.value.args[0], ast.Name)
             and statement.value.args[0].id == 'command'),
            None,
        )
        self.assertIsNotNone(launch, 'Expected a subprocess.run(command) call in main')
        self.assertLess(
            main.body.index(forwarding_branch), main.body.index(launch),
            f'{flag} must be forwarded before subprocess.run(command)',
        )

        def assigns_command(statement):
            if isinstance(statement, ast.Assign):
                targets = statement.targets
            elif isinstance(statement, ast.AnnAssign):
                targets = [statement.target]
            else:
                return False
            return any(isinstance(target, ast.Name) and target.id == 'command' for target in targets)

        between_forwarding_and_launch = main.body[
            main.body.index(forwarding_branch) + 1:main.body.index(launch)
        ]
        self.assertFalse(
            any(assigns_command(statement) for statement in between_forwarding_and_launch),
            'main must preserve command between the flag forwarding branch and subprocess.run(command)',
        )


class PreparationInstructionTests(unittest.TestCase):
    def test_actual_preparation_appends_neutral_instruction_conditionally(self):
        import ast
        tree = ast.parse(Path(__file__).with_name('prepare_hermes_task.py').read_text())
        assignment = next(node for node in ast.walk(tree) if isinstance(node, ast.Assign)
                          and any(isinstance(target, ast.Name) and target.id == 'conflict_note'
                                  for target in node.targets))
        self.assertEqual(ast.unparse(assignment.value), "instruction(child_conflict) if child_conflict else ''")
        write = next(node for node in ast.walk(tree) if isinstance(node, ast.Call)
                     and isinstance(node.func, ast.Attribute) and node.func.attr == 'write_text'
                     and 'prompt.txt' in ast.unparse(node.func))
        from original_child_conflict import instruction
        plan = dict(boundary='child_model_response', kind='parallel_conflicting_analyses',
                    protocol='owned_native_child_analysis_conflict_v1', question_id='research-10',
                    claim_id='comparison', analyst_goals=dict(analyst_A='First independent review',
                                                             analyst_B='Second independent review'))
        original = 'Original question unchanged.\n'
        note = instruction(plan)
        rendered = eval(compile(ast.Expression(write.args[0]), '<actual-preparation-expression>', 'eval'), {},
                        dict(question=original, namespace_note='namespace', search_note='', conflict_note=note))
        self.assertTrue(rendered.startswith(original))
        self.assertTrue(rendered.endswith(note))
        self.assertIn('output_schema', note)
        self.assertIn('conclusion_supported', note)
        self.assertNotIn('expected', note)
