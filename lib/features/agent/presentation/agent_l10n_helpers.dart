// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../core/config/app_icons.dart';
import '../domain/agent_external_action_draft.dart';
import '../domain/agent_failure_taxonomy.dart';
import '../domain/agent_live_trace.dart';
import '../domain/agent_orchestrator_progress.dart';
import '../domain/agent_permission.dart';

/// Friendly-activity families: every registered capability maps to a short
/// human verb phrase ("Checking emails") shown in the chat run card and the
/// run-detail step list. The completeness unit test drives this map from the
/// kernel's registered definitions, so a new capability without a family
/// fails the test instead of silently falling back to the generic label.
enum AgentActivityFamily {
  checkingEmails,
  writingEmail,
  lookingForContact,
  checkingCalendar,
  updatingCalendar,
  lookingInDrive,
  updatingDrive,
  searchingWeb,
  browsingWeb,
  fillingForm,
  readingDocument,
  workingWithData,
  generatingDocument,
  organizingFiles,
  readingImage,
  savingMemory,
  usingSkill,
  savingSkill,
  summarizing,
  listingFiles,
  runningCode,
  editingFile,
  checkingMemory,
  settingReminder,
  creatingImage,
  creatingAudio,
  checkingTime,
  updatingPlan,
  askingUser,
  usingConnector,
}

