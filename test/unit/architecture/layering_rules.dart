// SPDX-License-Identifier: MIT
// Shared policy data for the layering tests and generated module guidance.

// Current refactor ratchet: presentation-to-service method-call imports must
// remain at zero.
const maxPendingTriageCount = 0;

// ─────────────────────────────────────────────────────────────────────
// Allowlist: services that any presentation file may import.
// Each entry must justify why the import is architecturally clean.
// ─────────────────────────────────────────────────────────────────────

const layeringAllowlist = <String, String>{
  // Immutable private trace records and the account-bound read-only provider.
  'services/agent/trace/agent_trace.dart':
      'Private trace DTOs and injected reader for the run Problems section',
  // Const-only public fault codes used to select localized cause labels.
  'services/agent/trace/agent_tool_fault.dart':
      'Stable fault-code constants; UI creates no sink and reports no faults',

  // Provider-only account-bound export callbacks; UI creates no service.
  'services/export/agent_log_export_providers.dart':
      'Provider-only callbacks for private ZIP preparation and publication',

  // Universal logging entry point — every layer needs it.
  'services/logging/app_logger.dart':
      'Universal logger; all layers may emit AppLogger calls',

  // Const-only event registry. `LogEvents` holds nothing but `static const
  // LogEvent` values, so importing it is data, not a service call — the same
  // category as the wire-type re-exports below. It is allowlisted explicitly
  // rather than being re-exported from a `core/` helper, because hiding the
  // dependency behind a re-export would launder it past this gate.
  'services/logging/log_events.dart':
      'Const-only LogEvent registry; no behavior, required to name a structured event',

  // The typed field codec. `LogValue` is an extension type over `String` whose
  // factories are pure encoders — it erases to `Map<String, String>` at runtime
  // and reaches no service. It is the third piece of the logging triple above:
  // any layer allowed to emit an event with fields must be able to construct
  // the field values, and the type existing at all is what stops a bare string
  // reaching a log. Allowlisted explicitly for the same reason as
  // `log_events.dart` — a `core/` re-export would launder it past this gate.
  'services/logging/log_fields.dart':
      'Pure extension-type field codec; no behavior, required to type a structured field value',

  // Immutable, content-free failure evidence and pure typed classifiers.
  // Presentation reporting boundaries classify caught errors and returned
  // result codes here; no service instance, state, or IO is accessed.
  'services/logging/failure_diagnostics.dart':
      'Pure failure diagnosis and event selection for the universal logger',

  // The `LogEvent` type itself — the fourth piece of the logging set above, and
  // allowlisted on the same reasoning. It is an immutable value class holding
  // four fields plus two pure getters (`id`, `level`); it constructs nothing,
  // calls no service, and performs no IO. A presentation widget needs the TYPE,
  // not just the registry, whenever it accepts an event as a parameter — which
  // is how a widget logs once per distinct value instead of once per frame.
  // Allowing `log_events.dart` while denying the type its constants are
  // instances of would only push callers into laundering it behind a `core/`
  // re-export, which this gate deliberately refuses to reward.
  'services/logging/log_event.dart':
      'Immutable LogEvent value type; no behavior, required to pass an event as a parameter',

  // Wire-type re-exports for OpenRouter chat completions. Imports are
  // narrowed via `show ChatMessage, ImageAttachment, AudioAttachment,
  // FileAttachment` at the call sites.
  'services/api/openrouter_service.dart':
      'Re-exports wire types ChatMessage, ImageAttachment, AudioAttachment, FileAttachment',

  // Streaming session/status types and the Riverpod controller.
  'services/chat/chat_streaming_service.dart':
      'Re-exports StreamingStatus, StreamingSession types and the streaming provider',

  // Usage/cost wire types and the cost-recording provider. Presentation
  // controllers that trigger a paid generation (e.g. voice transcription in
  // attachment_encoder) must record its cost so budgets and stats stay
  // correct; both are consumed type-only / via generationCostRecorderProvider,
  // never by constructing the service directly.
  'services/cost/generation_cost_recorder.dart':
      'Re-exports generationCostRecorderProvider — provider-only cost recording',

  // The encoder reads the shared provider; it never constructs a transcriber.
  'services/agent/runtime/tools/audio/audio_transcription_service.dart':
      'Provider-only shared voice helper access and pure prompt constant',

  // FilePicker types and the provider. Direct service-class usage at a
  // few call sites is accepted for now; refactor planned but allowlist
  // covers the type-only majority.
  'services/file/file_picker_service.dart':
      'Re-exports PickedAttachment, AttachmentType, filePickerServiceProvider',

  // Secure storage exposes the ApiProvider enum used widely in
  // settings/onboarding UI for API-key flows.
  'services/storage/secure_storage_service.dart':
      'Re-exports ApiProvider enum + secureStorageServiceProvider',

  // Riverpod provider files — naming convention `*_provider(s).dart`.
  // Presentation reads/watches via ref; no service-class methods are
  // imported.
  'services/sync/sync_providers.dart': 'Riverpod provider exports',
  'services/subscription/subscription_providers.dart':
      'Riverpod provider exports',
  'services/helpers/helper_model_notifier.dart':
      'Riverpod StateNotifier + provider',
  'services/free_tier/free_tier_providers.dart': 'Riverpod provider exports',
  'services/storage/secure_storage_provider.dart': 'Riverpod provider exports',
  'services/privacy/privacy_settings_provider.dart':
      'Riverpod provider exports',
  'services/settings/dev_mode_provider.dart': 'Riverpod provider exports',
  'services/anon_auth/anon_auth_providers.dart': 'Riverpod provider exports',
  'services/voice/audio_recorder_providers.dart':
      'Riverpod provider + TranscriptionState types',
  'services/logging/log_settings_provider.dart':
      'Riverpod provider + LogGroup enum',
  'services/logging/performance_settings_provider.dart':
      'Riverpod provider + PerformanceSettings type',
  'services/notifications/notification_content_settings.dart':
      'Riverpod preference notifier + visibility enum for the notification settings tile',
  'services/agent/agent_run_notification_settings.dart':
      'Riverpod preference notifier + provider',
  'services/retention/chat_retention_provider.dart':
      'Riverpod provider + ChatRetentionPeriod enum',
  'services/update/update_provider.dart':
      'Riverpod provider + UpdateState types',

  // Type-only / pure-data modules.
  'services/subscription/premium_features.dart':
      'Type-only feature-gate definitions',
  'services/subscription/subscription_status.dart':
      'SubscriptionStatus domain model + grace-period constants',
  'services/backup/backup_models.dart':
      'Type-only DTOs (BackupProgress, backup targets, remote config models)',
  'services/file/attachment_capabilities.dart':
      'Attachment capability constants/types',
  'services/anon_auth/bip39_wordlist.dart':
      'Pure constant data (BIP39 English wordlist)',
  'services/logging/performance_models.dart':
      'Pure data classes (FrameMetric, etc.)',
  'services/sync/sync_service.dart':
      'Type-only SyncStatus and SyncState imports for chat sync indicators',
};

