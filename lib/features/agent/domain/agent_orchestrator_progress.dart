// SPDX-License-Identifier: MIT
class AgentOrchestratorProgress {
  const AgentOrchestratorProgress._();

  static const planning = 'planning';
  static const readingFile = 'reading_file';
  static const searchingWeb = 'searching_web';
  static const fetchingUrl = 'fetching_url';
  static const writingArtifact = 'writing_artifact';
  static const verifying = 'verifying';
  static const waitingForPermission = 'waiting_for_permission';
  static const waitingForFeedback = 'waiting_for_feedback';
  static const waitingForBrowserRecovery = 'waiting_for_browser_recovery';
  static const updatingProfile = 'updating_profile';
  static const retrying = 'retrying';
  static const cancelling = 'cancelling';
  static const completed = 'completed';
  static const failed = 'failed';
  static const cancelled = 'cancelled';
  static const interrupted = 'interrupted';
}