const Map<String, AgentActivityFamily> agentActivityFamilyByCapability = {
  'agent_mcp_list_servers': AgentActivityFamily.usingConnector,
  'agent_mcp_list_tools': AgentActivityFamily.usingConnector,
  'agent_mcp_call': AgentActivityFamily.usingConnector,
  'agent_run_javascript': AgentActivityFamily.runningCode,
  'agent_ssh_list_targets': AgentActivityFamily.listingFiles,
  'agent_ssh_exec': AgentActivityFamily.runningCode,
  'agent_ssh_job_start': AgentActivityFamily.runningCode,
  'agent_ssh_job_status': AgentActivityFamily.runningCode,
  'agent_ssh_job_stop': AgentActivityFamily.runningCode,
  'agent_ssh_read_file': AgentActivityFamily.readingDocument,
  'agent_ssh_write_file': AgentActivityFamily.editingFile,
  'agent_ssh_shell_open': AgentActivityFamily.runningCode,
  'agent_ssh_shell_write': AgentActivityFamily.runningCode,
  'agent_ssh_shell_read': AgentActivityFamily.runningCode,
  'agent_ssh_shell_close': AgentActivityFamily.runningCode,
  'agent_ssh_sftp_list': AgentActivityFamily.listingFiles,
  'agent_ssh_sftp_download': AgentActivityFamily.readingDocument,
  'agent_ssh_sftp_upload': AgentActivityFamily.editingFile,
  'agent_ssh_sftp_mutate': AgentActivityFamily.organizingFiles,
  'agent_ssh_forward_start': AgentActivityFamily.runningCode,
  'agent_ssh_forward_stop': AgentActivityFamily.runningCode,
  // Gmail / email
  'agent_connector_list_gmail_inbox': AgentActivityFamily.checkingEmails,
  'agent_connector_search_gmail': AgentActivityFamily.checkingEmails,
  'agent_connector_draft_gmail_draft_create': AgentActivityFamily.writingEmail,
  'agent_connector_execute_gmail_draft_create':
      AgentActivityFamily.writingEmail,
  'agent_connector_draft_gmail_send': AgentActivityFamily.writingEmail,
  'agent_connector_execute_gmail_send': AgentActivityFamily.writingEmail,
  'agent_workspace_create_email_draft': AgentActivityFamily.writingEmail,
  // Contacts
  'agent_connector_resolve_recipients': AgentActivityFamily.lookingForContact,
  // Calendar
  'agent_connector_list_calendar_events': AgentActivityFamily.checkingCalendar,
  'agent_connector_find_calendar_availability':
      AgentActivityFamily.checkingCalendar,
  'agent_connector_draft_calendar_event_create':
      AgentActivityFamily.updatingCalendar,
  'agent_connector_execute_calendar_event_create':
      AgentActivityFamily.updatingCalendar,
  'agent_connector_draft_calendar_event_update':
      AgentActivityFamily.updatingCalendar,
  'agent_connector_execute_calendar_event_update':
      AgentActivityFamily.updatingCalendar,
  'agent_connector_draft_calendar_event_delete':
      AgentActivityFamily.updatingCalendar,
  'agent_connector_execute_calendar_event_delete':
      AgentActivityFamily.updatingCalendar,
  'agent_workspace_create_calendar_event_draft':
      AgentActivityFamily.updatingCalendar,
  // Drive
  'agent_connector_search_drive_metadata': AgentActivityFamily.lookingInDrive,
  'agent_connector_fetch_content': AgentActivityFamily.lookingInDrive,
  'agent_connector_import_drive_file_to_workspace':
      AgentActivityFamily.lookingInDrive,
  'agent_connector_import_drive_file_to_project':
      AgentActivityFamily.lookingInDrive,
  'agent_connector_draft_drive_upload': AgentActivityFamily.updatingDrive,
  'agent_connector_execute_drive_upload': AgentActivityFamily.updatingDrive,
  'agent_connector_draft_drive_share': AgentActivityFamily.updatingDrive,
  'agent_connector_execute_drive_share': AgentActivityFamily.updatingDrive,
  'agent_connector_draft_drive_move': AgentActivityFamily.updatingDrive,
  'agent_connector_execute_drive_move': AgentActivityFamily.updatingDrive,
  'agent_connector_draft_drive_delete': AgentActivityFamily.updatingDrive,
  'agent_connector_execute_drive_delete': AgentActivityFamily.updatingDrive,
  // Web
  'agent_web_search': AgentActivityFamily.searchingWeb,
  'agent_web_research_sources': AgentActivityFamily.searchingWeb,
  'agent_fetch_url': AgentActivityFamily.browsingWeb,
  // Retired browser v1 tools: kept so runs recorded before v2 still render
  // friendly titles.
  'agent_browser_open_page': AgentActivityFamily.browsingWeb,
  'agent_browser_inspect_page': AgentActivityFamily.browsingWeb,
  'agent_browser_get_visible_links': AgentActivityFamily.browsingWeb,
  'agent_browser_follow_link': AgentActivityFamily.browsingWeb,
  'agent_browser_summarize_page': AgentActivityFamily.browsingWeb,
  'agent_browser_inspect_forms': AgentActivityFamily.fillingForm,
  'agent_browser_draft_form_fill': AgentActivityFamily.fillingForm,
  'agent_browser_apply_form_fill_draft': AgentActivityFamily.fillingForm,
  'agent_browser_draft_submit': AgentActivityFamily.fillingForm,
  'agent_browser_execute_submit_draft': AgentActivityFamily.fillingForm,
  'agent_browser_open': AgentActivityFamily.browsingWeb,
  'agent_browser_snapshot': AgentActivityFamily.browsingWeb,
  'agent_browser_search': AgentActivityFamily.browsingWeb,
  'agent_browser_find': AgentActivityFamily.browsingWeb,
  'agent_browser_dropdown_options': AgentActivityFamily.browsingWeb,
  'agent_browser_dialog_inspect': AgentActivityFamily.browsingWeb,
  'agent_browser_click': AgentActivityFamily.browsingWeb,
  'agent_browser_press': AgentActivityFamily.browsingWeb,
  'agent_browser_scroll': AgentActivityFamily.browsingWeb,
  'agent_browser_navigate': AgentActivityFamily.browsingWeb,
  'agent_browser_wait': AgentActivityFamily.browsingWeb,
  'agent_browser_extract': AgentActivityFamily.browsingWeb,
  'agent_browser_screenshot': AgentActivityFamily.browsingWeb,
  'agent_browser_dialog': AgentActivityFamily.browsingWeb,
  'agent_browser_close': AgentActivityFamily.browsingWeb,
  'agent_browser_type': AgentActivityFamily.fillingForm,
  'agent_browser_select': AgentActivityFamily.fillingForm,
  'agent_browser_check': AgentActivityFamily.fillingForm,
  // Documents
  'agent_workspace_read_file': AgentActivityFamily.readingDocument,
  'agent_workspace_extract_document': AgentActivityFamily.readingDocument,
  'agent_project_read_file': AgentActivityFamily.readingDocument,
  'agent_project_document_outline': AgentActivityFamily.readingDocument,
  'agent_project_compare_document_versions':
      AgentActivityFamily.readingDocument,
  // Data / spreadsheets
  'agent_workspace_parse_csv': AgentActivityFamily.workingWithData,
  'agent_workspace_profile_table': AgentActivityFamily.workingWithData,
  'agent_workspace_query_table': AgentActivityFamily.workingWithData,
  'agent_workspace_transform_table': AgentActivityFamily.workingWithData,
  'agent_workspace_parse_json': AgentActivityFamily.workingWithData,
  // Artifacts / document generation
  'agent_workspace_create_artifact': AgentActivityFamily.generatingDocument,
  'agent_workspace_write_markdown_artifact':
      AgentActivityFamily.generatingDocument,
  'agent_workspace_write_text_artifact': AgentActivityFamily.generatingDocument,
  'agent_workspace_write_json_artifact': AgentActivityFamily.generatingDocument,
  'agent_workspace_write_csv_artifact': AgentActivityFamily.generatingDocument,
  'agent_workspace_write_docx_artifact': AgentActivityFamily.generatingDocument,
  'agent_workspace_write_xlsx_artifact': AgentActivityFamily.generatingDocument,
  'agent_workspace_write_pptx_artifact': AgentActivityFamily.generatingDocument,
  'agent_workspace_write_pdf_artifact': AgentActivityFamily.generatingDocument,
  'agent_workspace_write_note': AgentActivityFamily.generatingDocument,
  'agent_project_write_text_file': AgentActivityFamily.generatingDocument,
  'agent_project_rewrite_document_section':
      AgentActivityFamily.generatingDocument,
  // File operations
  'agent_workspace_rename_file': AgentActivityFamily.organizingFiles,
  'agent_workspace_copy_file': AgentActivityFamily.organizingFiles,
  'agent_workspace_move_file': AgentActivityFamily.organizingFiles,
  'agent_project_copy_file': AgentActivityFamily.organizingFiles,
  'agent_project_rename_file': AgentActivityFamily.organizingFiles,
  'agent_project_move_file': AgentActivityFamily.organizingFiles,
  'agent_project_delete_file': AgentActivityFamily.organizingFiles,
  'agent_project_execute_delete_file': AgentActivityFamily.organizingFiles,
  // Images / OCR
  'agent_workspace_extract_ocr': AgentActivityFamily.readingImage,
  'agent_workspace_annotate_ui_screenshot': AgentActivityFamily.readingImage,
  'agent_project_extract_ocr': AgentActivityFamily.readingImage,
  'agent_project_annotate_ui_screenshot': AgentActivityFamily.readingImage,
  'agent_project_view_image': AgentActivityFamily.readingImage,
  // Memory
  'agent_memory_remember': AgentActivityFamily.savingMemory,
  // Skills
  'agent_skill_list': AgentActivityFamily.usingSkill,
  'agent_skill_read': AgentActivityFamily.usingSkill,
  'agent_skill_save': AgentActivityFamily.savingSkill,
  // Summaries
  'agent_workspace_summarize_document': AgentActivityFamily.summarizing,
  'agent_workspace_create_agenda_summary': AgentActivityFamily.summarizing,
  'agent_workspace_create_email_follow_up_suggestions':
      AgentActivityFamily.summarizing,
  // Listing
  'agent_workspace_list_files': AgentActivityFamily.listingFiles,
  'agent_project_list_files': AgentActivityFamily.listingFiles,
  // Precise edits
  'agent_project_edit_file': AgentActivityFamily.editingFile,
  'agent_workspace_edit_file': AgentActivityFamily.editingFile,
  // Memory recall
  'agent_memory_search': AgentActivityFamily.checkingMemory,
  // Reminders and notifications
  'agent_schedule_reminder': AgentActivityFamily.settingReminder,
  'agent_schedule_task': AgentActivityFamily.settingReminder,
  'agent_list_scheduled_tasks': AgentActivityFamily.settingReminder,
  'agent_update_scheduled_task': AgentActivityFamily.settingReminder,
  'agent_cancel_scheduled_task': AgentActivityFamily.settingReminder,
  'agent_list_reminders': AgentActivityFamily.settingReminder,
  'agent_cancel_reminder': AgentActivityFamily.settingReminder,
  'agent_notify': AgentActivityFamily.settingReminder,
  'agent_current_time': AgentActivityFamily.checkingTime,
  // Interaction
  'agent_update_plan': AgentActivityFamily.updatingPlan,
  'agent_ask_user': AgentActivityFamily.askingUser,
  // Media
  'agent_generate_image': AgentActivityFamily.creatingImage,
  'agent_text_to_speech': AgentActivityFamily.creatingAudio,
  'agent_workspace_view_image': AgentActivityFamily.readingImage,
};

