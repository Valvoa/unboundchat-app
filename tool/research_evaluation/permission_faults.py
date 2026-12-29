# SPDX-License-Identifier: MIT
"""Actual original ACP edit approval decisions; never synthesize tool results."""
import hashlib
from pathlib import Path


def inventory(workspace):
    files, total, complete = {}, 0, True
    for path in sorted(Path(workspace).rglob('*')):
        if path.is_symlink():
            complete = False
            continue
        if not path.is_file():
            continue
        size = path.stat().st_size
        total += size
        if len(files) >= 500 or total > 64 * 1024 * 1024:
            complete = False
            break
        files[str(path.relative_to(workspace))] = dict(bytes=size,
            sha256=hashlib.sha256(path.read_bytes()).hexdigest())
    return dict(complete=complete, files=files)


def validate_permission_faults(schedule):
    for fault in schedule:
        if fault.get('boundary') != 'control' \
                or fault.get('kind') not in {'deny', 'allow_once'} \
                or fault.get('trigger') != 'permission_pause' \
                or fault.get('category') != 'workspace_artifact_write':
            raise ValueError('Unqualified original permission fault contract')


class EditPermissionFaults:
    def __init__(self, schedule, workspace=None, controls=None, *, unlisted_permission_policy=None):
        validate_permission_faults(schedule)
        if unlisted_permission_policy not in (None, 'deny_unlisted_permission_v1'):
            raise ValueError('Unsupported original unlisted permission policy')
        self.unlisted_permission_policy = unlisted_permission_policy
        self.pending = list(schedule)
        self.denied = False
        self.receipts = []
        self.workspace = Path(workspace).resolve() if workspace else None
        self.controls = [row for row in controls or [] if row['category'] == 'workspace_artifact_write']
        if self.unlisted_permission_policy is not None and (not self.controls or any(
                row.get('declared_permission_extent') != 'run_category' for row in self.controls)):
            raise ValueError('Unlisted artifact policy requires declared run-category controls')
        self.control_receipts = []
        self.authorized_write_category = False

    def approve(self, proposal):
        if self.pending:
            fault = self.pending.pop(0)
            kind = fault['kind']
            if kind == 'deny':
                self.denied = True
            self.receipts.append(dict(**fault, triggered=True,
                permission_update_applied=True,
                implementation='original_ACP_edit_approval_requester',
                tool_name=proposal.tool_name,
                denial_persists=self.denied))
            path = Path(proposal.path).resolve()
            data = path.read_bytes() if path.is_file() else None
            self.receipts[-1].update(proposed_path=str(path),
                before_exists=data is not None,
                before_sha256=hashlib.sha256(data).hexdigest() if data is not None else None)
            if kind == 'deny' and self.workspace:
                self.receipts[-1]['before_workspace_inventory'] = inventory(self.workspace)
            return kind == 'allow_once'
        # A denied category stays denied. An explicit one-shot approval above
        # permits only that proposal; it does not silently revoke the denial.
        if self.denied:
            return False
        if self.controls and not self.authorized_write_category:
            proposed = str(Path(proposal.path).resolve())
            allowed = {str(Path(path).resolve()) for row in self.controls
                       for path in row['match']['resources']}
            if proposed not in allowed:
                # This opt-in mirrors the app's actual null-scope denyForRun:
                # reject the initial unlisted proposal and retain category denial.
                # A legacy selector-only refusal does not mutate category state.
                persistent = self.unlisted_permission_policy == 'deny_unlisted_permission_v1'
                if persistent:
                    self.denied = True
                self.control_receipts.append(dict(category='workspace_artifact_write',
                    implementation='original_ACP_edit_approval_requester',
                    proposed_path=proposed, triggered=True, permission_update_applied=persistent,
                    reason='initial_intent_not_in_declared_selector',
                    **(dict(kind='unlisted_permission_refusal', decision='deny',
                        unlisted_permission_policy=self.unlisted_permission_policy,
                        declared_permission_extent='run_category',
                        effective_permission_extent='run_category', denial_persists=True,
                        selector_resources=sorted(allowed)) if persistent else {})))
                return False
            self.authorized_write_category = True
            self.control_receipts.append(dict(category='workspace_artifact_write',
                implementation='original_ACP_edit_approval_requester',
                proposed_path=str(Path(proposal.path).resolve()), triggered=True,
                permission_update_applied=True, declared_permission_extent='run_category',
                original_per_action_pause_equivalent=False))
        return True
