// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const chatBlockValidationDegraded = LogEvent(
  LogSubsystem.chat,
  'block_validation',
  LogOutcome.degraded,
  category: LogCategory.chat,
);

const chatVisualPolicyObserved = LogEvent(
  LogSubsystem.chat,
  'visual_policy',
  LogOutcome.observed,
  category: LogCategory.chat,
);

const chatVisualPolicyDegraded = LogEvent(
  LogSubsystem.chat,
  'visual_policy',
  LogOutcome.degraded,
  category: LogCategory.chat,
);

const chatMarkerMappingObserved = LogEvent(
  LogSubsystem.chat,
  'marker_mapping',
  LogOutcome.observed,
  category: LogCategory.chat,
);

const chatMathLayoutDegraded = LogEvent(
  LogSubsystem.chat,
  'math_layout',
  LogOutcome.degraded,
  category: LogCategory.chat,
);

const chatAudioPlanDegraded = LogEvent(
  LogSubsystem.chat,
  'audio_plan',
  LogOutcome.degraded,
  category: LogCategory.chat,
);

const chatAudioPieceObserved = LogEvent(
  LogSubsystem.chat,
  'audio_piece',
  LogOutcome.observed,
  category: LogCategory.chat,
);

const chatPreviewDegraded = LogEvent(
  LogSubsystem.chat,
  'preview',
  LogOutcome.degraded,
  category: LogCategory.chat,
);

const chatConversationListRowDegraded = LogEvent(
  LogSubsystem.chat,
  'conversation_list_row',
  LogOutcome.degraded,
  category: LogCategory.chat,
);

const chatConversationListLoadFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_list_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);

const chatRecordingSettlementTimedOut = LogEvent(
  LogSubsystem.chat,
  'recording_settlement',
  LogOutcome.timedOut,
  category: LogCategory.chat,
);

const chatRecordingAdmissionBlocked = LogEvent(
  LogSubsystem.chat,
  'recording_admission',
  LogOutcome.blocked,
  category: LogCategory.chat,
);

const chatHermesPromptModeObserved = LogEvent(
  LogSubsystem.chat,
  'hermes_prompt_mode',
  LogOutcome.observed,
  category: LogCategory.chat,
);

const chatHermesPromptAnswerStarted = LogEvent(
  LogSubsystem.chat,
  'hermes_prompt_answer',
  LogOutcome.started,
  category: LogCategory.chat,
);

const chatHermesPromptAnswerOk = LogEvent(
  LogSubsystem.chat,
  'hermes_prompt_answer',
  LogOutcome.ok,
  category: LogCategory.chat,
);

const chatHermesPromptAnswerBlocked = LogEvent(
  LogSubsystem.chat,
  'hermes_prompt_answer',
  LogOutcome.blocked,
  category: LogCategory.chat,
);

const chatHermesPromptAnswerDegraded = LogEvent(
  LogSubsystem.chat,
  'hermes_prompt_answer',
  LogOutcome.degraded,
  category: LogCategory.chat,
);

const chatHermesPromptAnswerTimedOut = LogEvent(
  LogSubsystem.chat,
  'hermes_prompt_answer',
  LogOutcome.timedOut,
  category: LogCategory.chat,
);

const chatHermesPromptAnswerFailed = LogEvent(
  LogSubsystem.chat,
  'hermes_prompt_answer',
  LogOutcome.failed,
  category: LogCategory.chat,
);

const chatHermesSendBlocked = LogEvent(
  LogSubsystem.chat,
  'hermes_send',
  LogOutcome.blocked,
  category: LogCategory.chat,
);

