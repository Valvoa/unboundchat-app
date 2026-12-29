// SPDX-License-Identifier: MIT
/// Canonical [ValueKey] strings used by widget tests and the agent test
/// harness to find production widgets without depending on displayed
/// (and localized) text.
///
/// When code needs a stable handle on a production widget for testing,
/// add the key here and apply `key: const ValueKey(ScenarioKeys.<name>)`
/// to the production widget. This decouples tests from copy changes and
/// keeps the agent harness and widget tests on a single source of truth.
class ScenarioKeys {
  ScenarioKeys._();

  // Chat
  static const chatInput = 'scenario.chat.input';
  static const chatAddToChatButton = 'scenario.chat.addToChatButton';
  static const chatSendButton = 'scenario.chat.sendButton';
  static const chatScreenRoot = 'scenario.chat.root';
  static const chatStreamingIndicator = 'scenario.chat.streamingIndicator';
  static const chatAgentModeToggle = 'scenario.chat.agentModeToggle';
  static const chatComposerModeResearch = 'scenario.chat.composerModeResearch';
  static const chatAgentRunCard = 'scenario.chat.agentRunCard';
  static const chatAgentRunChip = 'scenario.chat.agentRunChip';
  static const chatAgentRunExpandButton = 'scenario.chat.agentRunExpandButton';
  static const chatAgentRunCollapseButton =
      'scenario.chat.agentRunCollapseButton';
  static const chatAgentRunCancelButton = 'scenario.chat.agentRunCancelButton';
  static const agentRunSteerButton = 'agentRunSteerButton';
  static const agentRunSteerSheet = 'agentRunSteerSheet';
  static const agentRunSteerSendButton = 'agentRunSteerSendButton';
  static const agentRunSteerResumeButton = 'agentRunSteerResumeButton';
  static const agentRunStopConfirmDialog = 'agentRunStopConfirmDialog';
  static const agentRunExtendButton = 'agentRunExtendButton';
  static const agentRunBudgetControl = 'agentRunBudgetControl';
  static const agentRunStepsChip = 'agentRunStepsChip';
  static const chatAgentRunOpenButton = 'scenario.chat.agentRunOpenButton';
  static const chatAgentRecipePickerButton =
      'scenario.chat.agentRecipePickerButton';
  static const chatAgentRecipeClearButton =
      'scenario.chat.agentRecipeClearButton';