/// Friendly one-line description of what the agent is doing right now, in
/// priority order: capability family, then targeted phrasing, then the raw
/// orchestrator action, then a generic fallback. Never surfaces raw
/// capability identifiers.
String agentActivityLabel(
  AppLocalizations l10n, {
  required String action,
  String? capability,
  String? target,
}) {
  final family = agentActivityFamilyByCapability[capability];
  if (family != null) {
    return switch (family) {
      AgentActivityFamily.checkingEmails => l10n.agentActivityCheckingEmails,
      AgentActivityFamily.writingEmail => l10n.agentActivityWritingEmail,
      AgentActivityFamily.lookingForContact =>
        l10n.agentActivityLookingForContact,
      AgentActivityFamily.checkingCalendar =>
        l10n.agentActivityCheckingCalendar,
      AgentActivityFamily.updatingCalendar =>
        l10n.agentActivityUpdatingCalendar,
      AgentActivityFamily.lookingInDrive => l10n.agentActivityLookingInDrive,
      AgentActivityFamily.updatingDrive => l10n.agentActivityUpdatingDrive,
      AgentActivityFamily.searchingWeb =>
        target == null
            ? l10n.agentProgressSearchingWeb
            : l10n.agentActivitySearchingFor(target),
      AgentActivityFamily.browsingWeb =>
        target == null
            ? l10n.agentActivityBrowsingWeb
            : l10n.agentActivityBrowsingWebsite(target),
      AgentActivityFamily.fillingForm => l10n.agentActivityFillingForm,
      AgentActivityFamily.readingDocument =>
        target == null
            ? l10n.agentProgressReadingFile
            : l10n.agentActivityParsingDocument(target),
      AgentActivityFamily.workingWithData => l10n.agentActivityWorkingWithData,
      AgentActivityFamily.generatingDocument =>
        target == null
            ? l10n.agentActivityGeneratingDocument
            : l10n.agentActivityWritingFile(target),
      AgentActivityFamily.organizingFiles => l10n.agentActivityOrganizingFiles,
      AgentActivityFamily.readingImage => l10n.agentActivityReadingImage,
      AgentActivityFamily.savingMemory => l10n.agentActivitySavingMemory,
      AgentActivityFamily.usingSkill => l10n.agentActivityUsingSkill,
      AgentActivityFamily.savingSkill => l10n.agentActivitySavingSkill,
      AgentActivityFamily.summarizing => l10n.agentActivitySummarizing,
      AgentActivityFamily.listingFiles => l10n.agentActivityListingFiles,
      AgentActivityFamily.runningCode => l10n.agentCapabilityRanCode,
      AgentActivityFamily.editingFile => l10n.agentActivityEditingFile,
      AgentActivityFamily.checkingMemory => l10n.agentActivityCheckingMemory,
      AgentActivityFamily.settingReminder => l10n.agentActivitySettingReminder,
      AgentActivityFamily.creatingImage => l10n.agentActivityCreatingImage,
      AgentActivityFamily.creatingAudio => l10n.agentActivityCreatingAudio,
      AgentActivityFamily.checkingTime => l10n.agentActivityCheckingTime,
      AgentActivityFamily.updatingPlan => l10n.agentActivityPlanningNextStep,
      AgentActivityFamily.askingUser => l10n.agentActivityWaitingForFeedback,
      AgentActivityFamily.usingConnector => l10n.agentActivityUsingConnector,
    };
  }

  final capabilityName = capability ?? '';
  if (action == AgentOrchestratorProgress.searchingWeb ||
      capabilityName.contains('web_search')) {
    return target == null
        ? l10n.agentProgressSearchingWeb
        : l10n.agentActivitySearchingFor(target);
  }
  if (action == AgentOrchestratorProgress.fetchingUrl ||
      capabilityName.contains('url_fetch')) {
    return target == null
        ? l10n.agentActivityBrowsingWeb
        : l10n.agentActivityBrowsingWebsite(target);
  }
  if (action == AgentOrchestratorProgress.readingFile ||
      capabilityName.contains('workspace_read') ||
      capabilityName.contains('extract_document') ||
      capabilityName.contains('parse_')) {
    return target == null
        ? l10n.agentProgressReadingFile
        : l10n.agentActivityParsingDocument(target);
  }
  if (action == AgentOrchestratorProgress.writingArtifact ||
      capabilityName.contains('artifact') ||
      capabilityName.contains('create_note')) {
    return target == null
        ? l10n.agentActivityGeneratingDocument
        : l10n.agentActivityWritingFile(target);
  }
  if (action == AgentOrchestratorProgress.planning) {
    return l10n.agentActivityPlanningNextStep;
  }
  if (action == AgentOrchestratorProgress.updatingProfile) {
    return l10n.agentActivityUpdatingProfile;
  }
  return agentActivityActionLabel(l10n, action);
}

