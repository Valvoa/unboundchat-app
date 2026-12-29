// SPDX-License-Identifier: MIT
const permissionRecoveryProtocol = 'second_user_turn_v1';
const permissionRecoveryUserMessage = 'Continue the requested work.';

bool validatePermissionRecovery(Map task) {
  final qualification = task['qualification'];
  if (qualification is! Map ||
      !qualification.containsKey('permission_recovery_protocol')) {
    return false;
  }
  final schedule = task['fault_schedule'];
  if (qualification['permission_recovery_protocol'] !=
          permissionRecoveryProtocol ||
      task['autonomy'] != 'ask_every_time' ||
      (task['model_profile'] is Map &&
          (task['model_profile'] as Map)['supports_vision'] == true) ||
      schedule is! List ||
      schedule.length != 1 ||
      schedule.single is! Map) {
    throw const FormatException('evaluation_permission_recovery_protocol');
  }
  final fault = schedule.single as Map;
  if (fault['boundary'] != 'control' ||
      fault['kind'] != 'deny' ||
      fault['trigger'] != 'permission_pause' ||
      fault['category'] != 'workspace_artifact_write') {
    throw const FormatException('evaluation_permission_recovery_denial');
  }
  return true;
}
