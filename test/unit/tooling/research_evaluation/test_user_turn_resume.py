# SPDX-License-Identifier: MIT
import sys
import unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from user_turn_resume import UserTurnResume


class UserTurnResumeTest(unittest.TestCase):
    def test_requires_explicit_user_distinct_run_and_original_deadline(self):
        state = UserTurnResume(exchange_id='shared-exchange', deadline=900.0)
        state.denied_run_completed(run_id='first', denied_request_id='denied', unchanged_workspace=True)
        with self.assertRaises(ValueError):
            state.new_run(run_id='second', exchange_id='shared-exchange', deadline=900.0)
        state.explicit_user_turn(user_message_id='actual-second-user')
        for run, exchange, deadline in [('first', 'shared-exchange', 900.0), ('second', 'reset', 900.0), ('second', 'shared-exchange', 1800.0)]:
            with self.assertRaises(ValueError):
                state.new_run(run_id=run, exchange_id=exchange, deadline=deadline)
        state.new_run(run_id='second', exchange_id='shared-exchange', deadline=900.0)
        with self.assertRaises(ValueError):
            state.permission_applied(run_id='first', pending_request_id='denied', applied=True)
        state.permission_applied(run_id='second', pending_request_id='actual-pending', applied=True)
        self.assertEqual(state.state, 'resumed')