  // Agent runtime
  static const agentRunTimelineRoot = 'scenario.agent.runTimelineRoot';
  static const agentThinkingStrip = 'scenario.agent.thinkingStrip';
  static const agentStreamingAnswer = 'scenario.agent.streamingAnswer';
  static const agentRunHistorySheet = 'scenario.agent.runHistorySheet';
  static const agentRunHistoryRowPrefix = 'scenario.agent.runHistoryRow';
  static const agentRunHistoryOpenButton =
      'scenario.agent.runHistoryOpenButton';
  static const agentRunHistoryCancelButton =
      'scenario.agent.runHistoryCancelButton';
  static const agentRunInboxAllTab = 'scenario.agent.runInbox.allTab';
  static const agentRunInboxThisChatTab = 'scenario.agent.runInbox.thisChatTab';
  static const agentRunInboxActiveSection =
      'scenario.agent.runInbox.activeSection';
  static const agentRunInboxRecentSection =
      'scenario.agent.runInbox.recentSection';
  static const agentRunInboxRowPrefix = 'scenario.agent.runInbox.row';
  static const chatAgentRunInboxBadge = 'scenario.chat.agentRunInboxBadge';
  static const agentRunDetailSheet = 'scenario.agent.runDetailSheet';
  static const agentRunPostMortemCard = 'agentRunPostMortemCard';
  static const agentRunPostMortemActionPrefix =
      'agentRunPostMortemActionPrefix';
  static const agentRunPostMortemDetails = 'agentRunPostMortemDetails';
  static const agentRunStatusRow = 'scenario.agent.runStatusRow';
  static const agentRunStepRowPrefix = 'scenario.agent.runStepRow';
  static const agentRunSubagentLanePrefix = 'scenario.agent.runSubagentLane';
  static String agentRunSubagentLane(String childRunSyncId) =>
      '$agentRunSubagentLanePrefix.$childRunSyncId';
  static const agentRunArtifactPreviewCard =
      'scenario.agent.runArtifactPreviewCard';
  static const agentRunVitalsRow = 'scenario.agent.runVitalsRow';
  static const agentRunSourcesButton = 'scenario.agent.sourcesButton';
  static const agentRunFilesButton = 'scenario.agent.filesButton';
  static const agentRunArtifactsButton = 'scenario.agent.artifactsButton';
  static const agentRunStatsFooter = 'scenario.agent.statsFooter';
  static const agentRunCancelButton = 'scenario.agent.cancelButton';
  static const agentRunRetryButton = 'scenario.agent.retryButton';
  static const agentPermissionAllowButtonPrefix =
      'scenario.agent.permissionAllowButton';
  static const agentPermissionDenyButtonPrefix =
      'scenario.agent.permissionDenyButton';
  static const agentExternalActionRowPrefix =
      'scenario.agent.externalActionRow';
  static const agentExternalActionConfirmButtonPrefix =
      'scenario.agent.externalActionConfirmButton';
  static const agentExternalActionRejectButtonPrefix =
      'scenario.agent.externalActionRejectButton';
  static const agentBrowserRecoveryRowPrefix =
      'scenario.agent.browserRecoveryRow';
  static const agentBrowserRecoveryCompleteButtonPrefix =
      'scenario.agent.browserRecoveryCompleteButton';
  static const agentBrowserRecoveryInputButtonPrefix =
      'scenario.agent.browserRecoveryInputButton';
  static const agentBrowserRecoveryFallbackButtonPrefix =
      'scenario.agent.browserRecoveryFallbackButton';
  static const agentBrowserRecoveryOpenBrowserButtonPrefix =
      'scenario.agent.browserRecoveryOpenBrowserButton';
  static const agentBrowserLiveTile = 'scenario.agent.browserLiveTile';
  static const agentBrowserLiveTileGiveBackButton =
      'scenario.agent.browserLiveTileGiveBackButton';
  static const agentBrowserLivePanel = 'scenario.agent.browserLivePanel';
  static const agentBrowserLiveTakeControlButton =
      'scenario.agent.browserLiveTakeControlButton';
  static const agentBrowserLiveGiveBackButton =
      'scenario.agent.browserLiveGiveBackButton';
  static const agentBrowserLiveStopButton =
      'scenario.agent.browserLiveStopButton';
  static const agentBrowserLiveCloseButton =
      'scenario.agent.browserLiveCloseButton';
  static const agentBrowserLiveAddressField =
      'scenario.agent.browserLiveAddressField';
  static const agentBrowserLiveBackButton =
      'scenario.agent.browserLiveBackButton';
  static const agentBrowserLiveForwardButton =
      'scenario.agent.browserLiveForwardButton';
  static const agentBrowserLiveReloadButton =
      'scenario.agent.browserLiveReloadButton';
  static const agentBrowserSettingsSection =
      'scenario.agent.browserSettingsSection';
  static const agentBrowserStaySignedInSwitch =
      'scenario.agent.browserStaySignedInSwitch';
  static const agentBrowserForgetSiteButtonPrefix =
      'scenario.agent.browserForgetSiteButton';
  static const agentBrowserForgetAllButton =
      'scenario.agent.browserForgetAllButton';
  static const agentConnectorAuthRecoveryRowPrefix =
      'scenario.agent.connectorAuthRecoveryRow';
  static const agentConnectorAuthRecoveryConnectButtonPrefix =
      'scenario.agent.connectorAuthRecoveryConnectButton';
  static const agentRunResourceActionPrefix = 'scenario.agent.resourceAction';
  static const agentRunArtifactStepOpenPrefix =
      'scenario.agent.artifactStepOpen';
  static const agentWorkspaceFilesSheet = 'scenario.agent.workspaceFilesSheet';
  static const agentWorkspaceFilesAddButton =
      'scenario.agent.workspaceFilesAddButton';
  static const agentWorkspaceFileRowPrefix = 'scenario.agent.workspaceFileRow';
  static const agentWorkspaceFilePreviewPrefix =
      'scenario.agent.workspaceFilePreview';
  static const agentWorkspaceFileDeletePrefix =
      'scenario.agent.workspaceFileDelete';
  static const agentWorkspaceFilePreviewSheet =
      'scenario.agent.workspaceFilePreviewSheet';
  static const agentArtifactBrowserSheet =
      'scenario.agent.artifactBrowserSheet';
  static const agentArtifactRowPrefix = 'scenario.agent.artifactRow';
  static const agentArtifactOpenPrefix = 'scenario.agent.artifactOpen';
  static const agentArtifactExportPrefix = 'scenario.agent.artifactExport';
  static const agentArtifactPreviewSheet =
      'scenario.agent.artifactPreviewSheet';
  static const agentArtifactPreviewText = 'scenario.agent.artifactPreviewText';
  static const agentArtifactPreviewRenderToggle =
      'scenario.agent.artifactPreviewRenderToggle';
  static const agentArtifactPreviewCopyButton =
      'scenario.agent.artifactPreviewCopyButton';
  static const agentArtifactCopyButton = agentArtifactPreviewCopyButton;
  static const agentArtifactPreviewQuoteButton =
      'scenario.agent.artifactPreviewQuoteButton';
  static const agentArtifactPreviewGrid = 'scenario.agent.artifactPreviewGrid';
  static const agentArtifactPreviewGridHeader =
      'scenario.agent.artifactPreviewGridHeader';
  static const agentArtifactPreviewExportButton =
      'scenario.agent.artifactPreviewExportButton';
  static const agentArtifactComparePrefix = 'scenario.agent.artifactCompare';
  static const agentArtifactExportConfirmDialog =
      'scenario.agent.artifactExportConfirmDialog';
  static const agentArtifactExportConfirmButton =
      'scenario.agent.artifactExportConfirmButton';
  static const agentArtifactUnsupportedState =
      'scenario.agent.artifactUnsupportedState';
  static const agentEmailDraftEditorSheet =
      'scenario.agent.emailDraftEditorSheet';
  static const agentEmailDraftToField = 'scenario.agent.emailDraftToField';
  static const agentEmailDraftCcField = 'scenario.agent.emailDraftCcField';
  static const agentEmailDraftBccField = 'scenario.agent.emailDraftBccField';
  static const agentEmailDraftToContactButton =
      'scenario.agent.emailDraftToContactButton';
  static const agentEmailDraftCcContactButton =
      'scenario.agent.emailDraftCcContactButton';
  static const agentEmailDraftBccContactButton =
      'scenario.agent.emailDraftBccContactButton';
  static const agentEmailDraftSubjectField =
      'scenario.agent.emailDraftSubjectField';
  static const agentEmailDraftBodyField = 'scenario.agent.emailDraftBodyField';
  static const agentEmailDraftAccountAliasField =
      'scenario.agent.emailDraftAccountAliasField';
  static const agentEmailDraftReplyThreadField =
      'scenario.agent.emailDraftReplyThreadField';
  static const agentEmailDraftStatusDropdown =
      'scenario.agent.emailDraftStatusDropdown';
  static const agentEmailDraftAttachmentList =
      'scenario.agent.emailDraftAttachmentList';
  static const agentEmailDraftValidationSummary =
      'scenario.agent.emailDraftValidationSummary';
  static const agentEmailDraftSaveButton =
      'scenario.agent.emailDraftSaveButton';
  static const agentCalendarEventDraftEditorSheet =
      'scenario.agent.calendarEventDraftEditorSheet';
  static const agentCalendarEventDraftTitleField =
      'scenario.agent.calendarEventDraftTitleField';
  static const agentCalendarEventDraftStartField =
      'scenario.agent.calendarEventDraftStartField';
  static const agentCalendarEventDraftEndField =
      'scenario.agent.calendarEventDraftEndField';
  static const agentCalendarEventDraftTimeZoneField =
      'scenario.agent.calendarEventDraftTimeZoneField';
  static const agentCalendarEventDraftLocationField =
      'scenario.agent.calendarEventDraftLocationField';
  static const agentCalendarEventDraftConferencingNoteField =
      'scenario.agent.calendarEventDraftConferencingNoteField';
  static const agentCalendarEventDraftAttendeesField =
      'scenario.agent.calendarEventDraftAttendeesField';
  static const agentCalendarEventDraftAttendeesContactButton =
      'scenario.agent.calendarEventDraftAttendeesContactButton';
  static const agentCalendarEventDraftDescriptionField =
      'scenario.agent.calendarEventDraftDescriptionField';
  static const agentCalendarEventDraftCalendarTargetField =
      'scenario.agent.calendarEventDraftCalendarTargetField';
  static const agentCalendarEventDraftSourceThreadField =
      'scenario.agent.calendarEventDraftSourceThreadField';
  static const agentCalendarEventDraftSourceEventField =
      'scenario.agent.calendarEventDraftSourceEventField';
  static const agentCalendarEventDraftStatusDropdown =
      'scenario.agent.calendarEventDraftStatusDropdown';
  static const agentCalendarEventDraftValidationSummary =
      'scenario.agent.calendarEventDraftValidationSummary';
  static const agentCalendarEventDraftSaveButton =
      'scenario.agent.calendarEventDraftSaveButton';
  static const agentContactPickerSheet = 'scenario.agent.contactPickerSheet';
  static const agentContactPickerSearchField =
      'scenario.agent.contactPickerSearchField';
  static const agentContactPickerSearchButton =
      'scenario.agent.contactPickerSearchButton';
  static const agentContactPickerCandidatePrefix =
      'scenario.agent.contactPickerCandidate';
  static const agentContactPickerEmailPrefix =
      'scenario.agent.contactPickerEmail';
  static const agentRecipePickerSheet = 'scenario.agent.recipePickerSheet';
  static const agentRecipeSearchInput = 'scenario.agent.recipeSearchInput';
  static const agentRecipeSearchClearButton =
      'scenario.agent.recipeSearchClearButton';
  static const agentRecipeRowPrefix = 'scenario.agent.recipeRow';
  static const agentRecipeEditorNameInput =
      'scenario.agent.recipeEditorNameInput';
  static const agentRecipeEditorBodyInput =
      'scenario.agent.recipeEditorBodyInput';
  static const agentRecipeEditorSaveButton =
      'scenario.agent.recipeEditorSaveButton';
  static const agentMemoryScreenRoot = 'scenario.agent.memory.root';
  static const agentMemoryRowPrefix = 'scenario.agent.memory.row';
  static const agentMemoryDetailSheet = 'scenario.agent.memory.detailSheet';
  static const agentMemoryDetailEditButton =
      'scenario.agent.memory.detailEditButton';
  static const agentMemoryDetailDeleteButton =
      'scenario.agent.memory.detailDeleteButton';
  static const agentMemoryEditButtonPrefix = 'scenario.agent.memory.editButton';
  static const agentMemoryDeleteButtonPrefix =
      'scenario.agent.memory.deleteButton';
  static const agentMemoryEditorSheet = 'scenario.agent.memory.editorSheet';
  static const agentMemoryEditorTitleField =
      'scenario.agent.memory.editorTitleField';
  static const agentMemoryEditorSummaryField =
      'scenario.agent.memory.editorSummaryField';
  static const agentMemoryEditorTypeDropdown =
      'scenario.agent.memory.editorTypeDropdown';
  static const agentMemoryEditorStatusDropdown =
      'scenario.agent.memory.editorStatusDropdown';
  static const agentMemoryEditorHydrationSwitch =
      'scenario.agent.memory.editorHydrationSwitch';
  static const agentMemoryEditorSaveButton =
      'scenario.agent.memory.editorSaveButton';
  static const agentMemoryExportButton = 'scenario.agent.memory.exportButton';
  static const agentMemoryExportCopyButton =
      'scenario.agent.memory.exportCopyButton';
  static const agentMemorySourceRunButton =
      'scenario.agent.memory.sourceRunButton';
  static const agentMemoryAddButton = 'scenario.agent.memory.addButton';
  static const agentMemoryAgentBadgePrefix = 'scenario.agent.memory.agentBadge';
  static const agentRunMemoryButton = 'scenario.agent.runMemoryButton';

