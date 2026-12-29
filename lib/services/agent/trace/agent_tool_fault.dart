// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/exceptions.dart';
import '../../analytics/agent_tool_fault_sink.dart';
import '../../logging/log_fields.dart';
import '../runtime/contracts/tool_surface.dart';
import '../runtime/tools/runtime_tool_vocabulary.dart'
    show runtimeToolAliases, runtimeToolOrder;

/// Stable, content-free failure codes for agent tools and model calls.
///
/// They group failures in remote reports and in the trace, so each one names
/// a cause, not a symptom. Values match `^[a-z][a-z0-9_]{0,63}$`. Never build
/// a code from `runtimeType`: release builds are obfuscated.
abstract final class AgentFaultCode {
  /// Arguments did not match the tool schema.
  static const argumentsInvalid = 'arguments_invalid';

  /// A required argument was missing.
  static const argumentsMissing = 'arguments_missing';

  /// A permission or policy check refused the call.
  static const permissionDenied = 'permission_denied';

  /// The user or the runtime cancelled the call.
  static const cancelled = 'cancelled';

  /// The call ran out of time; its effect is unknown.
  static const timeout = 'timeout';

  /// No network route to the service.
  static const networkUnreachable = 'network_unreachable';

  /// The host name could not be resolved.
  static const dnsFailed = 'dns_failed';

  /// The TLS handshake or certificate check failed.
  static const tlsFailed = 'tls_failed';

  /// HTTP 400.
  static const http400 = 'http_400';

  /// HTTP 401.
  static const http401 = 'http_401';

  /// HTTP 403.
  static const http403 = 'http_403';

  /// HTTP 404.
  static const http404 = 'http_404';

  /// HTTP 429.
  static const http429 = 'http_429';

  /// Any other HTTP 4xx.
  static const http4xx = 'http_4xx';

  /// Any HTTP 5xx.
  static const http5xx = 'http_5xx';

  /// A service asked the app to slow down without an HTTP 429.
  static const rateLimited = 'rate_limited';

  /// The requested file, page or item does not exist.
  static const notFound = 'not_found';

  /// Input or output exceeded a size limit.
  static const tooLarge = 'too_large';

  /// The file or content type is not supported.
  static const unsupportedFormat = 'unsupported_format';

  /// A response or file could not be parsed.
  static const parseFailed = 'parse_failed';

  /// The code sandbox could not start or crashed.
  static const sandboxFailed = 'sandbox_failed';

  /// Agent-written code did not compile or parse.
  static const codeSyntaxError = 'code_syntax_error';

  /// Agent-written code raised an error while running.
  static const codeRuntimeError = 'code_runtime_error';

  /// Agent-written code exceeded its time limit.
  static const codeTimeout = 'code_timeout';

  /// A browser page failed to load.
  static const browserNavigationFailed = 'browser_navigation_failed';

  /// A browser action did not finish in time.
  static const browserActionTimeout = 'browser_action_timeout';

  /// The element a browser action targeted was not found.
  static const browserTargetMissing = 'browser_target_missing';

  /// The model request exceeded the model's context window.
  static const modelContextOverflow = 'model_context_overflow';

  /// The model returned no usable content.
  static const modelEmptyResponse = 'model_empty_response';

  /// The model provider returned an error.
  static const modelProviderError = 'model_provider_error';

  /// The model made no useful progress within the stall limit.
  static const modelStalled = 'model_stalled';

  /// An account, credit or usage quota is exhausted.
  static const quotaExhausted = 'quota_exhausted';

  /// Reading or writing local storage failed.
  static const storageFailed = 'storage_failed';

  /// The turn time budget ran out.
  static const budgetExhausted = 'budget_exhausted';

  /// A listed skill or file no longer resolves in the serving catalog.
  static const skillCatalogMismatch = 'skill_catalog_mismatch';

  /// A structured failure omitted its machine-readable cause.
  static const causeMissing = 'tool_cause_missing';

  /// A producer supplied a cause outside the classifier's allowlist.
  static const causeUnmapped = 'tool_cause_unmapped';

  /// Dio supplied neither a transport cause nor an error HTTP status.
  static const transportCauseMissing = 'transport_cause_missing';

  /// An executor violated its current state requirements.
  static const stateInvalid = 'tool_state_invalid';

  /// The executor does not implement the requested operation.
  static const operationUnsupported = 'tool_operation_unsupported';

  /// An exception escaped without a typed domain cause.
  static const exceptionUntyped = 'tool_exception_untyped';

