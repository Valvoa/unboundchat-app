# SPDX-License-Identifier: MIT
"""Track explicit second-user-turn resume without lifting a same-run denial."""


import math


class UserTurnResume:
    protocol = 'explicit_second_user_turn_shared_budget_v1'

    def __init__(self, *, exchange_id, deadline):
        if not isinstance(exchange_id, str) or not exchange_id or not isinstance(deadline, (int, float)) or isinstance(deadline, bool) or not math.isfinite(deadline) or deadline <= 0:
            raise ValueError('Resume requires existing exchange and absolute deadline')
        self.exchange_id = exchange_id
        self.deadline = deadline
        self.first_run = None
        self.second_run = None
        self.state = 'initial'
        self.receipts = []

    def denied_run_completed(self, *, run_id, denied_request_id, unchanged_workspace):
        if self.state != 'initial' or not all(isinstance(value, str) and value for value in [run_id, denied_request_id]) or unchanged_workspace is not True:
            raise ValueError('Resume requires actual completed denied run and unchanged workspace')
        self.first_run = run_id
        self.state = 'awaiting_user'
        self.receipts.append(dict(event='denied_run_completed', run_id=run_id, request_id=denied_request_id))

    def explicit_user_turn(self, *, user_message_id):
        if self.state != 'awaiting_user' or not isinstance(user_message_id, str) or not user_message_id:
            raise ValueError('Resume requires explicit second user message')
        self.state = 'awaiting_new_run'
        self.receipts.append(dict(event='explicit_second_user_turn', user_message_id=user_message_id))

    def new_run(self, *, run_id, exchange_id, deadline):
        if self.state != 'awaiting_new_run' or not isinstance(run_id, str) or not run_id or run_id == self.first_run or exchange_id != self.exchange_id or deadline != self.deadline:
            raise ValueError('Resume must use distinct real run and unchanged exchange deadline')
        self.second_run = run_id
        self.state = 'awaiting_permission'
        self.receipts.append(dict(event='new_run', run_id=run_id, exchange_id=exchange_id))

    def permission_applied(self, *, run_id, pending_request_id, applied):
        if self.state != 'awaiting_permission' or run_id != self.second_run or not isinstance(pending_request_id, str) or not pending_request_id or applied is not True:
            raise ValueError('Resume requires actual second-run pending request grant')
        self.state = 'resumed'
        self.receipts.append(dict(event='permission_applied', run_id=run_id, request_id=pending_request_id))
