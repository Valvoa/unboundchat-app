// SPDX-License-Identifier: MIT
import 'agent_run_lifecycle.dart';

enum AgentOrchestratorContinuationKind {
  continueRun,
  refine,
  retry;

  String get metadataValue {
    return switch (this) {
      AgentOrchestratorContinuationKind.continueRun =>
        AgentRunLifecycle.continuationKindContinue,
      AgentOrchestratorContinuationKind.refine =>
        AgentRunLifecycle.continuationKindRefine,
      AgentOrchestratorContinuationKind.retry =>
        AgentRunLifecycle.continuationKindRetry,
    };
  }
}

/// Defines the persisted progress labels emitted during an agent run.
class AgentOrchestratorProgress {
  const AgentOrchestratorProgress._();

  static const planning = 'planning';
  static const readingFile = 'reading_file';
  static const searchingWeb = 'searching_web';
  static const fetchingUrl = 'fetching_url';
  static const writingArtifact = 'writing_artifact';
  static const verifying = 'verifying';
  static const updatingProfile = 'updating_profile';
  static const waitingForPermission = 'waiting_for_permission';
  static const waitingForFeedback = 'waiting_for_feedback';
  static const waitingForBrowserRecovery = 'waiting_for_browser_recovery';
  static const retrying = 'retrying';
  static const cancelling = 'cancelling';
  static const completed = 'completed';
  static const failed = 'failed';
  static const cancelled = 'cancelled';
  static const interrupted = 'interrupted';

  static const all = <String>{
    planning,
    readingFile,
    searchingWeb,
    fetchingUrl,
    writingArtifact,
    verifying,
    updatingProfile,
    waitingForPermission,
    waitingForFeedback,
    waitingForBrowserRecovery,
    retrying,
    cancelling,
    completed,
    failed,
    cancelled,
    interrupted,
  };
}