  // Deep Research
  static const deepResearchRefineButton = 'scenario.deepResearch.refineButton';

  // Conversations list
  static const conversationsListRoot = 'scenario.conversations.root';
  static const conversationsNewButton = 'scenario.conversations.newButton';

  // Search
  static const searchInput = 'scenario.search.input';
  static const searchScreenRoot = 'scenario.search.root';

  // Folders
  static const foldersRoot = 'scenario.folders.root';
  static const folderCreateButton = 'scenario.folders.createButton';

  // Projects
  static const projectsRoot = 'scenario.projects.root';
  static const projectCreateButton = 'scenario.projects.createButton';
  static const projectFilesSheet = 'scenario.projects.filesSheet';
  static const projectFilesAddButton = 'scenario.projects.filesAddButton';
  static const projectFileRowPrefix = 'scenario.projects.fileRow';
  static const projectFilePreviewPrefix = 'scenario.projects.filePreview';
  static const projectFileComparePrefix = 'scenario.projects.fileCompare';
  static const projectFileDeletePrefix = 'scenario.projects.fileDelete';
  static const projectFilePreviewSheet = 'scenario.projects.filePreviewSheet';
  static const revisionCompareSheet = 'scenario.revisions.compareSheet';
  static const revisionCompareBaseDropdown =
      'scenario.revisions.compareBaseDropdown';
  static const revisionCompareTargetDropdown =
      'scenario.revisions.compareTargetDropdown';
  static const revisionCompareRunButton = 'scenario.revisions.compareRunButton';
  static const revisionCompareResult = 'scenario.revisions.compareResult';
  static const revisionCompareExcerpts = 'scenario.revisions.compareExcerpts';
  static const revisionCompareHunkPrefix = 'scenario.revisions.compareHunk';

  // Settings
  static const settingsRoot = 'scenario.settings.root';
  static const settingsSidebarButton = 'scenario.sidebar.settingsButton';

  // Onboarding
  static const onboardingRoot = 'scenario.onboarding.root';
  static const onboardingSkipButton = 'scenario.onboarding.skipButton';

  // Subscription
  static const subscriptionRoot = 'scenario.subscription.root';

  // Models
  static const modelsRoot = 'scenario.models.root';
}