  /// A Dart runtime error escaped the executor.
  static const runtimeError = 'tool_runtime_error';

  /// The producer threw a value that is neither Exception nor Error.
  static const thrownValue = 'tool_thrown_value';

  /// A failed trace result had neither a fault nor a failure envelope.
  static const traceCauseMissing = 'tool_trace_cause_missing';

  /// No more specific code applies.
  static const unknown = 'unknown';

  /// Validates a diagnostic code before transport or migration.
  static String wireValue(Object? value) =>
      value is String && AgentToolFaultDiagnostics._faultCodes.contains(value)
      ? value
      : unknown;
}

/// Fixed producer vocabulary for the memory/OCR diagnostic boundary.
abstract final class AgentToolFaultDiagnostics {
  /// Original causes emitted by the producers owned by this incident fix.
  static const producerCodes = {
    'tool_state_invalid',
    'permission_denied',
    'arguments_invalid',
    'arguments_missing',
    'not_found',
    'too_large',
    'parse_failed',
    'unsupported_format',
    'provider_context_length_exceeded',
    'provider_content_policy_violation',
    'provider_model_not_found',
    'provider_api_error',
    'provider_free_tier_busy',
    'provider_free_tier_client_limit',
    'provider_free_tier_naming_limit',
    'provider_free_tier_attachment_limit',
    'provider_free_tier_bad_request',
    'provider_free_tier_unavailable',
    'api_sse_protocol_violation',
    'api_unclassified',
  };

  static const _faultCodes = {
    AgentFaultCode.argumentsInvalid,
    AgentFaultCode.argumentsMissing,
    AgentFaultCode.permissionDenied,
    AgentFaultCode.cancelled,
    AgentFaultCode.timeout,
    AgentFaultCode.networkUnreachable,
    AgentFaultCode.dnsFailed,
    AgentFaultCode.tlsFailed,
    AgentFaultCode.http400,
    AgentFaultCode.http401,
    AgentFaultCode.http403,
    AgentFaultCode.http404,
    AgentFaultCode.http429,
    AgentFaultCode.http4xx,
    AgentFaultCode.http5xx,
    AgentFaultCode.rateLimited,
    AgentFaultCode.notFound,
    AgentFaultCode.tooLarge,
    AgentFaultCode.unsupportedFormat,
    AgentFaultCode.parseFailed,
    AgentFaultCode.sandboxFailed,
    AgentFaultCode.codeSyntaxError,
    AgentFaultCode.codeRuntimeError,
    AgentFaultCode.codeTimeout,
    AgentFaultCode.browserNavigationFailed,
    AgentFaultCode.browserActionTimeout,
    AgentFaultCode.browserTargetMissing,
    AgentFaultCode.modelContextOverflow,
    AgentFaultCode.modelEmptyResponse,
    AgentFaultCode.modelProviderError,
    AgentFaultCode.modelStalled,
    AgentFaultCode.quotaExhausted,
    AgentFaultCode.storageFailed,
    AgentFaultCode.budgetExhausted,
    AgentFaultCode.skillCatalogMismatch,
    AgentFaultCode.causeMissing,
    AgentFaultCode.causeUnmapped,
    AgentFaultCode.transportCauseMissing,
    AgentFaultCode.stateInvalid,
    AgentFaultCode.operationUnsupported,
    AgentFaultCode.exceptionUntyped,
    AgentFaultCode.runtimeError,
    AgentFaultCode.thrownValue,
    AgentFaultCode.traceCauseMissing,
    AgentFaultCode.unknown,
    // Browser, web and vision faults retained by the classifier.
    AppErrorCode.agentBrowserHostBlockedOrUnresolved,
    AppErrorCode.agentBrowserPageBridgeUnavailable,
    AppErrorCode.agentBrowserSessionBusy,
    AppErrorCode.agentBrowserSessionNotFound,
    AppErrorCode.browserNativeActionTimeout,
    AppErrorCode.browserNativeActionUnknown,
    AppErrorCode.browserNativeBoundaryUnavailable,
    AppErrorCode.browserNativeCancelled,
    AppErrorCode.browserNativeDocumentChanged,
    AppErrorCode.browserNativeFailure,
    AppErrorCode.browserNativeInvalidRequest,
    AppErrorCode.browserNativeQueueFull,
    AppErrorCode.browserNativeReplyInvalid,
    AppErrorCode.browserNativeSessionMissing,
    AppErrorCode.outcomeUnknown,
    AppErrorCode.webCleanupFailed,
    AppErrorCode.webEmptyContent,
    AppErrorCode.webExtractFailed,
    AppErrorCode.webRedirectLimit,
    'earlier_result_not_retained',
    'image_cleanup_failed',
    'image_fetch_failed',
  };