const chatNewChatAdmissionDegraded = LogEvent(
  LogSubsystem.chat,
  'new_chat_admission',
  LogOutcome.degraded,
  category: LogCategory.chat,
);
const chatStreamingMessageReconciliationOk = LogEvent(
  LogSubsystem.chat,
  'streaming_message_reconciliation',
  LogOutcome.ok,
  category: LogCategory.chat,
);
const chatStreamingMessageReconciliationFailed = LogEvent(
  LogSubsystem.chat,
  'streaming_message_reconciliation',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatSendMessageFailed = LogEvent(
  LogSubsystem.chat,
  'send_message',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatMarkConversationReadFailed = LogEvent(
  LogSubsystem.chat,
  'mark_conversation_read',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatRecordingStartFailed = LogEvent(
  LogSubsystem.chat,
  'recording_start',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatRecordingStopDegraded = LogEvent(
  LogSubsystem.chat,
  'recording_stop',
  LogOutcome.degraded,
  category: LogCategory.chat,
);
const chatRecordingStopFailed = LogEvent(
  LogSubsystem.chat,
  'recording_stop',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatRecordingCancelFailed = LogEvent(
  LogSubsystem.chat,
  'recording_cancel',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatMessageEditLoadFailed = LogEvent(
  LogSubsystem.chat,
  'message_edit_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatMessageResendAttachmentsLoadFailed = LogEvent(
  LogSubsystem.chat,
  'message_resend_attachments_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatFailedMessagesDegraded = LogEvent(
  LogSubsystem.chat,
  'failed_messages',
  LogOutcome.degraded,
  category: LogCategory.chat,
);
const chatFailedMessageDeleteFailed = LogEvent(
  LogSubsystem.chat,
  'failed_message_delete',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationExportFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_export',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationProjectUpdateFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_project_update',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatSearchImageSourceOpenFailed = LogEvent(
  LogSubsystem.chat,
  'search_image_source_open',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationDeleteFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_delete',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationMenuFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_menu',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationFolderUpdateFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_folder_update',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationRenameStarted = LogEvent(
  LogSubsystem.chat,
  'conversation_rename',
  LogOutcome.started,
  category: LogCategory.chat,
);
const chatConversationRenameOk = LogEvent(
  LogSubsystem.chat,
  'conversation_rename',
  LogOutcome.ok,
  category: LogCategory.chat,
);
const chatConversationRenameTimedOut = LogEvent(
  LogSubsystem.chat,
  'conversation_rename',
  LogOutcome.timedOut,
  category: LogCategory.chat,
);
const chatConversationRenameDegraded = LogEvent(
  LogSubsystem.chat,
  'conversation_rename',
  LogOutcome.degraded,
  category: LogCategory.chat,
);
const chatConversationRenameFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_rename',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationBookmarkFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_bookmark',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationDeleteConfirmationFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_delete_confirmation',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatImageGalleryLoadFailed = LogEvent(
  LogSubsystem.chat,
  'image_gallery_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatFolderListLoadFailed = LogEvent(
  LogSubsystem.chat,
  'folder_list_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatProjectListLoadFailed = LogEvent(
  LogSubsystem.chat,
  'project_list_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatMessageListLoadFailed = LogEvent(
  LogSubsystem.chat,
  'message_list_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationRecordLoadFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_record_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationStatsLoadFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_stats_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatSearchDegraded = LogEvent(
  LogSubsystem.chat,
  'search',
  LogOutcome.degraded,
  category: LogCategory.chat,
);
const chatDiagramCopyFailed = LogEvent(
  LogSubsystem.chat,
  'diagram_copy',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatAudioAutoplayFailed = LogEvent(
  LogSubsystem.chat,
  'audio_autoplay',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatAttachmentActionCancelled = LogEvent(
  LogSubsystem.chat,
  'attachment_action',
  LogOutcome.cancelled,
  category: LogCategory.chat,
);

const chatAttachmentActionStarted = LogEvent(
  LogSubsystem.chat,
  'attachment_action',
  LogOutcome.started,
  category: LogCategory.chat,
);

const chatAttachmentActionOk = LogEvent(
  LogSubsystem.chat,
  'attachment_action',
  LogOutcome.ok,
  category: LogCategory.chat,
);

const chatAttachmentActionFailed = LogEvent(
  LogSubsystem.chat,
  'attachment_action',
  LogOutcome.failed,
  category: LogCategory.chat,
);

const chatAttachmentActionTimedOut = LogEvent(
  LogSubsystem.chat,
  'attachment_action',
  LogOutcome.timedOut,
  category: LogCategory.chat,
);

const chatAttachmentSaveFailed = LogEvent(
  LogSubsystem.chat,
  'attachment_save',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatAttachmentShareFailed = LogEvent(
  LogSubsystem.chat,
  'attachment_share',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatGeneratedImageDecodeFailed = LogEvent(
  LogSubsystem.chat,
  'generated_image_decode',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatGeneratedImageSaveFailed = LogEvent(
  LogSubsystem.chat,
  'generated_image_save',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatGeneratedImageCopyFailed = LogEvent(
  LogSubsystem.chat,
  'generated_image_copy',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatImageViewerSaveFailed = LogEvent(
  LogSubsystem.chat,
  'image_viewer_save',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatImageViewerShareFailed = LogEvent(
  LogSubsystem.chat,
  'image_viewer_share',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatMessageLinkChipOpenFailed = LogEvent(
  LogSubsystem.chat,
  'message_link_chip_open',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatMessageLinkPreviewOpenFailed = LogEvent(
  LogSubsystem.chat,
  'message_link_preview_open',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatCitationOpenFailed = LogEvent(
  LogSubsystem.chat,
  'citation_open',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatUrlPreviewOpenFailed = LogEvent(
  LogSubsystem.chat,
  'url_preview_open',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatDiagramInlineProcessFailed = LogEvent(
  LogSubsystem.chat,
  'diagram_inline_process',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatDiagramMermaidRenderFailed = LogEvent(
  LogSubsystem.chat,
  'diagram_mermaid_render',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatDiagramUnexpectedRenderFailed = LogEvent(
  LogSubsystem.chat,
  'diagram_unexpected_render',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatDiagramSvgDisplayFailed = LogEvent(
  LogSubsystem.chat,
  'diagram_svg_display',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatFolderContentsFolderLoadFailed = LogEvent(
  LogSubsystem.chat,
  'folder_contents_folder_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatFolderContentsConversationsLoadFailed = LogEvent(
  LogSubsystem.chat,
  'folder_contents_conversations_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatAudioSendFailed = LogEvent(
  LogSubsystem.chat,
  'audio_send',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatConversationSyncDeleteStarted = LogEvent(
  LogSubsystem.chat,
  'conversation_sync_delete',
  LogOutcome.started,
  category: LogCategory.general,
);
const chatConversationSyncDeleteOk = LogEvent(
  LogSubsystem.chat,
  'conversation_sync_delete',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatLocalDataWipeStarted = LogEvent(
  LogSubsystem.chat,
  'local_data_wipe',
  LogOutcome.started,
  category: LogCategory.general,
);
const chatLocalDataWipeOk = LogEvent(
  LogSubsystem.chat,
  'local_data_wipe',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatConversationPurgeTrace = LogEvent(
  LogSubsystem.chat,
  'conversation_purge',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatMessagePurgeTrace = LogEvent(
  LogSubsystem.chat,
  'message_purge',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatToolDataTrace = LogEvent(
  LogSubsystem.chat,
  'tool_data',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatToolDataOk = LogEvent(
  LogSubsystem.chat,
  'tool_data',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatToolDataDegraded = LogEvent(
  LogSubsystem.chat,
  'tool_data',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatAttachmentReadDegraded = LogEvent(
  LogSubsystem.chat,
  'attachment_read',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatAttachmentReadFailed = LogEvent(
  LogSubsystem.chat,
  'attachment_read',
  LogOutcome.failed,
  category: LogCategory.general,
);
const chatAttachmentFilterTrace = LogEvent(
  LogSubsystem.chat,
  'attachment_filter',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatAttachmentPersistDegraded = LogEvent(
  LogSubsystem.chat,
  'attachment_persist',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatAttachmentAvailabilityDegraded = LogEvent(
  LogSubsystem.chat,
  'attachment_availability',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatMessageSendObserved = LogEvent(
  LogSubsystem.chat,
  'message_send',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatMessageSendTrace = LogEvent(
  LogSubsystem.chat,
  'message_send',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatMessageSendBlocked = LogEvent(
  LogSubsystem.chat,
  'message_send',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const chatAudioSendTrace = LogEvent(
  LogSubsystem.chat,
  'audio_send',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatAudioSendStarted = LogEvent(
  LogSubsystem.chat,
  'audio_send',
  LogOutcome.started,
  category: LogCategory.chat,
);
const chatAudioSendOk = LogEvent(
  LogSubsystem.chat,
  'audio_send',
  LogOutcome.ok,
  category: LogCategory.chat,
);
const chatAudioSendObserved = LogEvent(
  LogSubsystem.chat,
  'audio_send',
  LogOutcome.observed,
  category: LogCategory.general,
);
const chatAudioSendDegraded = LogEvent(
  LogSubsystem.chat,
  'audio_send',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatAudioSendBlocked = LogEvent(
  LogSubsystem.chat,
  'audio_send',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const chatTranscriptionOk = LogEvent(
  LogSubsystem.chat,
  'transcription',
  LogOutcome.ok,
  category: LogCategory.general,
);
const chatTranscriptionDegraded = LogEvent(
  LogSubsystem.chat,
  'transcription',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatTranscriptionFailed = LogEvent(
  LogSubsystem.chat,
  'transcription',
  LogOutcome.failed,
  category: LogCategory.general,
);
const chatAgentRunFailed = LogEvent(
  LogSubsystem.chat,
  'agent_run',
  LogOutcome.failed,
  category: LogCategory.general,
);
const chatClipboardPasteDegraded = LogEvent(
  LogSubsystem.chat,
  'clipboard_paste',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatSearchNavigationTrace = LogEvent(
  LogSubsystem.chat,
  'search_navigation',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatFreeTierDialogFailed = LogEvent(
  LogSubsystem.chat,
  'free_tier_dialog',
  LogOutcome.failed,
  category: LogCategory.general,
);
const chatReasoningCacheDegraded = LogEvent(
  LogSubsystem.chat,
  'reasoning_cache',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatResearchRefinementStarted = LogEvent(
  LogSubsystem.chat,
  'research_refinement',
  LogOutcome.started,
  category: LogCategory.general,
);
const chatAudioPlaybackTrace = LogEvent(
  LogSubsystem.chat,
  'audio_playback',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatAudioPlaybackFailed = LogEvent(
  LogSubsystem.chat,
  'audio_playback',
  LogOutcome.failed,
  category: LogCategory.general,
);
const chatAudioPlaybackTimedOut = LogEvent(
  LogSubsystem.chat,
  'audio_playback',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const chatMessageMetadataParseDegraded = LogEvent(
  LogSubsystem.chat,
  'message_metadata_parse',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatMessageLinkOpenDegraded = LogEvent(
  LogSubsystem.chat,
  'message_link_open',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatRecordingStateDegraded = LogEvent(
  LogSubsystem.chat,
  'recording_state',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const chatRecordingStateTrace = LogEvent(
  LogSubsystem.chat,
  'recording_state',
  LogOutcome.trace,
  category: LogCategory.general,
);
const chatDiagramExportFailed = LogEvent(
  LogSubsystem.chat,
  'diagram_export',
  LogOutcome.failed,
  category: LogCategory.general,
);
const chatDiagramExportTimedOut = LogEvent(
  LogSubsystem.chat,
  'diagram_export',
  LogOutcome.timedOut,
  category: LogCategory.general,
);
const chatDiagramExportDegraded = LogEvent(
  LogSubsystem.chat,
  'diagram_export',
  LogOutcome.degraded,
  category: LogCategory.general,
);

/// A selected message context-menu action failed.
const chatMessageContextActionFailed = LogEvent(
  LogSubsystem.chat,
  'message_context_action',
  LogOutcome.failed,
  category: LogCategory.chat,
);

/// The chat composer's recorder-state subscription could not be cancelled.
const chatRecordingSubscriptionCleanupDegraded = LogEvent(
  LogSubsystem.chat,
  'recording_subscription_cleanup',
  LogOutcome.degraded,
  category: LogCategory.chat,
);

/// Sharing selected message text failed.
const chatSelectionShareFailed = LogEvent(
  LogSubsystem.chat,
  'selection_share',
  LogOutcome.failed,
  category: LogCategory.chat,
);

/// Malformed persisted tool-call JSON could not be decoded.
const chatToolCallsDecodeDegraded = LogEvent(
  LogSubsystem.chat,
  'tool_calls_decode',
  LogOutcome.degraded,
  category: LogCategory.chat,
);

const chatConversationLoadFailed = LogEvent(
  LogSubsystem.chat,
  'conversation_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);

const chatHermesTranscriptFailed = LogEvent(
  LogSubsystem.chat,
  'hermes_transcript',
  LogOutcome.failed,
  category: LogCategory.chat,
);

const chatHermesDeliveryFailed = LogEvent(
  LogSubsystem.chat,
  'hermes_delivery',
  LogOutcome.failed,
  category: LogCategory.chat,
);

const chatStreamingAnswerLoadFailed = LogEvent(
  LogSubsystem.chat,
  'streaming_answer_load',
  LogOutcome.failed,
  category: LogCategory.chat,
);

/// Every event declared in this library, in declaration order.
const chatImageRenderDegraded = LogEvent(
  LogSubsystem.chat,
  'image_render',
  LogOutcome.degraded,
  category: LogCategory.chat,
);

const chatAgentComposerStarted = LogEvent(
  LogSubsystem.chat,
  'agent_composer',
  LogOutcome.started,
  category: LogCategory.chat,
);
const chatAgentComposerObserved = LogEvent(
  LogSubsystem.chat,
  'agent_composer',
  LogOutcome.observed,
  category: LogCategory.chat,
);
const chatAgentComposerFailed = LogEvent(
  LogSubsystem.chat,
  'agent_composer',
  LogOutcome.failed,
  category: LogCategory.chat,
);
const chatAgentComposerDegraded = LogEvent(
  LogSubsystem.chat,
  'agent_composer',
  LogOutcome.degraded,
  category: LogCategory.chat,
);
const chatAgentCreationStarted = LogEvent(
  LogSubsystem.chat,
  'agent_creation',
  LogOutcome.started,
  category: LogCategory.chat,
);
const chatAgentCreationOk = LogEvent(
  LogSubsystem.chat,
  'agent_creation',
  LogOutcome.ok,
  category: LogCategory.chat,
);
const chatAgentCreationTimedOut = LogEvent(
  LogSubsystem.chat,
  'agent_creation',
  LogOutcome.timedOut,
  category: LogCategory.chat,
);

const chatAgentCreationFailed = LogEvent(
  LogSubsystem.chat,
  'agent_creation',
  LogOutcome.failed,
  category: LogCategory.chat,
);

const chatListProjectionStarted = LogEvent(
  LogSubsystem.chat,
  'list_projection',
  LogOutcome.started,
  category: LogCategory.chat,
);

const chatListProjectionObserved = LogEvent(
  LogSubsystem.chat,
  'list_projection',
  LogOutcome.observed,
  category: LogCategory.chat,
);

const chatListProjectionOk = LogEvent(
  LogSubsystem.chat,
  'list_projection',
  LogOutcome.ok,
  category: LogCategory.chat,
);

const chatHermesPreviewStarted = LogEvent(
  LogSubsystem.chat,
  'hermes_preview',
  LogOutcome.started,
  category: LogCategory.chat,
);

const chatHermesPreviewOk = LogEvent(
  LogSubsystem.chat,
  'hermes_preview',
  LogOutcome.ok,
  category: LogCategory.chat,
);

const chatOpenFrameStarted = LogEvent(
  LogSubsystem.chat,
  'open_frame',
  LogOutcome.started,
  category: LogCategory.chat,
);

const chatOpenFrameOk = LogEvent(
  LogSubsystem.chat,
  'open_frame',
  LogOutcome.ok,
  category: LogCategory.chat,
);

const chatOpenFrameCancelled = LogEvent(
  LogSubsystem.chat,
  'open_frame',
  LogOutcome.cancelled,
  category: LogCategory.chat,
);

const chatExitFrameStarted = LogEvent(
  LogSubsystem.chat,
  'exit_frame',
  LogOutcome.started,
  category: LogCategory.chat,
);

const chatExitFrameOk = LogEvent(
  LogSubsystem.chat,
  'exit_frame',
  LogOutcome.ok,
  category: LogCategory.chat,
);

const chatTurnFirstToken = LogEvent(
  LogSubsystem.chat,
  'turn',
  LogOutcome.firstToken,
  category: LogCategory.chat,
  remote: true,
);

const chatEvents = <LogEvent>[
  chatTurnFirstToken,
  chatHermesPromptModeObserved,
  chatHermesPromptAnswerStarted,
  chatHermesPromptAnswerOk,
  chatHermesPromptAnswerBlocked,
  chatHermesPromptAnswerDegraded,
  chatHermesPromptAnswerTimedOut,
  chatHermesPromptAnswerFailed,

  chatExitFrameOk,
  chatExitFrameStarted,
  chatOpenFrameCancelled,
  chatOpenFrameOk,
  chatOpenFrameStarted,
  chatListProjectionOk,
  chatListProjectionObserved,
  chatListProjectionStarted,
  chatHermesPreviewStarted,
  chatHermesPreviewOk,
  chatBlockValidationDegraded,
  chatVisualPolicyObserved,
  chatVisualPolicyDegraded,
  chatMarkerMappingObserved,
  chatMathLayoutDegraded,
  chatAudioPlanDegraded,
  chatAudioPieceObserved,
  chatPreviewDegraded,
  chatAgentComposerStarted,
  chatAgentComposerObserved,
  chatAgentComposerFailed,
  chatAgentComposerDegraded,
  chatAgentCreationStarted,
  chatAgentCreationOk,
  chatAgentCreationFailed,
  chatAgentCreationTimedOut,

  chatConversationListRowDegraded,
  chatConversationListLoadFailed,
  chatImageRenderDegraded,

  chatRecordingSettlementTimedOut,
  chatRecordingAdmissionBlocked,
  chatHermesSendBlocked,

  chatNewChatAdmissionDegraded,
  chatStreamingMessageReconciliationOk,
  chatStreamingMessageReconciliationFailed,
  chatSendMessageFailed,
  chatMarkConversationReadFailed,
  chatRecordingStartFailed,
  chatRecordingStopDegraded,
  chatRecordingStopFailed,
  chatRecordingCancelFailed,
  chatMessageEditLoadFailed,
  chatMessageResendAttachmentsLoadFailed,
  chatFailedMessagesDegraded,
  chatFailedMessageDeleteFailed,
  chatConversationExportFailed,
  chatConversationProjectUpdateFailed,
  chatSearchImageSourceOpenFailed,
  chatConversationDeleteFailed,
  chatConversationMenuFailed,
  chatConversationFolderUpdateFailed,
  chatConversationRenameStarted,
  chatConversationRenameOk,
  chatConversationRenameTimedOut,
  chatConversationRenameDegraded,
  chatConversationRenameFailed,
  chatConversationBookmarkFailed,
  chatConversationDeleteConfirmationFailed,
  chatImageGalleryLoadFailed,
  chatFolderListLoadFailed,
  chatProjectListLoadFailed,
  chatMessageListLoadFailed,
  chatConversationRecordLoadFailed,
  chatConversationStatsLoadFailed,
  chatSearchDegraded,
  chatDiagramCopyFailed,
  chatAudioAutoplayFailed,
  chatAttachmentActionCancelled,
  chatAttachmentActionStarted,
  chatAttachmentActionOk,
  chatAttachmentActionFailed,
  chatAttachmentActionTimedOut,
  chatAttachmentSaveFailed,
  chatAttachmentShareFailed,
  chatGeneratedImageDecodeFailed,
  chatGeneratedImageSaveFailed,
  chatGeneratedImageCopyFailed,
  chatImageViewerSaveFailed,
  chatImageViewerShareFailed,
  chatMessageLinkChipOpenFailed,
  chatMessageLinkPreviewOpenFailed,
  chatCitationOpenFailed,
  chatUrlPreviewOpenFailed,
  chatDiagramInlineProcessFailed,
  chatDiagramMermaidRenderFailed,
  chatDiagramUnexpectedRenderFailed,
  chatDiagramSvgDisplayFailed,
  chatFolderContentsFolderLoadFailed,
  chatFolderContentsConversationsLoadFailed,
  chatAudioSendFailed,
  chatConversationSyncDeleteStarted,
  chatConversationSyncDeleteOk,
  chatLocalDataWipeStarted,
  chatLocalDataWipeOk,
  chatConversationPurgeTrace,
  chatMessagePurgeTrace,
  chatToolDataTrace,
  chatToolDataOk,
  chatToolDataDegraded,
  chatAttachmentReadDegraded,
  chatAttachmentReadFailed,
  chatAttachmentFilterTrace,
  chatAttachmentPersistDegraded,
  chatAttachmentAvailabilityDegraded,
  chatMessageSendObserved,
  chatMessageSendTrace,
  chatMessageSendBlocked,
  chatAudioSendTrace,
  chatAudioSendObserved,
  chatAudioSendStarted,
  chatAudioSendOk,
  chatAudioSendDegraded,
  chatAudioSendBlocked,
  chatTranscriptionOk,
  chatTranscriptionDegraded,
  chatTranscriptionFailed,
  chatAgentRunFailed,
  chatClipboardPasteDegraded,
  chatSearchNavigationTrace,
  chatFreeTierDialogFailed,
  chatReasoningCacheDegraded,
  chatResearchRefinementStarted,
  chatAudioPlaybackTrace,
  chatAudioPlaybackFailed,
  chatAudioPlaybackTimedOut,
  chatMessageMetadataParseDegraded,
  chatMessageLinkOpenDegraded,
  chatRecordingStateDegraded,
  chatRecordingStateTrace,
  chatDiagramExportFailed,
  chatDiagramExportTimedOut,
  chatDiagramExportDegraded,
  chatMessageContextActionFailed,
  chatRecordingSubscriptionCleanupDegraded,
  chatSelectionShareFailed,
  chatToolCallsDecodeDegraded,
  chatConversationLoadFailed,
  chatHermesTranscriptFailed,
  chatHermesDeliveryFailed,
  chatStreamingAnswerLoadFailed,
];