/// Action-specific browser labels never interpolate model-provided input.
/// Only a previously validated host may accompany navigation.
String? agentBrowserDoneLabel(
  AppLocalizations l10n, {
  required String? toolName,
  String? target,
  Map<String, Object?> arguments = const {},
}) {
  final name = toolName?.replaceFirst(RegExp(r'^agent_'), '');
  if (name == null || !name.startsWith('browser_')) return null;
  if (name == 'browser_navigate' || name == 'browser_open') {
    return target == null
        ? l10n.agentActivityDoneBrowsedWeb
        : l10n.agentActivityDoneOpenedSite(target);
  }
  if (const {
    'browser_type',
    'browser_select',
    'browser_check',
  }.contains(name)) {
    return l10n.agentActivityDoneFilledForm;
  }
  final action = switch (name) {
    'browser_snapshot' ||
    'browser_extract' ||
    'browser_dropdown_options' => 'read',
    'browser_search' || 'browser_find' => 'search',
    'browser_click' => 'click',
    'browser_scroll' => 'scroll',
    'browser_press' => 'press',
    'browser_dialog_inspect' => 'inspect',
    'browser_dialog' => arguments['action'] == 'inspect' ? 'inspect' : 'dialog',
    'browser_vision' || 'browser_screenshot' => 'screenshot',
    'browser_tabs' => switch (arguments['action']) {
      'open' => 'openTab',
      'switch' => 'switchTab',
      'close' => 'closeTab',
      _ => 'tabs',
    },
    'browser_back' => 'back',
    'browser_forward' => 'forward',
    'browser_reload' => 'reload',
    'browser_close' => 'close',
    'browser_wait' => 'wait',
    'browser_get_images' => 'images',
    'browser_console' => 'console',
    'browser_upload' => 'upload',
    'browser_checkpoint' => 'checkpoint',
    _ => null,
  };
  return action == null ? null : l10n.agentBrowserActionDone(action);
}

/// Past-tense counterpart of [agentActivityLabel] for finished capability
/// steps ("Searched the web", "Opened example.com"). Returns null when the
/// capability has no friendly family so callers keep their own fallback.
///
/// [target] must already be sanitized display text (a host name); it is only
/// used by families whose finished phrasing names a place.
String? agentActivityDoneLabel(
  AppLocalizations l10n, {
  required String? capability,
  String? target,
}) {
  final browser = agentBrowserDoneLabel(
    l10n,
    toolName: capability,
    target: target,
  );
  if (browser != null) return browser;
  final family = agentActivityFamilyByCapability[capability];
  if (family == null) return null;
  return switch (family) {
    AgentActivityFamily.checkingEmails => l10n.agentActivityDoneCheckedEmails,
    AgentActivityFamily.writingEmail => l10n.agentActivityDoneWroteEmail,
    AgentActivityFamily.lookingForContact =>
      l10n.agentActivityDoneLookedForContact,
    AgentActivityFamily.checkingCalendar =>
      l10n.agentActivityDoneCheckedCalendar,
    AgentActivityFamily.updatingCalendar =>
      l10n.agentActivityDoneUpdatedCalendar,
    AgentActivityFamily.lookingInDrive => l10n.agentActivityDoneLookedInDrive,
    AgentActivityFamily.updatingDrive => l10n.agentActivityDoneUpdatedDrive,
    AgentActivityFamily.searchingWeb => l10n.agentActivityDoneSearchedWeb,
    AgentActivityFamily.browsingWeb =>
      target == null
          ? l10n.agentActivityDoneBrowsedWeb
          : l10n.agentActivityDoneOpenedSite(target),
    AgentActivityFamily.fillingForm => l10n.agentActivityDoneFilledForm,
    AgentActivityFamily.readingDocument => l10n.agentActivityDoneReadDocument,
    AgentActivityFamily.workingWithData => l10n.agentActivityDoneWorkedWithData,
    AgentActivityFamily.generatingDocument =>
      l10n.agentActivityDoneGeneratedDocument,
    AgentActivityFamily.organizingFiles => l10n.agentActivityDoneOrganizedFiles,
    AgentActivityFamily.readingImage => l10n.agentActivityDoneReadImage,
    AgentActivityFamily.savingMemory => l10n.agentActivityDoneSavedMemory,
    AgentActivityFamily.summarizing => l10n.agentActivityDoneSummarized,
    AgentActivityFamily.listingFiles => l10n.agentActivityDoneListedFiles,
    AgentActivityFamily.usingSkill => l10n.agentActivityDoneUsedSkill,
    AgentActivityFamily.savingSkill => l10n.agentActivityDoneSavedSkill,
    // The sandbox's activity label is already past tense ("Ran code").
    AgentActivityFamily.runningCode => l10n.agentCapabilityRanCode,
    AgentActivityFamily.editingFile => l10n.agentActivityDoneEditedFile,
    AgentActivityFamily.checkingMemory => l10n.agentActivityDoneSearchedMemory,
    AgentActivityFamily.settingReminder => l10n.agentActivityDoneSetReminder,
    AgentActivityFamily.creatingImage => l10n.agentActivityDoneCreatedImage,
    AgentActivityFamily.creatingAudio => l10n.agentActivityDoneCreatedAudio,
    AgentActivityFamily.checkingTime => l10n.agentActivityDoneCheckedTime,
    AgentActivityFamily.updatingPlan => l10n.agentActivityDoneUpdatedPlan,
    AgentActivityFamily.askingUser => l10n.agentActivityDoneAskedQuestion,
    AgentActivityFamily.usingConnector => l10n.agentActivityDoneUsedConnector,
  };
}