// ─────────────────────────────────────────────────────────────────────
// Pending triage: METHOD-CALL violations pinned to current importers.
// Each block describes the planned decoupling. Adding new importers
// here means accepting tech debt; the eventual goal is to empty this
// map.
// ─────────────────────────────────────────────────────────────────────

const pendingLayeringTriage = <String, Set<String>>{};

// Existing debt discovered by following exports and scanning shared/core widgets.
// Pins are importer/service pairs, never a blanket exemption for a barrel.
// Existing target-wide layeringAllowlist and importer-specific pendingLayeringTriage semantics
// are preserved; new debt must be decoupled rather than added to this set.
const existingExtendedLeaks = <String>{
  // Type-only edge through engine_ref: setup constructs the paired HermesEngine.
  'lib/features/byoc/presentation/byoc_setup_screen.dart -> services/e2e/agent_profile.dart',
  // Type-only edge through engine_ref: pairing returns the enrolled HermesEngine.
  'lib/features/e2e/presentation/pairing_page.dart -> services/e2e/agent_profile.dart',
  // Type-only edge through engine_ref: pairing constructs the enrolled HermesEngine.
  'lib/features/e2e/presentation/pairing_screen.dart -> services/e2e/agent_profile.dart',
  // Type-only edge through engine_ref: onboarding retains the paired HermesEngine.
  'lib/features/onboarding/presentation/screens/onboarding_screen.dart -> services/e2e/agent_profile.dart',
  // Type-only service edge through agentProfileProvider: render profile state flags.
  'lib/features/tasks/presentation/widgets/agent_nav_row.dart -> services/e2e/agent_profile.dart',
  'lib/features/agent/presentation/widgets/agent_run_controls.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/agent_run_detail_sheet.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/agent_run_history_sheet.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/agent_run_status_visuals.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/agent_run_timeline.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/agent_workbench_surface.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/browser_live/agent_browser_live_panel.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/browser_live/agent_browser_live_tile.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/run_timeline/agent_clarify_form.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/run_timeline/agent_question_row.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/runtime_v2/runtime_activity_section.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/runtime_v2/runtime_activity_section.dart -> services/privacy/ai_transfer_consent.dart',
  'lib/features/agent/presentation/widgets/runtime_v2/runtime_activity_section.dart -> services/privacy/ai_transfer_consent_provider.dart',
  'lib/features/agent/presentation/widgets/runtime_v2/runtime_budget_stop.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/runtime_v2/runtime_child_permissions.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/runtime_v2/runtime_run_detail.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/agent/presentation/widgets/runtime_v2/runtime_turn_phase.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/byoc/presentation/byoc_setup_screen.dart -> services/hermes/hermes_agent_credentials_client.dart',
  'lib/features/chat/presentation/controllers/chat_sender.dart -> services/app_lifecycle_service.dart',
  'lib/features/chat/presentation/controllers/chat_sender.dart -> services/chat/chat_message_history_builder.dart',
  'lib/features/chat/presentation/controllers/chat_sender.dart -> services/export/export_service.dart',
  'lib/features/chat/presentation/controllers/chat_sender.dart -> services/privacy/ai_transfer_client_admission.dart',
  'lib/features/chat/presentation/controllers/chat_sender.dart -> services/privacy/ai_transfer_consent.dart',
  'lib/features/chat/presentation/controllers/chat_sender.dart -> services/privacy/ai_transfer_consent_provider.dart',
  'lib/features/chat/presentation/controllers/chat_sender.dart -> services/voice/cloud_tts_service.dart',
  'lib/features/chat/presentation/controllers/hermes_chat_scope.dart -> services/hermes/hermes_crash_decision_provider.dart',
  'lib/features/chat/presentation/controllers/missing_attachment_recovery.dart -> services/app_lifecycle_service.dart',
  'lib/features/chat/presentation/controllers/missing_attachment_recovery.dart -> services/chat/chat_message_history_builder.dart',
  'lib/features/chat/presentation/controllers/missing_attachment_recovery.dart -> services/export/export_service.dart',
  'lib/features/chat/presentation/controllers/missing_attachment_recovery.dart -> services/privacy/ai_transfer_client_admission.dart',
  'lib/features/chat/presentation/controllers/missing_attachment_recovery.dart -> services/voice/cloud_tts_service.dart',
  'lib/features/chat/presentation/desktop/chat_sidebar.dart -> services/sync/sync_unlock_nudge_service.dart',
  'lib/features/chat/presentation/desktop/chat_sidebar.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/chat/presentation/native_controls/hermes_native_control_dialog.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/providers/chat_engine_ports.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/providers/conversation_port_bindings.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/providers/conversation_port_bindings.dart -> services/hermes/hermes_e2e_runtime.dart',
  'lib/features/chat/presentation/providers/conversation_unread_providers.dart -> services/app_lifecycle_service.dart',
  'lib/features/chat/presentation/providers/conversation_unread_providers.dart -> services/chat/chat_message_history_builder.dart',
  'lib/features/chat/presentation/providers/conversation_unread_providers.dart -> services/export/export_service.dart',
  'lib/features/chat/presentation/providers/conversation_unread_providers.dart -> services/privacy/ai_transfer_client_admission.dart',
  'lib/features/chat/presentation/providers/conversation_unread_providers.dart -> services/voice/cloud_tts_service.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/app_lifecycle_service.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/chat/chat_message_history_builder.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/export/export_service.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/hermes/hermes_crash_decision_provider.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/hermes/hermes_e2e_runtime.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/privacy/ai_transfer_client_admission.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/sync/sync_unlock_nudge_service.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/chat/presentation/screens/chat_screen.dart -> services/voice/cloud_tts_service.dart',
  'lib/features/chat/presentation/screens/conversations_list_screen.dart -> services/sync/sync_unlock_nudge_service.dart',
  'lib/features/chat/presentation/screens/conversations_list_screen.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/chat/presentation/screens/new_agent_chat_screen.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/agent_model_access_notice.dart -> services/hermes/hermes_agent_credentials_client.dart',
  'lib/features/chat/presentation/widgets/bubbles/message_actions.dart -> services/app_lifecycle_service.dart',
  'lib/features/chat/presentation/widgets/bubbles/message_actions.dart -> services/chat/chat_message_history_builder.dart',
  'lib/features/chat/presentation/widgets/bubbles/message_actions.dart -> services/export/export_service.dart',
  'lib/features/chat/presentation/widgets/bubbles/message_actions.dart -> services/privacy/ai_transfer_client_admission.dart',
  'lib/features/chat/presentation/widgets/bubbles/message_actions.dart -> services/privacy/ai_transfer_consent.dart',
  'lib/features/chat/presentation/widgets/bubbles/message_actions.dart -> services/privacy/ai_transfer_consent_provider.dart',
  'lib/features/chat/presentation/widgets/bubbles/message_actions.dart -> services/voice/cloud_tts_service.dart',
  'lib/features/chat/presentation/widgets/bubbles/text_bubble.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/chat_agent_run_card.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/chat/presentation/widgets/chat_app_bar.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/chat/presentation/widgets/chat_app_bar.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/chat_input.dart -> services/app_lifecycle_service.dart',
  'lib/features/chat/presentation/widgets/chat_input.dart -> services/chat/chat_message_history_builder.dart',
  'lib/features/chat/presentation/widgets/chat_input.dart -> services/export/export_service.dart',
  'lib/features/chat/presentation/widgets/chat_input.dart -> services/privacy/ai_transfer_client_admission.dart',
  'lib/features/chat/presentation/widgets/chat_input.dart -> services/voice/cloud_tts_service.dart',
  'lib/features/chat/presentation/widgets/conversation_actions.dart -> services/app_lifecycle_service.dart',
  'lib/features/chat/presentation/widgets/conversation_actions.dart -> services/chat/chat_message_history_builder.dart',
  'lib/features/chat/presentation/widgets/conversation_actions.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/conversation_actions.dart -> services/export/export_service.dart',
  'lib/features/chat/presentation/widgets/conversation_actions.dart -> services/privacy/ai_transfer_client_admission.dart',
  'lib/features/chat/presentation/widgets/conversation_actions.dart -> services/voice/cloud_tts_service.dart',
  'lib/features/chat/presentation/widgets/hermes_chat_header.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/hermes_chat_input.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/hermes_delivery_status.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/hermes_message_buttons_bar.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/hermes_message_history.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/hermes_prompt_card.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/hermes_sender_mark.dart -> services/e2e/agent_profile.dart',
  'lib/features/chat/presentation/widgets/message_bubble.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/chat/presentation/widgets/research_progress_section.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/chat/presentation/widgets/runtime_v2_awaiting_status.dart -> services/agent/agent_run_lifecycle.dart',
  'lib/features/e2e/presentation/paired_history_offer.dart -> services/e2e/agent_profile.dart',
  'lib/features/e2e/presentation/widgets/agent_identity_scope.dart -> services/e2e/agent_profile.dart',
  'lib/features/hermes/presentation/screens/hermes_management_screen.dart -> services/e2e/agent_profile.dart',
  'lib/features/hermes/presentation/screens/hermes_management_screen.dart -> services/e2e/e2e_binding_removal.dart',
  'lib/features/hermes/presentation/screens/hermes_management_screen.dart -> services/hermes/hermes_e2e_runtime.dart',
  'lib/features/hermes/presentation/screens/hermes_model_access_page.dart -> services/hermes/hermes_agent_credentials_client.dart',
  'lib/features/hermes/presentation/screens/hermes_model_add_page.dart -> services/hermes/hermes_agent_credentials_client.dart',
  'lib/features/hermes/presentation/widgets/hermes_gateway_section.dart -> services/e2e/agent_profile.dart',
  'lib/features/hermes/presentation/widgets/hermes_server_alerts_row.dart -> services/hermes/hermes_agent_credentials_client.dart',
  'lib/features/hermes/presentation/widgets/model_access_picker.dart -> services/hermes/hermes_agent_credentials_client.dart',
  'lib/features/hermes/presentation/widgets/model_access_problem.dart -> services/hermes/hermes_agent_credentials_client.dart',
  'lib/features/models/presentation/screens/model_selection_screen.dart -> services/e2e/agent_profile.dart',
  'lib/features/models/presentation/widgets/model_picker_agents.dart -> services/e2e/agent_profile.dart',
  'lib/features/self_hosted/presentation/screens/edit_endpoint_screen.dart -> services/api/self_hosted_service.dart',
  'lib/features/settings/presentation/providers/api_key_provider.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/providers/api_key_provider.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/providers/api_key_provider.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/providers/api_key_provider.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/providers/backup_provider.dart -> services/backup/backup_job_context.dart',
  'lib/features/settings/presentation/providers/backup_provider.dart -> services/backup/backup_job_engine.dart',
  'lib/features/settings/presentation/screens/anon_account_setup_screen.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/screens/anon_account_setup_screen.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/screens/anon_account_setup_screen.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/screens/anon_account_setup_screen.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/screens/app_lock_settings_screen.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/features/settings/presentation/screens/app_lock_settings_screen.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/features/settings/presentation/screens/app_lock_settings_screen.dart -> services/logging/log_cleanup_service.dart',
  'lib/features/settings/presentation/screens/app_lock_settings_screen.dart -> services/security/app_lock_service.dart',
  'lib/features/settings/presentation/screens/app_lock_settings_screen.dart -> services/subscription/debug_pro_service.dart',
  'lib/features/settings/presentation/screens/auth_method_screen.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/screens/auth_method_screen.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/screens/auth_method_screen.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/screens/auth_method_screen.dart -> services/sync/sync_unlock_state.dart',
  // Same code, moved out of the screen library (X14-b).
  'lib/features/settings/presentation/screens/backup_remote_config_dialogs.dart -> services/backup/backup_job_context.dart',
  'lib/features/settings/presentation/screens/backup_remote_config_dialogs.dart -> services/backup/backup_job_engine.dart',
  'lib/features/settings/presentation/screens/backup_settings_screen.dart -> services/backup/backup_job_context.dart',
  'lib/features/settings/presentation/screens/backup_settings_screen.dart -> services/backup/backup_job_engine.dart',
  'lib/features/settings/presentation/screens/lock_screen.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/features/settings/presentation/screens/lock_screen.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/features/settings/presentation/screens/lock_screen.dart -> services/logging/log_cleanup_service.dart',
  'lib/features/settings/presentation/screens/lock_screen.dart -> services/security/app_lock_service.dart',
  'lib/features/settings/presentation/screens/lock_screen.dart -> services/subscription/debug_pro_service.dart',
  'lib/features/settings/presentation/screens/log_settings_screen.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/features/settings/presentation/screens/log_settings_screen.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/features/settings/presentation/screens/log_settings_screen.dart -> services/logging/log_cleanup_service.dart',
  'lib/features/settings/presentation/screens/log_settings_screen.dart -> services/security/app_lock_service.dart',
  'lib/features/settings/presentation/screens/log_settings_screen.dart -> services/subscription/debug_pro_service.dart',
  'lib/features/settings/presentation/screens/restore_screen.dart -> services/backup/backup_job_context.dart',
  'lib/features/settings/presentation/screens/restore_screen.dart -> services/backup/backup_job_engine.dart',
  'lib/features/settings/presentation/screens/set_pin_screen.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/features/settings/presentation/screens/set_pin_screen.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/features/settings/presentation/screens/set_pin_screen.dart -> services/logging/log_cleanup_service.dart',
  'lib/features/settings/presentation/screens/set_pin_screen.dart -> services/security/app_lock_service.dart',
  'lib/features/settings/presentation/screens/set_pin_screen.dart -> services/subscription/debug_pro_service.dart',
  'lib/features/settings/presentation/screens/sync_conflicts_screen.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/screens/sync_conflicts_screen.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/screens/sync_conflicts_screen.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/screens/sync_conflicts_screen.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/screens/sync_settings_screen.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/screens/sync_settings_screen.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/screens/sync_settings_screen.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/screens/sync_settings_screen.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/widgets/download_location_controls.dart -> services/file/download_destination_service.dart',
  'lib/features/settings/presentation/widgets/download_location_controls.dart -> services/file/download_location.dart',
  'lib/features/settings/presentation/widgets/initial_sync_choice_dialog.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/widgets/initial_sync_choice_dialog.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/widgets/initial_sync_choice_dialog.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/widgets/initial_sync_choice_dialog.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart -> services/logging/log_cleanup_service.dart',
  'lib/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart -> services/security/app_lock_service.dart',
  'lib/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart -> services/subscription/debug_pro_service.dart',
  'lib/features/settings/presentation/widgets/privacy/ai_transfer_review.dart -> services/privacy/ai_transfer_consent.dart',
  'lib/features/settings/presentation/widgets/privacy/ai_transfer_review.dart -> services/privacy/ai_transfer_consent_provider.dart',
  'lib/features/settings/presentation/widgets/recovery_phrase_display.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/features/settings/presentation/widgets/recovery_phrase_display.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/features/settings/presentation/widgets/recovery_phrase_display.dart -> services/logging/log_cleanup_service.dart',
  'lib/features/settings/presentation/widgets/recovery_phrase_display.dart -> services/security/app_lock_service.dart',
  'lib/features/settings/presentation/widgets/recovery_phrase_display.dart -> services/subscription/debug_pro_service.dart',
  'lib/features/settings/presentation/widgets/sections/about_section.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/features/settings/presentation/widgets/sections/about_section.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/features/settings/presentation/widgets/sections/about_section.dart -> services/logging/log_cleanup_service.dart',
  'lib/features/settings/presentation/widgets/sections/about_section.dart -> services/security/app_lock_service.dart',
  'lib/features/settings/presentation/widgets/sections/about_section.dart -> services/subscription/debug_pro_service.dart',
  'lib/features/settings/presentation/widgets/sections/account_section.dart -> services/subscription/device_management_service.dart',
  'lib/features/settings/presentation/widgets/sections/appearance_section.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/features/settings/presentation/widgets/sections/appearance_section.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/features/settings/presentation/widgets/sections/appearance_section.dart -> services/logging/log_cleanup_service.dart',
  'lib/features/settings/presentation/widgets/sections/appearance_section.dart -> services/security/app_lock_service.dart',
  'lib/features/settings/presentation/widgets/sections/appearance_section.dart -> services/subscription/debug_pro_service.dart',
  'lib/features/settings/presentation/widgets/sections/danger_zone_section.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/widgets/sections/danger_zone_section.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/widgets/sections/danger_zone_section.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/widgets/sections/danger_zone_section.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/widgets/sections/data_section.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/features/settings/presentation/widgets/sections/data_section.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/features/settings/presentation/widgets/sections/data_section.dart -> services/logging/log_cleanup_service.dart',
  'lib/features/settings/presentation/widgets/sections/data_section.dart -> services/security/app_lock_service.dart',
  'lib/features/settings/presentation/widgets/sections/data_section.dart -> services/subscription/debug_pro_service.dart',
  'lib/features/settings/presentation/widgets/sections/data_section.dart -> services/sync/sync_unlock_nudge_service.dart',
  'lib/features/settings/presentation/widgets/sections/data_section.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/widgets/sections/render_mode_section.dart -> services/platform/render_mode_channel.dart',
  'lib/features/settings/presentation/widgets/sections/security_privacy_section.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/features/settings/presentation/widgets/sections/security_privacy_section.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/features/settings/presentation/widgets/sections/security_privacy_section.dart -> services/logging/log_cleanup_service.dart',
  'lib/features/settings/presentation/widgets/sections/security_privacy_section.dart -> services/security/app_lock_service.dart',
  'lib/features/settings/presentation/widgets/sections/security_privacy_section.dart -> services/subscription/debug_pro_service.dart',
  'lib/features/settings/presentation/widgets/settings_profile_card.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/widgets/settings_profile_card.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/widgets/settings_profile_card.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/widgets/settings_profile_card.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/widgets/sync_sections/device_management_section.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/widgets/sync_sections/device_management_section.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/widgets/sync_sections/device_management_section.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/widgets/sync_sections/device_management_section.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/widgets/sync_sections/sync_options_section.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/widgets/sync_sections/sync_options_section.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/widgets/sync_sections/sync_options_section.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/widgets/sync_sections/sync_options_section.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/widgets/sync_sections/sync_status_header.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/widgets/sync_sections/sync_status_header.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/widgets/sync_sections/sync_status_header.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/widgets/sync_sections/sync_status_header.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/widgets/sync_status_indicator.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/widgets/sync_status_indicator.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/widgets/sync_status_indicator.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/widgets/sync_status_indicator.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/settings/presentation/widgets/sync_unlock_prompt_host.dart -> services/sync/api_key_sync_service.dart',
  'lib/features/settings/presentation/widgets/sync_unlock_prompt_host.dart -> services/sync/sync_auth_service.dart',
  'lib/features/settings/presentation/widgets/sync_unlock_prompt_host.dart -> services/sync/sync_conflict_handler.dart',
  'lib/features/settings/presentation/widgets/sync_unlock_prompt_host.dart -> services/sync/sync_unlock_nudge_service.dart',
  'lib/features/settings/presentation/widgets/sync_unlock_prompt_host.dart -> services/sync/sync_unlock_state.dart',
  'lib/features/subscription/presentation/screens/device_management_screen.dart -> services/subscription/device_management_service.dart',
  'lib/features/subscription/presentation/screens/subscription_screen.dart -> services/subscription/revenuecat_service.dart',
  'lib/features/subscription/presentation/widgets/subscription_account_sync_footer.dart -> services/subscription/revenuecat_service.dart',
  'lib/shared/widgets/app_feedback.dart -> services/audio/audio_cue_service.dart',
  'lib/shared/widgets/backup_restore_completion_host.dart -> services/clipboard/rich_clipboard_service.dart',
  'lib/shared/widgets/backup_restore_completion_host.dart -> services/local_data/legacy_guest_workspace_service.dart',
  'lib/shared/widgets/backup_restore_completion_host.dart -> services/logging/log_cleanup_service.dart',
  'lib/shared/widgets/backup_restore_completion_host.dart -> services/security/app_lock_service.dart',
  'lib/shared/widgets/backup_restore_completion_host.dart -> services/subscription/debug_pro_service.dart',
  'lib/shared/widgets/backup_restore_completion_host.dart -> services/sync/sync_unlock_nudge_service.dart',
  'lib/shared/widgets/backup_restore_completion_host.dart -> services/sync/sync_unlock_state.dart',
  'lib/shared/widgets/cloud_account_card.dart -> services/subscription/revenuecat_service.dart',
  'lib/shared/widgets/pending_identity_action_resumer.dart -> services/sync/api_key_sync_service.dart',
  'lib/shared/widgets/pending_identity_action_resumer.dart -> services/sync/sync_auth_service.dart',
  'lib/shared/widgets/pending_identity_action_resumer.dart -> services/sync/sync_conflict_handler.dart',
  'lib/shared/widgets/pending_identity_action_resumer.dart -> services/sync/sync_unlock_state.dart',
  'lib/shared/widgets/sync_locked_banner.dart -> services/sync/sync_unlock_nudge_service.dart',
  'lib/shared/widgets/sync_locked_banner.dart -> services/sync/sync_unlock_state.dart',
  'lib/shared/widgets/upgrade_prompt_sheet.dart -> services/subscription/desktop_subscription_service.dart',
};