  // Origins on the wire are fixed locations, with exact legacy log spellings.
  static final _origins = {
    'dispatcher.dispatch_policy',
    'dispatcher.execute',
    'dispatcher.research_deadline',
    'dispatcher.result',
    'invalid_token',
    'kernel.arguments',
    'kernel.arguments.unknown',
    'kernel.arguments.unknown_field',
    'kernel.execute',
    'kernel.execution_scope',
    'kernel.executor',
    'kernel.persistence',
    'kernel.result',
    'kernel.result.blocked_url_host',
    'kernel.user_confirmation',
    'model_call_runner.stream',
    'round.arguments',
    'round.execute',
    'round.guard_policy',
    'round.native_admission',
    'round.native_admission.unknown',
    'tool.cancelled',
    'tool.deadline',
    'tool.execute',
    'tool.privacy_policy',
    'tool.result',
    'tool.result.blocked_url_host',
    'vision.admission',
    'vision_url.fetch',
    'web_extract.executor',
    'web_extract.executor.arguments.urls',
    for (final field in _kernelArgumentFields) 'kernel.arguments.$field',
    for (final field in _nativeAdmissionFields) 'round.native_admission.$field',
    for (final stage in _webExtractorStages) 'web_extractor.$stage',
    for (final base in _exceptionArgumentBases) ...[base, '$base.unknown'],
    for (final base in [
      'dispatcher.execute',
      'dispatcher.result',
      'kernel.executor',
      'kernel.persistence',
      'round.execute',
      'tool.execute',
      'tool.result',
      'vision_url.fetch',
      'web_extract.executor',
      for (final stage in _webExtractorStages) 'web_extractor.$stage',
    ])
      for (final reason in storageReasons) '$base.storage.$reason',
  };

  static const _webExtractorStages = {
    'request',
    'response',
    'redirect',
    'headers',
    'body',
    'decode',
    'html',
    'cache_publication',
  };

  static final _exceptionArgumentBases = {
    'dispatcher.execute.arguments',
    'dispatcher.result.arguments',
    'kernel.executor.arguments',
    'round.execute.arguments',
    'vision_url.fetch.arguments',
    'web_extract.executor.arguments',
    for (final stage in _webExtractorStages) 'web_extractor.$stage.arguments',
  };

  static final _argumentOriginBases = {
    ..._exceptionArgumentBases,
    'kernel.arguments',
    'round.native_admission',
  };