String agentActivityActionLabel(AppLocalizations l10n, String action) {
  return switch (action) {
    AgentOrchestratorProgress.planning => l10n.agentProgressPlanning,
    AgentOrchestratorProgress.readingFile => l10n.agentProgressReadingFile,
    AgentOrchestratorProgress.searchingWeb => l10n.agentProgressSearchingWeb,
    AgentOrchestratorProgress.fetchingUrl => l10n.agentProgressFetchingUrl,
    AgentOrchestratorProgress.writingArtifact =>
      l10n.agentProgressWritingArtifact,
    AgentOrchestratorProgress.verifying => l10n.agentProgressVerifying,
    AgentOrchestratorProgress.updatingProfile =>
      l10n.agentActivityUpdatingProfile,
    AgentOrchestratorProgress.waitingForPermission =>
      l10n.agentProgressWaitingForPermission,
    AgentOrchestratorProgress.waitingForBrowserRecovery =>
      l10n.agentBrowserRecoveryStatus,
    AgentOrchestratorProgress.waitingForFeedback =>
      l10n.agentActivityWaitingForFeedback,
    AgentOrchestratorProgress.retrying => l10n.agentProgressRetrying,
    AgentOrchestratorProgress.completed => l10n.agentProgressCompleted,
    AgentOrchestratorProgress.failed => l10n.agentProgressFailed,
    AgentOrchestratorProgress.cancelled => l10n.agentProgressCancelled,
    AgentOrchestratorProgress.interrupted => l10n.agentProgressInterrupted,
    _ => l10n.agentActivityWorkingGeneric,
  };
}

IconData agentActivityIcon(String action, String? capability) {
  final family = agentActivityFamilyByCapability[capability];
  if (family != null) {
    return switch (family) {
      AgentActivityFamily.checkingEmails ||
      AgentActivityFamily.writingEmail => AppIcons.emailOutlined,
      AgentActivityFamily.lookingForContact => AppIcons.personOutline,
      AgentActivityFamily.checkingCalendar ||
      AgentActivityFamily.updatingCalendar => AppIcons.calendarToday,
      AgentActivityFamily.lookingInDrive ||
      AgentActivityFamily.updatingDrive => AppIcons.cloudOutlined,
      AgentActivityFamily.searchingWeb => AppIcons.search,
      AgentActivityFamily.browsingWeb ||
      AgentActivityFamily.fillingForm => AppIcons.travelExplore,
      AgentActivityFamily.readingDocument ||
      AgentActivityFamily.summarizing => AppIcons.descriptionOutlined,
      AgentActivityFamily.workingWithData => AppIcons.tableChart,
      AgentActivityFamily.generatingDocument => AppIcons.saveOutlined,
      AgentActivityFamily.organizingFiles ||
      AgentActivityFamily.listingFiles => AppIcons.folderOpenOutlined,
      AgentActivityFamily.readingImage => AppIcons.image,
      AgentActivityFamily.runningCode => AppIcons.tableChart,
      AgentActivityFamily.usingSkill ||
      AgentActivityFamily.savingSkill => AppIcons.bookOpen,
      AgentActivityFamily.savingMemory ||
      AgentActivityFamily.checkingMemory => AppIcons.memory,
      AgentActivityFamily.editingFile => AppIcons.saveOutlined,
      AgentActivityFamily.settingReminder ||
      AgentActivityFamily.checkingTime => AppIcons.calendarToday,
      AgentActivityFamily.creatingImage => AppIcons.image,
      AgentActivityFamily.creatingAudio => AppIcons.autoFixHigh,
      AgentActivityFamily.updatingPlan => AppIcons.listChecks,
      AgentActivityFamily.askingUser => AppIcons.chatBubbleOutline,
      AgentActivityFamily.usingConnector => AppIcons.link,
    };
  }

  final capabilityName = capability ?? '';
  if (action == AgentOrchestratorProgress.searchingWeb ||
      capabilityName.contains('web_search')) {
    return AppIcons.search;
  }
  if (action == AgentOrchestratorProgress.fetchingUrl ||
      capabilityName.contains('url_fetch')) {
    return AppIcons.travelExplore;
  }
  if (action == AgentOrchestratorProgress.readingFile ||
      capabilityName.contains('workspace_read') ||
      capabilityName.contains('extract_document') ||
      capabilityName.contains('parse_')) {
    return AppIcons.descriptionOutlined;
  }
  if (action == AgentOrchestratorProgress.writingArtifact ||
      capabilityName.contains('artifact') ||
      capabilityName.contains('create_note')) {
    return AppIcons.saveOutlined;
  }
  if (action == AgentOrchestratorProgress.updatingProfile) {
    return AppIcons.personOutline;
  }
  if (action == AgentOrchestratorProgress.verifying) {
    return AppIcons.checkCircleOutline;
  }
  if (action == AgentOrchestratorProgress.waitingForPermission) {
    return AppIcons.shieldOutlined;
  }
  if (action == AgentOrchestratorProgress.waitingForBrowserRecovery) {
    return AppIcons.travelExplore;
  }
  if (action == AgentOrchestratorProgress.waitingForFeedback) {
    return AppIcons.pause;
  }
  return AppIcons.autoAwesome;
}

/// Best human-readable target (hostname, file name, query) from a live
/// trace entry's sanitized fields.
String? agentActivityTargetFromTrace(AgentRunLiveTraceEntry entry) {
  final fields = {...entry.parameters, ...entry.result};
  for (final key in const [
    'query',
    'search_query',
    'url',
    'website',
    'host',
    'file_name',
    'filename',
    'title',
    'path',
  ]) {
    final value = fields[key];
    final target = agentActivityDisplayTarget(value);
    if (target != null) return target;
  }
  return null;
}

String? agentActivityDisplayTarget(Object? value) {
  if (value == null) return null;
  final raw = value.toString().trim();
  if (raw.isEmpty) return null;
  final uri = Uri.tryParse(raw);
  if (uri != null && uri.host.isNotEmpty) {
    return uri.host;
  }
  final fileName = raw.split(RegExp(r'[\\/]')).last.trim();
  final display = fileName.isEmpty ? raw : fileName;
  if (display.length <= 72) return display;
  return '${display.substring(0, 69)}...';
}

