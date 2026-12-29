// SPDX-License-Identifier: MIT
/// Stable widget keys of the v2 activity UI, for tests and automation.
class RuntimeActivityKeys {
  RuntimeActivityKeys._();

  /// The whole activity section under a v2 assistant message.
  static const section = 'scenario.agent.runtimeActivity';

  /// The status line that toggles the activity list.
  static const header = 'scenario.agent.runtimeActivity.header';

  /// Opens the run detail sheet.
  static const openDetails = 'scenario.agent.runtimeActivity.openDetails';

  /// The interim/honest-state banner (failure, cap, interruption).
  static const banner = 'scenario.agent.runtimeActivity.banner';

  /// Resume after an interruption.
  static const resume = 'scenario.agent.runtimeActivity.resume';

  /// The plan checklist.
  static const plan = 'scenario.agent.runtimeActivity.plan';

  /// Opens the full activity when the chat shows only the latest rows.
  static const showAll = 'scenario.agent.runtimeActivity.showAll';

  /// The v2 run detail body.
  static const detail = 'scenario.agent.runtimeActivity.detail';

  /// Vitals line (elapsed, tokens, cost) in the detail sheet.
  static const vitals = 'scenario.agent.runtimeActivity.vitals';

  /// Learning review sheet.
  static const receiptSheet = 'scenario.agent.runtimeActivity.receiptSheet';

  /// Undo in the learning review sheet.
  static const receiptUndo = 'scenario.agent.runtimeActivity.receiptUndo';

  /// Approve in the learning review sheet.
  static const receiptApprove = 'scenario.agent.runtimeActivity.receiptApprove';

  /// Discard in the learning review sheet.
  static const receiptDiscard = 'scenario.agent.runtimeActivity.receiptDiscard';

  /// One activity row.
  static String row(String itemKey) =>
      'scenario.agent.runtimeActivity.row.$itemKey';

  /// One learning receipt row.
  static String receipt(String jobUuid, int index) =>
      'scenario.agent.runtimeActivity.receipt.$jobUuid.$index';
}