  // The 1.5.244 property paths in the built-in kernel executor schemas and
  // top-level properties in the native tool catalog. Indexed paths did not
  // survive the shipped token encoder. Never extend these sets from MCP data.
  static const _kernelArgumentFields = {
    '_executeCodeCallId',
    '_workspace_conversation_id',
    '_workspace_file_uuid',
    '_workspace_path',
    '_workspace_project_id',
    '_workspace_revision',
    'accept',
    'account_id',
    'action',
    'activate',
    'agenda_items',
    'aggregations',
    'allow_file_discovery',
    'allow_free_text',
    'already_collected',
    'amount',
    'annotate',
    'arguments',
    'aspect_ratio',
    'at',
    'attach_to_session',
    'attachments',
    'attendee_calendar_aliases',
    'attendees',
    'attributes',
    'backend',
    'base_revision',
    'bcc',
    'body',
    'calendar_id_alias',
    'calendar_id_aliases',
    'calendar_target_alias',
    'case_sensitive',
    'cc',
    'char_limit',
    'checked',
    'choices',
    'clear',
    'code',
    'command',
    'conferencing_note',
    'confirmation_token',
    'content',
    'content_base64',
    'context',
    'context_chars',
    'context_from',
    'continuation',
    'continuity',
    'cwd',
    'data_url',
    'decisions',
    'dedupe',
    'dedupe.columns',
    'delete_mode',
    'description',
    'destination',
    'destination_folder_item_uuid',
    'dialog_id',
    'direction',
    'doc',
    'domain',
    'draft_id',
    'drive_file_name',
    'drop_missing',
    'drop_missing.column',
    'drop_missing.columns',
    'dry_run',
    'duration_minutes',
    'edits',
    'enabled_toolsets',
    'encoding',
    'end_date',
    'end_line',
    'end_time',
    'event_item_uuid',
    'events',
    'expect_name',
    'expected_file_uuid',
    'expected_revision',
    'expected_sha256',
    'fallback_backend',
    'fallback_url',
    'file_glob',
    'file_id',
    'file_name',
    'fill_missing',
    'fill_missing.column',
    'fill_missing.columns',
    'fill_missing.value',
    'filters',
    'follow_ups',
    'goal',
    'group_by',
    'input',
    'interactive_only',
    'item_uuid',
    'job_id',
    'key',
    'kind',
    'label_ids',
    'language',
    'limit',
    'local_port',
    'location',
    'max_bytes',
    'max_candidates',
    'max_chars',
    'max_chart_points',
    'max_chart_series',
    'max_charts',
    'max_conflicts',
    'max_elements',
    'max_excerpt_chars',
    'max_excerpts',
    'max_issues',
    'max_preview_rows',
    'max_results',
    'max_rows',
    'max_table_rows',
    'max_tables',
    'max_text_chars',
    'merge',
    'mime_type',
    'mime_types',
    'mode',
    'multi_select',
    'name',
    'new_file_name',
    'new_name',
    'new_string',
    'no_agent',
    'normalize_headers',
    'offset',
    'old_string',
    'operation',
    'operations',
    'options',
    'output_file_name',
    'output_format',
    'output_schema',
    'output_sheet_name',
    'overview',
    'overwrite_target_file_id',
    'overwrite_target_file_name',
    'owning_run_id',
    'page',
    'page_id',
    'pages',
    'parent_folder_item_uuid',
    'parent_item_uuid',
    'patch',
    'path',
    'pattern',
    'paused',
    'paused_reason',
    'pinned',
    'prefer_working_hours',
    'prompt',
    'prompt_text',
    'provider_account_alias',
    'purpose',
    'query',
    'question',
    'questions',
    'range_end',
    'range_start',
    'reason',
    'recipient_email',
    'ref',
    'ref_gone',
    'reminder_id',
    'remote_host',
    'remote_port',
    'repeat',
    'replace_all',
    'replacement_text',
    'reply_draft_ideas',
    'reply_thread_id',
    'role',
    'rows',
    'schedule',
    'scope_ref',
    'script',
    'select_columns',
    'selected_contact_item_uuid',
    'selected_email',
    'selector',
    'send_notification_email',
    'server_id',
    'session_id',
    'share_type',
    'sheet_index',
    'sheet_name',
    'sheets',
    'since_rev',
    'skills',
    'slides',
    'sort',
    'sort.column',
    'sort.direction',
    'source_account_alias',
    'source_event_id',
    'source_event_ids',
    'source_expected_revision',
    'source_message_count',
    'source_thread_id',
    'source_thread_ids',
    'start_char',
    'start_date',
    'start_line',
    'start_time',
    'status',
    'step_minutes',
    'subject',
    'submit',
    'tab_id',
    'tags',
    'tail_bytes',
    'target',
    'target_expected_revision',
    'target_file_name',
    'target_id',
    'target_revision',
    'tasks',
    'text',
    'timeout_ms',
    'timeout_seconds',
    'timezone',
    'title',
    'to',
    'todos',
    'tool',
    'trim_whitespace',
    'url',
    'url_contains',
    'values_or_labels',
    'voice',
    'working_days',
    'working_hours_end',
    'working_hours_start',
    'x',
    'y',
  };
  static const _nativeAdmissionFields = {
    'account_id',
    'action',
    'activate',
    'after',
    'agenda_items',
    'allow_file_discovery',
    'already_collected',
    'amount',
    'annotate',
    'around_message_id',
    'aspect_ratio',
    'at',
    'attachments',
    'attendee_calendar_aliases',
    'attendees',
    'attributes',
    'backend',
    'background',
    'bcc',
    'before',
    'body',
    'calendar_id_alias',
    'calendar_id_aliases',
    'calendar_target_alias',
    'case_sensitive',
    'category',
    'cc',
    'char_limit',
    'checked',
    'clear',
    'code',
    'command',
    'conferencing_note',
    'confirmation_token',
    'content',
    'content_base64',
    'context',
    'context_chars',
    'context_from',
    'continuation',
    'continuity',
    'decisions',
    'delete_mode',
    'description',
    'destination',
    'destination_folder_item_uuid',
    'detail',
    'dialog_id',
    'direction',
    'doc',
    'domain',
    'draft_id',
    'drive_file_name',
    'duration_minutes',
    'enabled_toolsets',
    'encoding',
    'end_date',
    'end_time',
    'evaluation_previous_goal',
    'event_item_uuid',
    'events',
    'evidence_ids',
    'exclude_session_ids',
    'expect_name',
    'expected_file_uuid',
    'expected_revision',
    'expected_sha256',
    'fallback_backend',
    'file_glob',
    'file_name',
    'file_path',
    'follow_ups',
    'format',
    'full',
    'image_url',
    'input',
    'instructions',
    'interactive_only',
    'item_uuid',
    'job_id',
    'key',
    'kind',
    'label_ids',
    'language',
    'limit',
    'location',
    'max_bytes',
    'max_candidates',
    'max_chars',
    'max_conflicts',
    'max_results',
    'memory',
    'merge',
    'mime_types',
    'mode',
    'name',
    'new_name',
    'new_string',
    'new_text',
    'next_goal',
    'no_agent',
    'offset',
    'old_string',
    'old_text',
    'operations',
    'order',
    'output_mode',
    'output_path',
    'output_schema',
    'overview',
    'page',
    'page_id',
    'pages',
    'parent_folder_item_uuid',
    'parent_item_uuid',
    'path',
    'pattern',
    'paused',
    'paused_reason',
    'prefer_working_hours',
    'prompt',
    'prompt_text',
    'provider_account_alias',
    'purpose',
    'query',
    'question',
    'questions',
    'range_end',
    'range_start',
    'recipient_email',
    'ref',
    'ref_gone',
    'region',
    'reminder_id',
    'repeat',
    'replace_all',
    'reply_draft_ideas',
    'reply_thread_id',
    'role',
    'role_filter',
    'schedule',
    'scope_ref',
    'script',
    'selected_contact_item_uuid',
    'selected_email',
    'send_notification_email',
    'session_id',
    'share_type',
    'since_rev',
    'skills',
    'sort',
    'source',
    'source_account_alias',
    'source_event_id',
    'source_event_ids',
    'source_message_count',
    'source_thread_id',
    'source_thread_ids',
    'spec',
    'start_char',
    'start_date',
    'start_time',
    'status',
    'step_minutes',
    'subject',
    'submit',
    'tab_id',
    'target',
    'tasks',
    'text',
    'timeout',
    'timeout_ms',
    'timeout_seconds',
    'timezone',
    'title',
    'to',
    'todos',
    'url',
    'url_contains',
    'urls',
    'values',
    'window',
    'workdir',
    'working_days',
    'working_hours_end',
    'working_hours_start',
    'x',
    'y',
  };
  static final _logOrigins = {
    for (final origin in _origins)
      // The shipped encoder inserted underscores at camel-case boundaries.
      if (origin == 'kernel.arguments._executeCodeCallId')
        LogValue.token(origin).encoded
      else
        origin.replaceAll('.', '_'),
  };