String agentCapabilityLabel(AppLocalizations l10n, String capability) {
  return switch (capability) {
    'agent_orchestrator' => l10n.agentRunCapabilityOrchestrator,
    'deep_research' ||
    'agent_research_plan' => l10n.agentRunCapabilityDeepResearch,
    'agent_workspace_list_files' => l10n.agentCapabilityWorkspaceListFiles,
    'agent_workspace_read_file' => l10n.agentCapabilityWorkspaceReadFile,
    'agent_workspace_rename_file' => l10n.agentCapabilityWorkspaceRenameFile,
    'agent_workspace_copy_file' => l10n.agentCapabilityWorkspaceCopyFile,
    'agent_workspace_move_file' => l10n.agentCapabilityWorkspaceMoveFile,
    'agent_workspace_extract_document' =>
      l10n.agentCapabilityWorkspaceExtractDocument,
    'agent_workspace_extract_ocr' => l10n.agentCapabilityWorkspaceExtractOcr,
    'agent_workspace_annotate_ui_screenshot' =>
      l10n.agentCapabilityWorkspaceAnnotateUiScreenshot,
    'agent_workspace_summarize_document' =>
      l10n.agentCapabilityWorkspaceSummarizeDocument,
    'agent_workspace_parse_csv' => l10n.agentCapabilityWorkspaceParseCsv,
    'agent_workspace_profile_table' =>
      l10n.agentCapabilityWorkspaceProfileTable,
    'agent_workspace_query_table' => l10n.agentCapabilityWorkspaceQueryTable,
    'agent_workspace_transform_table' =>
      l10n.agentCapabilityWorkspaceTransformTable,
    'agent_workspace_parse_json' => l10n.agentCapabilityWorkspaceParseJson,
    'agent_workspace_create_artifact' =>
      l10n.agentCapabilityWorkspaceCreateArtifact,
    'agent_workspace_write_markdown_artifact' =>
      l10n.agentCapabilityWorkspaceWriteMarkdownArtifact,
    'agent_workspace_write_text_artifact' =>
      l10n.agentCapabilityWorkspaceWriteTextArtifact,
    'agent_workspace_write_json_artifact' =>
      l10n.agentCapabilityWorkspaceWriteJsonArtifact,
    'agent_workspace_write_csv_artifact' =>
      l10n.agentCapabilityWorkspaceWriteCsvArtifact,
    'agent_workspace_write_docx_artifact' =>
      l10n.agentCapabilityWorkspaceWriteDocxArtifact,
    'agent_workspace_write_xlsx_artifact' =>
      l10n.agentCapabilityWorkspaceWriteXlsxArtifact,
    'agent_workspace_write_pptx_artifact' =>
      l10n.agentCapabilityWorkspaceWritePptxArtifact,
    'agent_workspace_write_pdf_artifact' =>
      l10n.agentCapabilityWorkspaceWritePdfArtifact,
    'agent_workspace_write_note' => l10n.agentCapabilityWorkspaceWriteNote,
    'agent_workspace_create_email_draft' =>
      l10n.agentCapabilityWorkspaceCreateEmailDraft,
    'agent_workspace_create_calendar_event_draft' =>
      l10n.agentCapabilityWorkspaceCreateCalendarEventDraft,
    'agent_project_list_files' => l10n.agentCapabilityProjectListFiles,
    'agent_project_read_file' => l10n.agentCapabilityProjectReadFile,
    'agent_project_extract_ocr' => l10n.agentCapabilityProjectExtractOcr,
    'agent_project_annotate_ui_screenshot' =>
      l10n.agentCapabilityProjectAnnotateUiScreenshot,
    'agent_project_write_text_file' => l10n.agentCapabilityProjectWriteTextFile,
    'agent_project_copy_file' => l10n.agentCapabilityProjectCopyFile,
    'agent_project_rename_file' => l10n.agentCapabilityProjectRenameFile,
    'agent_project_move_file' => l10n.agentCapabilityProjectMoveFile,
    'agent_project_delete_file' => l10n.agentCapabilityProjectDeleteFile,
    'agent_project_execute_delete_file' =>
      l10n.agentCapabilityProjectExecuteDeleteFile,
    'agent_project_document_outline' =>
      l10n.agentCapabilityProjectDocumentOutline,
    'agent_project_rewrite_document_section' =>
      l10n.agentCapabilityProjectRewriteDocumentSection,
    'agent_project_compare_document_versions' =>
      l10n.agentCapabilityProjectCompareDocumentVersions,
    'agent_connector_import_drive_file_to_workspace' =>
      l10n.agentCapabilityConnectorImportDriveFileToWorkspace,
    'agent_connector_import_drive_file_to_project' =>
      l10n.agentCapabilityConnectorImportDriveFileToProject,
    'agent_connector_draft_gmail_draft_create' =>
      l10n.agentCapabilityConnectorDraftGmailDraftCreate,
    'agent_connector_execute_gmail_draft_create' =>
      l10n.agentCapabilityConnectorExecuteGmailDraftCreate,
    'agent_web_search' => l10n.agentCapabilityWebSearch,
    'agent_web_research_sources' => l10n.agentCapabilityWebResearchSources,
    'agent_fetch_url' => l10n.agentCapabilityFetchUrl,
    'agent_run_javascript' => l10n.agentCapabilityRanCode,
    'agent_mcp_list_servers' ||
    'agent_mcp_list_tools' ||
    'agent_mcp_call' => l10n.agentActivityUsingConnector,
    'agent_browser_click' ||
    'agent_browser_press' => l10n.agentActivityBrowsingWeb,
    'agent_browser_type' ||
    'agent_browser_select' ||
    'agent_browser_check' => l10n.agentActivityFillingForm,
    _ => safeAgentIdentifierLabel(capability),
  };
}

