# SPDX-License-Identifier: MIT
import json
import unittest
from unittest.mock import patch

import scripted_gateway as gateway


class ScriptedGatewayTests(unittest.TestCase):
    def test_preflight_catches_a_lazy_tool_dependency_after_top_level_imports(self):
        def load(name):
            if name == "agent.tool_call_batches":
                raise ModuleNotFoundError("private diagnostic", name="snowballstemmer")

        with patch.object(gateway.importlib, "import_module", side_effect=load):
            self.assertEqual(gateway.missing_gateway_modules(), ["snowballstemmer"])

    def test_preflight_does_not_label_other_import_failures_as_missing_packages(self):
        with patch.object(gateway.importlib, "import_module", side_effect=RuntimeError("broken runtime")):
            with self.assertRaises(RuntimeError):
                gateway.missing_gateway_modules()

    def test_auxiliary_title_needs_no_action_or_counting_tool(self):
        message, finish = gateway.model_response({"messages": [{"role": "user", "content": "Make a title"}]}, {})
        self.assertEqual(message, {"role": "assistant", "content": "Local test"})
        self.assertEqual(finish, "stop")

    def test_tool_round_uses_current_action_not_an_older_turns_result(self):
        actions = {"cross-stack-private-A": "action-a", "cross-stack-private-crash": "action-crash"}
        request = {
            "messages": [
                {"role": "user", "content": "cross-stack-private-A"},
                {"role": "tool", "content": '{"action_id":"action-a","count":1}'},
                {"role": "user", "content": "cross-stack-private-crash"},
            ],
            "tools": [{"function": {"name": "cross_stack_count"}}],
        }
        message, finish = gateway.model_response(request, actions)
        self.assertEqual(finish, "tool_calls")
        call = message["tool_calls"][0]
        self.assertEqual(call["function"]["name"], "cross_stack_count")
        self.assertEqual(json.loads(call["function"]["arguments"]), {"action_id": "action-crash"})
        request["messages"].append({"role": "tool", "content": '{"action_id":"action-crash","count":1}'})
        message, finish = gateway.model_response(request, actions)
        self.assertEqual(message["content"], "echo:cross-stack-private-crash")
        self.assertEqual(finish, "stop")

    def test_primary_request_cannot_succeed_without_its_offered_tool(self):
        with self.assertRaisesRegex(ValueError, "counting_tool_not_offered"):
            gateway.model_response({"messages": [{"role": "user", "content": "cross-stack-private-A"}], "tools": [{"function": {"name": "other"}}]}, {"cross-stack-private-A": "action-a"})

    def test_runtime_messages_take_the_real_counting_tool_round(self):
        for text in ["cross-stack-private-runtime3", "cross-stack-private-joined"]:
            with self.subTest(text=text):
                request = {"messages": [{"role": "user", "content": text}], "tools": [{"function": {"name": "cross_stack_count"}}]}
                message, finish = gateway.model_response(request, {text: "runtime-action"})
                self.assertEqual(finish, "tool_calls")
                self.assertEqual(json.loads(message["tool_calls"][0]["function"]["arguments"]), {"action_id": "runtime-action"})

    def test_primary_request_cannot_invent_an_action(self):
        with self.assertRaisesRegex(ValueError, "unowned_model_request"):
            gateway.model_response({"messages": [{"role": "user", "content": "cross-stack-private-A"}], "tools": [{"function": {"name": "cross_stack_count"}}]}, {})


if __name__ == "__main__":
    unittest.main()