  /// Fixed suffixes for storage failure diagnostics.
  static const storageReasons = {
    'disk_full',
    'access_denied',
    'missing_path',
    'file_busy',
    'read_only',
    'invalid_path',
    'handle_limit',
    'filesystem_io',
    'filesystem_error',
    'sqlite_busy',
    'sqlite_cannot_open',
    'sqlite_io',
    'sqlite_corrupt',
    'sqlite_constraint',
    'sqlite_error',
    'skill_revision_conflict',
    'revision_conflict',
    'mount_unavailable',
    'cache_unavailable',
    'source_changed',
    'unspecified',
  };

  /// Maps every other origin to a fixed fallback before remote reporting.
  static String origin(Object? value) {
    if (value is! String) return 'unknown';
    if (_origins.contains(value) || _logOrigins.contains(value)) {
      return value;
    }
    // Both the live classifier spelling and the shipped buffer spelling can
    // contain open field names. Return only the fixed family in either form.
    for (final base in _argumentOriginBases) {
      if (value.startsWith('$base.')) return base;
      final logBase = base.replaceAll('.', '_');
      if (value.startsWith('${logBase}_')) return logBase;
    }
    return 'unknown';
  }

  /// Rejects arbitrary producer text before it enters telemetry.
  static String? producer(Object? value) =>
      value is String && producerCodes.contains(value) ? value : null;

  /// Rejects arbitrary details; only known sub-reasons enter telemetry.
  static String? reason(Object? value) =>
      value is String &&
          const {
            'memory_match_ambiguous',
            'memory_empty_store_refused',
          }.contains(value)
      ? value
      : null;
}

/// The stage of a tool call where a fault happened.
enum AgentFaultStage {
  /// Decoding or validating arguments.
  arguments,