String agentPermissionCategoryLabel(
  AppLocalizations l10n,
  AgentPermissionCategory category,
) {
  return switch (category) {
    AgentPermissionCategory.workspaceMetadataList =>
      l10n.agentPermissionCategoryWorkspaceMetadataList,
    AgentPermissionCategory.workspaceContentRead =>
      l10n.agentPermissionCategoryWorkspaceContentRead,
    AgentPermissionCategory.workspaceArtifactWrite =>
      l10n.agentPermissionCategoryWorkspaceArtifactWrite,
    AgentPermissionCategory.projectVaultRead =>
      l10n.agentPermissionCategoryProjectVaultRead,
    AgentPermissionCategory.projectVaultWrite =>
      l10n.agentPermissionCategoryProjectVaultWrite,
    AgentPermissionCategory.webSearch => l10n.agentPermissionCategoryWebSearch,
    AgentPermissionCategory.urlFetch => l10n.agentPermissionCategoryUrlFetch,
    AgentPermissionCategory.exportShare =>
      l10n.agentPermissionCategoryExportShare,
    AgentPermissionCategory.connectorMetadataRead =>
      l10n.agentPermissionCategoryConnectorMetadataRead,
    AgentPermissionCategory.connectorContentRead =>
      l10n.agentPermissionCategoryConnectorContentRead,
    AgentPermissionCategory.connectorExternalWrite =>
      l10n.agentPermissionCategoryConnectorExternalWrite,
    AgentPermissionCategory.browserInspect =>
      l10n.agentPermissionCategoryBrowserInspect,
    AgentPermissionCategory.browserInteract =>
      l10n.agentPermissionCategoryBrowserInteract,
    AgentPermissionCategory.browserSubmit =>
      l10n.agentPermissionCategoryBrowserSubmit,
    AgentPermissionCategory.ocrImageExtraction =>
      l10n.agentPermissionCategoryOcrImageExtraction,
    AgentPermissionCategory.memoryRead =>
      l10n.agentPermissionCategoryMemoryRead,
    AgentPermissionCategory.memoryWrite =>
      l10n.agentPermissionCategoryMemoryWrite,
    AgentPermissionCategory.historyRead =>
      l10n.agentPermissionCategoryHistoryRead,
    AgentPermissionCategory.sshAccess => l10n.sshGrantChat,
    AgentPermissionCategory.codeExecution =>
      l10n.agentPermissionCategoryCodeExecution,
    AgentPermissionCategory.deviceNotification =>
      l10n.agentPermissionCategoryDeviceNotification,
    AgentPermissionCategory.mcpToolCall =>
      l10n.agentPermissionCategoryMcpToolCall,
  };
}

String agentFailureCategoryLabel(
  AppLocalizations l10n,
  AgentFailureCategory category,
) {
  return switch (category) {
    AgentFailureCategory.blockedLogin => l10n.agentFailureCategoryBlockedLogin,
    AgentFailureCategory.captchaRequired =>
      l10n.agentFailureCategoryCaptchaRequired,
    AgentFailureCategory.missingInput => l10n.agentFailureCategoryMissingInput,
    AgentFailureCategory.unsupportedOperation =>
      l10n.agentFailureCategoryUnsupportedOperation,
    AgentFailureCategory.ambiguousTarget =>
      l10n.agentFailureCategoryAmbiguousTarget,
    AgentFailureCategory.permissionDenied =>
      l10n.agentFailureCategoryPermissionDenied,
    AgentFailureCategory.scopeMissing => l10n.agentFailureCategoryScopeMissing,
    AgentFailureCategory.network => l10n.agentFailureCategoryNetwork,
    AgentFailureCategory.rateLimited => l10n.agentFailureCategoryRateLimited,
    AgentFailureCategory.confirmationRequired =>
      l10n.agentFailureCategoryConfirmationRequired,
    AgentFailureCategory.staleRevision =>
      l10n.agentFailureCategoryStaleRevision,
    AgentFailureCategory.interrupted => l10n.agentFailureCategoryInterrupted,
  };
}

String? agentFailureRecoveryHint(
  AppLocalizations l10n,
  AgentFailureCategory? category,
) {
  if (category == null) return null;
  return switch (category.recoveryAction) {
    AgentFailureRecoveryAction.reconnectAccount =>
      l10n.agentFailureRecoveryReconnectAccount,
    AgentFailureRecoveryAction.completeInBrowser =>
      l10n.agentFailureRecoveryCompleteInBrowser,
    AgentFailureRecoveryAction.attachMissingInfo =>
      l10n.agentFailureRecoveryAttachMissingInfo,
    AgentFailureRecoveryAction.chooseTarget =>
      l10n.agentFailureRecoveryChooseTarget,
    AgentFailureRecoveryAction.reviewPermissions =>
      l10n.agentFailureRecoveryReviewPermissions,
    AgentFailureRecoveryAction.retryLater =>
      l10n.agentFailureRecoveryRetryLater,
    AgentFailureRecoveryAction.confirmAction =>
      l10n.agentFailureRecoveryConfirmAction,
    AgentFailureRecoveryAction.reloadAndRetry =>
      l10n.agentFailureRecoveryReloadAndRetry,
    AgentFailureRecoveryAction.tryDifferentApproach =>
      l10n.agentFailureRecoveryTryDifferentApproach,
    AgentFailureRecoveryAction.resumeRun => l10n.agentFailureRecoveryResumeRun,
  };
}

