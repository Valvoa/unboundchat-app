// SPDX-License-Identifier: MIT
/// Which agent runtime v2 runs deserve their own place in run surfaces.
///
/// Every v2 chat turn creates a run (D1), including plain answers that never
/// touch a tool. The run inbox and run notifications would drown in ordinary
/// chat replies without these filters (D15, §5.2).
library;

/// Run type of one live v2 chat turn (D1).
const runtimeV2LiveRunType = 'agent_v2';

/// Run types of background learning work surfaced as receipts, never as runs.
const runtimeV2BackgroundRunTypes = {'agent_v2_review', 'agent_v2_curator'};

/// Run metadata key holding the turn's tool-call count, written at finalize.
const runtimeV2ToolCallCountKey = 'v2ToolCallCount';

/// Whether the run was produced by agent runtime v2.
bool isRuntimeV2Run({
  required String runType,
  required Map<String, dynamic> metadata,
}) => runType.startsWith(runtimeV2LiveRunType) || isRuntimeV2Metadata(metadata);

/// Whether decoded run metadata carries the v2 runtime marker (§5.4).
bool isRuntimeV2Metadata(Map<String, dynamic> metadata) =>
    metadata['agentRuntimeVersion'] == 2;

/// How the run inbox treats one run.
enum RuntimeV2RunVisibility {
  /// Listed like any other run.
  shown,

  /// Never listed.
  hidden,

  /// Listed once the run has at least one capability step.
  shownWhenStepsExist,
}

/// D15: the inbox lists only v2 runs with at least one capability step.
///
/// The tool-call count is trusted only for completed runs: it starts at 0 when
/// the run is created, and a turn cut short by process death or a lifecycle
/// fence never gets its final count, so those runs fall back to their steps.
RuntimeV2RunVisibility runtimeV2InboxVisibility({
  required String runType,
  required String status,
  required Map<String, dynamic> metadata,
}) {
  if (!isRuntimeV2Run(runType: runType, metadata: metadata)) {
    return RuntimeV2RunVisibility.shown;
  }
  if (runtimeV2BackgroundRunTypes.contains(runType)) {
    return RuntimeV2RunVisibility.hidden;
  }
  final count = metadata[runtimeV2ToolCallCountKey];
  if (status == 'completed' && count is int) {
    return count > 0
        ? RuntimeV2RunVisibility.shown
        : RuntimeV2RunVisibility.hidden;
  }
  return RuntimeV2RunVisibility.shownWhenStepsExist;
}

/// §5.2: a v2 run notifies only when its turn used tools.
///
/// Ordinary chat answers (no tool calls) and background learning runs stay
/// silent. Runs of other runtimes are unaffected.
bool runtimeV2RunMayNotify({
  required String runType,
  required Map<String, dynamic> metadata,
  required bool finished,
}) {
  if (!isRuntimeV2Run(runType: runType, metadata: metadata)) return true;
  if (runtimeV2BackgroundRunTypes.contains(runType)) return false;
  // A run waiting on the user is always mid-tool, so attention transitions
  // stay loud; only the finish/fail transition needs the count.
  if (!finished) return true;
  final count = metadata[runtimeV2ToolCallCountKey];
  return count is int && count > 0;
}