  /// Permission and policy checks.
  permission,

  /// Running the tool.
  execute,

  /// Waiting for the tool past its deadline.
  timeout,

  /// Handling or storing the result.
  result,

  /// The model call itself.
  model,
}

/// A closed label for remote tool-fault diagnostics.
final class AgentToolLabel {
  const AgentToolLabel._(this.value);

  /// A call without a recognized registration.
  static const unknown = AgentToolLabel._('unknown_tool');

  /// A fault from model forwarding.
  static const model = AgentToolLabel._('model');

  /// A registered MCP or Google connector tool.
  static const mcp = AgentToolLabel._('mcp');

  /// The stable value used for diagnostics and sampling.
  final String value;

  /// Encodes the closed label for structured logging.
  LogValue get logValue => LogValue.token(value);

  /// Labels a wire name using only the built-in vocabulary and its aliases.
  static AgentToolLabel fromBuiltInName(Object? requestedName) {
    if (requestedName is! String) return unknown;
    final name = runtimeToolAliases[requestedName] ?? requestedName;
    return runtimeToolOrder.contains(name) ? AgentToolLabel._(name) : unknown;
  }

  /// Resolves the call against the frozen surface of the active run.
  static ({RuntimeToolSpec? spec, AgentToolLabel label}) resolveCall(
    ToolSurface surface,
    String requestedName,
  ) {
    final spec = surface.resolve(requestedName);
    final name = spec?.name;
    final label = switch (name) {
      String name when name.startsWith('mcp__') => mcp,
      String name when runtimeToolOrder.contains(name) => AgentToolLabel._(
        name,
      ),
      _ => unknown,
    };
    return (spec: spec, label: label);
  }

  /// Validates transport data without creating a label for a live producer.
  static String wireValue(Object? value, {bool legacy = false}) =>
      switch (value) {
        'mcp' => mcp.value,
        'model' => model.value,
        String name when !legacy && runtimeToolOrder.contains(name) => name,
        _ => unknown.value,
      };
}

/// A content-free description of one failed tool or model call, safe to send
/// to the developer under the diagnostics setting.
///
/// It never holds prompts, answers, arguments, results, file paths, URLs,
/// commands, page text or raw error messages.
final class AgentToolFault {
  /// Creates a fault.
  const AgentToolFault({
    required this.toolLabel,
    required this.faultCode,
    required this.stage,
    required this.durationMs,
    this.attempt = 1,
    this.modelId,
    this.providerId,
    this.recovered,
    this.unknownEffect = false,
    this.origin,
    this.toolCount,
    this.producerCode,
    this.failureReason,
    this.retryExhausted = false,
  });

  /// Content-free tool identity resolved when the capture starts.
  final AgentToolLabel toolLabel;

  /// An [AgentFaultCode] value.
  final String faultCode;

  /// Where the call failed.
  final AgentFaultStage stage;

  /// How long the call ran.
  final int durationMs;

  /// Attempt number, starting at 1.
  final int attempt;

  /// Public catalog id of the model that requested the call.
  final String? modelId;

  /// Provider family of [modelId], such as `openrouter`.
  final String? providerId;

  /// Whether the turn still ended with an answer; null while unknown.
  final bool? recovered;

  /// Whether the call may have had an effect despite failing.
  final bool unknownEffect;

  /// Failure location checked against the diagnostic vocabulary on send.
  final String? origin;

  /// Tool definitions sent on a model attempt; zero identifies plain calls.
  final int? toolCount;

  /// Original cause token; the transport checks the fixed vocabulary again.
  final String? producerCode;

  /// A finer bounded reason than the shared classification.
  final String? failureReason;

  /// The producer told the model to stop retrying this turn.
  final bool retryExhausted;
}

/// Receives tool faults for remote reporting.
///
/// [report] is synchronous and never throws; sinks queue, deduplicate and
/// rate-limit on their own, so reporting can never delay or fail a tool.
abstract interface class AgentToolFaultSink {
  /// Records one fault.
  void report(AgentToolFault fault);
}

/// A sink that drops every fault.
class NoopAgentToolFaultSink implements AgentToolFaultSink {
  /// Creates the no-op sink.
  const NoopAgentToolFaultSink();

  @override
  void report(AgentToolFault fault) {}
}

/// The app's tool-fault sink: content-free reports under the diagnostics
/// setting.
final agentToolFaultSinkProvider = Provider<AgentToolFaultSink>(
  (ref) => ref.watch(analyticsAgentToolFaultSinkProvider),
);