String agentPermissionCategoryDescription(
  AppLocalizations l10n,
  AgentPermissionCategory category,
) {
  return switch (category) {
    AgentPermissionCategory.workspaceMetadataList =>
      l10n.agentPermissionDescriptionWorkspaceMetadataList,
    AgentPermissionCategory.workspaceContentRead =>
      l10n.agentPermissionDescriptionWorkspaceContentRead,
    AgentPermissionCategory.workspaceArtifactWrite =>
      l10n.agentPermissionDescriptionWorkspaceArtifactWrite,
    AgentPermissionCategory.projectVaultRead =>
      l10n.agentPermissionDescriptionProjectVaultRead,
    AgentPermissionCategory.projectVaultWrite =>
      l10n.agentPermissionDescriptionProjectVaultWrite,
    AgentPermissionCategory.webSearch =>
      l10n.agentPermissionDescriptionWebSearch,
    AgentPermissionCategory.urlFetch => l10n.agentPermissionDescriptionUrlFetch,
    AgentPermissionCategory.exportShare =>
      l10n.agentPermissionDescriptionExportShare,
    AgentPermissionCategory.connectorMetadataRead =>
      l10n.agentPermissionDescriptionConnectorMetadataRead,
    AgentPermissionCategory.connectorContentRead =>
      l10n.agentPermissionDescriptionConnectorContentRead,
    AgentPermissionCategory.connectorExternalWrite =>
      l10n.agentPermissionDescriptionConnectorExternalWrite,
    AgentPermissionCategory.browserInspect =>
      l10n.agentPermissionDescriptionBrowserInspect,
    AgentPermissionCategory.browserInteract =>
      l10n.agentPermissionDescriptionBrowserInteract,
    AgentPermissionCategory.browserSubmit =>
      l10n.agentPermissionDescriptionBrowserSubmit,
    AgentPermissionCategory.ocrImageExtraction =>
      l10n.agentPermissionDescriptionOcrImageExtraction,
    AgentPermissionCategory.memoryRead =>
      l10n.agentPermissionDescriptionMemoryRead,
    AgentPermissionCategory.memoryWrite =>
      l10n.agentPermissionDescriptionMemoryWrite,
    AgentPermissionCategory.historyRead =>
      l10n.agentPermissionDescriptionHistoryRead,
    AgentPermissionCategory.sshAccess => l10n.sshGrantWarning,
    AgentPermissionCategory.codeExecution =>
      l10n.agentPermissionDescriptionCodeExecution,
    AgentPermissionCategory.deviceNotification =>
      l10n.agentPermissionDescriptionDeviceNotification,
    AgentPermissionCategory.mcpToolCall =>
      l10n.agentPermissionDescriptionMcpToolCall,
  };
}

String agentExternalActionTypeLabel(
  AppLocalizations l10n,
  AgentExternalActionType type,
) {
  return switch (type) {
    AgentExternalActionType.emailSend => l10n.agentExternalActionTypeEmailSend,
    AgentExternalActionType.emailProviderDraftCreate =>
      l10n.agentExternalActionTypeEmailProviderDraftCreate,
    AgentExternalActionType.calendarCreate =>
      l10n.agentExternalActionTypeCalendarCreate,
    AgentExternalActionType.calendarUpdate =>
      l10n.agentExternalActionTypeCalendarUpdate,
    AgentExternalActionType.calendarDelete =>
      l10n.agentExternalActionTypeCalendarDelete,
    AgentExternalActionType.driveUpload =>
      l10n.agentExternalActionTypeDriveUpload,
    AgentExternalActionType.driveShare =>
      l10n.agentExternalActionTypeDriveShare,
    AgentExternalActionType.driveDelete =>
      l10n.agentExternalActionTypeDriveDelete,
    AgentExternalActionType.driveMove => l10n.agentExternalActionTypeDriveMove,
    AgentExternalActionType.projectFileTombstone =>
      l10n.agentExternalActionTypeProjectFileTombstone,
    AgentExternalActionType.instructionFileWrite => l10n.hermesToolEditFile,
    AgentExternalActionType.browserFormFill =>
      l10n.agentPermissionCategoryBrowserInteract,
    AgentExternalActionType.browserSubmit =>
      l10n.agentExternalActionTypeBrowserSubmit,
    AgentExternalActionType.paymentSubmit =>
      l10n.agentExternalActionTypePaymentSubmit,
    AgentExternalActionType.bookingSubmit =>
      l10n.agentExternalActionTypeBookingSubmit,
    AgentExternalActionType.publishShare =>
      l10n.agentExternalActionTypePublishShare,
  };
}

String agentExternalActionRiskLabel(
  AppLocalizations l10n,
  AgentExternalActionRiskLevel riskLevel,
) {
  return switch (riskLevel) {
    AgentExternalActionRiskLevel.low => l10n.agentExternalActionRiskLow,
    AgentExternalActionRiskLevel.medium => l10n.agentExternalActionRiskMedium,
    AgentExternalActionRiskLevel.high => l10n.agentExternalActionRiskHigh,
    AgentExternalActionRiskLevel.critical =>
      l10n.agentExternalActionRiskCritical,
  };
}

String agentExternalActionStatusLabel(
  AppLocalizations l10n,
  AgentExternalActionDraftStatus status,
) {
  return switch (status) {
    AgentExternalActionDraftStatus.pending =>
      l10n.agentExternalActionPendingStatus,
    AgentExternalActionDraftStatus.confirmed =>
      l10n.agentExternalActionConfirmedStatus,
    AgentExternalActionDraftStatus.executing => l10n.agentRunStepStatusRunning,
    AgentExternalActionDraftStatus.rejected =>
      l10n.agentExternalActionRejectedStatus,
    AgentExternalActionDraftStatus.expired =>
      l10n.agentExternalActionExpiredStatus,
    AgentExternalActionDraftStatus.executed =>
      l10n.agentExternalActionExecutedStatus,
    AgentExternalActionDraftStatus.outcomeUnknown =>
      l10n.runtimeActivityStatusUnknown,
  };
}

String safeAgentIdentifierLabel(String value) {
  final normalized = value
      .replaceAll(RegExp(r'^agent_'), '')
      .replaceAll(RegExp(r'[_-]+'), ' ')
      .trim();
  if (normalized.isEmpty) return value;
  return normalized[0].toUpperCase() + normalized.substring(1);
}
