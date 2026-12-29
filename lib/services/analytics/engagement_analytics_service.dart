// SPDX-License-Identifier: MIT
import 'agent_counter_budget.dart';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/config/interaction_budgets.dart';
import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'analytics_providers.dart';
import 'analytics_service.dart';
import 'agent_funnel_pending.dart';
import 'hermes_pairing_analytics.dart';
import 'supabase_config.dart';

typedef EngagementAnalyticsRpc =
    Future<dynamic> Function(
      String functionName,
      Map<String, dynamic> parameters,
    );
typedef EngagementAnalyticsAuthIdentity = String? Function();
typedef EngagementAnalyticsEventSink =
    void Function(LogEvent event, Map<String, LogValue> fields);
typedef EngagementAnalyticsWarningSink =
    void Function(String message, Object error);

/// Engagement analytics service - tracks onboarding funnel, DAU/MAU, and
/// feature usage.
///
/// This service sends events immediately when available (no batching) and
/// respects the user's analytics opt-in/opt-out preference.
///
/// Privacy guarantees:
/// - Uses anonymous device ID (same as AnalyticsService)
/// - No PII collected (no names, emails, message content, API keys)
/// - Milestones are idempotent (UNIQUE constraint prevents duplicates)
/// - Provider name only for API key tracking (never the actual key)
class EngagementAnalyticsService {
  EngagementAnalyticsService({
    required AnalyticsService analytics,
    bool emitRemotely = kReleaseMode,
    EngagementAnalyticsRpc? rpc,
    EngagementAnalyticsAuthIdentity? authIdentity,
    DateTime Function()? clock,
    void Function()? observeHermesPairing,
    EngagementAnalyticsEventSink? eventSink,
    EngagementAnalyticsWarningSink? warningSink,
  }) : _analytics = analytics,
       _emitRemotely = emitRemotely,
       _rpcOverride = rpc,
       _authIdentityOverride = authIdentity,
       _clock = clock ?? DateTime.now,
       _observeHermesPairing = observeHermesPairing,
       _eventSink = eventSink ?? _writeEvent,
       _analyticsWarningLog = _EngagementAnalyticsWarningLog(
         warningSink ?? _writeWarning,
       ) {
    _counterBudget = AgentCounterBudget(_clock);
    _agentMilestones = AgentFunnelPending(
      enabled: () => _isEnabled,
      send: (name) => boundedOr(
        _sendMilestone(name, extra: _agentMilestones.extraFor(name)),
        fallback: false,
        within: InteractionBudgets.network,
        onFailure: LogEvents.analyticsEngagementRpcDegraded,
      ),
      report: (error) => _analyticsWarningLog.warning(
        'EngagementAnalytics: milestone persistence unavailable',
        error,
      ),
    );
    _removeConsentListener = _analytics.addConsentListener((enabled, epoch) {
      if (!enabled) {
        _sessionStartTime = null;
        runDetachedAction(
          event: LogEvents.analyticsEngagementRpcDegraded,
          action: _agentMilestones.withdraw,
        );
      }
    });
    _analyticsDailyMetricFailureLog = _EngagementAnalyticsWarningThrottle(
      clock: _clock,
      warningSink: _analyticsWarningLog.warning,
    );
    _analyticsFeatureUsageFailureLog = _EngagementAnalyticsWarningThrottle(
      clock: _clock,
      warningSink: _analyticsWarningLog.warning,
    );
  }

  static void _writeEvent(LogEvent event, Map<String, LogValue> fields) {
    AppLogger.instance.event(event, fields: fields);
  }

  static void _writeWarning(String message, Object error) {
    AppLogger.instance.event(
      LogEvents.analyticsEngagementRpcDegraded,
      error: error,
      localErrorDetail: true,
    );
  }

  final AnalyticsService _analytics;
  final bool _emitRemotely;
  final EngagementAnalyticsRpc? _rpcOverride;
  final EngagementAnalyticsAuthIdentity? _authIdentityOverride;
  final DateTime Function() _clock;
  final void Function()? _observeHermesPairing;
  final EngagementAnalyticsEventSink _eventSink;
  final _EngagementAnalyticsWarningLog _analyticsWarningLog;

  bool _initialized = false;

  late final AgentCounterBudget _counterBudget;
  late final AgentFunnelPending _agentMilestones;
  late final void Function() _removeConsentListener;

  /// Releases the canonical consent listener with the owning provider.
  void dispose() => _removeConsentListener();

  // Reuse device info from AnalyticsService
  String? get _deviceId => _analytics.deviceId;

  // Local cache of reached milestones (to avoid unnecessary DB calls)
  final Set<String> _reachedMilestones = {};

  // Session tracking
  DateTime? _sessionStartTime;
  late final _EngagementAnalyticsWarningThrottle
  _analyticsDailyMetricFailureLog;
  late final _EngagementAnalyticsWarningThrottle
  _analyticsFeatureUsageFailureLog;

  // Permission-denial circuit state. Anonymous and authenticated calls share
  // the same auth-epoch observation so every identity transition clears both.
  bool _hasObservedAuthIdentity = false;
  String? _observedAuthIdentity;
  bool _anonymousWriteCircuitOpen = false;
  DateTime? _authenticatedWriteBlockedUntil;
  static const _authenticatedPermissionCooldown = Duration(minutes: 15);

  // SharedPreferences keys
  static const String _installRecordedKey = 'analytics_install_recorded';
  static const String _apiKeyRecordedKey = 'analytics_apikey_recorded';
  static const String _firstMessageRecordedKey =
      'analytics_first_message_recorded';
  static const String _firstConversationRecordedKey =
      'analytics_first_conversation_recorded';
  static const String _platformFixAppliedKey = 'analytics_platform_fix_applied';

  static const _allowedMilestones = {
    ...agentFunnelMilestones,
    'api_key_added',
    'first_conversation',
    'first_message',
    'install',
  };
  static const _allowedProviders = {'google', 'openAi', 'openRouter'};
  static const _allowedDailyMetrics = {
    'messages_sent',
    'session_count',
    'total_duration_seconds',
  };
  static const _allowedFeatures = {
    'tool_web_auto',
    'tool_web_asked',
    'tool_browser_auto',
    'tool_browser_asked',
    'tool_files_auto',
    'tool_files_asked',
    'tool_documents_auto',
    'tool_documents_asked',
    'tool_media_auto',
    'tool_media_asked',
    'tool_code_auto',
    'tool_code_asked',
    'tool_ssh_auto',
    'tool_ssh_asked',
    'tool_google_auto',
    'tool_google_asked',
    'tool_mcp_auto',
    'tool_mcp_asked',
    'tool_memory_auto',
    'tool_memory_asked',
    'tool_skills_auto',
    'tool_skills_asked',
    'tool_tasks_auto',
    'tool_tasks_asked',
    'tool_schedule_auto',
    'tool_schedule_asked',
    'tool_delegate_auto',
    'tool_delegate_asked',
    'tool_core_auto',
    'tool_core_asked',
    'chat_turn_plain',
    'chat_turn_agent',
    'chat_turn_hermes',
    'chat_turn_image',
    'run_inbox_opened',
    'browser_takeover_opened',
    'assistant_memory_opened',
    'assistant_skills_opened',
    'agent_settings_opened',
    'tasks_opened',
    'ssh_targets_opened',
    'hermes_message',
    'agent_mode',
    'backup_create',
    'chat_export',
    'document_attachment',
    'folder_create',
    'image_attachment',
    'sync_enable',
    'voice_input',
    'voice_output',
    'web_search',
  };

  // Agent tools and Hermes sends fire many times per turn; for these the
  // signal is presence per UTC day, so one RPC a day each is enough.
  static const _dailyPresenceFeatures = {
    'tool_web_auto',
    'tool_web_asked',
    'tool_browser_auto',
    'tool_browser_asked',
    'tool_files_auto',
    'tool_files_asked',
    'tool_documents_auto',
    'tool_documents_asked',
    'tool_media_auto',
    'tool_media_asked',
    'tool_code_auto',
    'tool_code_asked',
    'tool_ssh_auto',
    'tool_ssh_asked',
    'tool_google_auto',
    'tool_google_asked',
    'tool_mcp_auto',
    'tool_mcp_asked',
    'tool_memory_auto',
    'tool_memory_asked',
    'tool_skills_auto',
    'tool_skills_asked',
    'tool_tasks_auto',
    'tool_tasks_asked',
    'tool_schedule_auto',
    'tool_schedule_asked',
    'tool_delegate_auto',
    'tool_delegate_asked',
    'tool_core_auto',
    'tool_core_asked',
    'chat_turn_plain',
    'chat_turn_agent',
    'chat_turn_hermes',
    'chat_turn_image',
    'run_inbox_opened',
    'browser_takeover_opened',
    'assistant_memory_opened',
    'assistant_skills_opened',
    'agent_settings_opened',
    'tasks_opened',
    'ssh_targets_opened',
    'agent_mode',
    'hermes_message',
    'web_search',
  };
  final Map<String, String> _presenceRecordedOn = {};

  /// Initialize the engagement analytics service
  ///
  /// Must be called after AnalyticsService.initialize()
  Future<void> initialize() async {
    if (_initialized) {
      await _agentMilestones.retry();
      return;
    }

    if (_rpcOverride == null && !SupabaseConfig.isConfigured) {
      AppLogger.instance.event(
        LogEvents.analyticsEngagementInitializationObserved,
        fields: {'result': LogValue.token('not_configured')},
      );
      _initialized = true;
      return;
    }

    // Load cached milestone states from SharedPreferences
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_installRecordedKey) ?? false) {
      _reachedMilestones.add('install');
    }
    if (prefs.getBool(_apiKeyRecordedKey) ?? false) {
      _reachedMilestones.add('api_key_added');
    }
    if (prefs.getBool(_firstMessageRecordedKey) ?? false) {
      _reachedMilestones.add('first_message');
    }
    if (prefs.getBool(_firstConversationRecordedKey) ?? false) {
      _reachedMilestones.add('first_conversation');
    }

    // One-time fix: re-send milestones to populate platform/version
    // on rows that were backfilled with null values
    if (!(prefs.getBool(_platformFixAppliedKey) ?? false)) {
      _reachedMilestones.clear();
      await prefs.setBool(_platformFixAppliedKey, true);
      AppLogger.instance.event(
        LogEvents.analyticsEngagementInitializationObserved,
        fields: {'result': LogValue.token('cache_cleared_for_backfill')},
      );
    }

    _initialized = true;
    await _agentMilestones.initialize();
    _observeHermesPairing?.call();
    AppLogger.instance.event(
      LogEvents.analyticsEngagementInitializationObserved,
      fields: {
        'result': LogValue.token('initialized'),
        'milestoneCount': LogValue.count(_reachedMilestones.length),
      },
    );
  }

  /// Check if analytics is enabled (respects user preference)
  bool get _isEnabled =>
      _initialized &&
      _analytics.isEnabled &&
      (_rpcOverride != null || SupabaseConfig.isConfigured);

  /// Get Supabase client (reuse from AnalyticsService initialization)
  SupabaseClient? get _supabase {
    SupabaseClient? unavailableClient;
    try {
      return Supabase.instance.client;
    } on AssertionError {
      // Supabase.instance throws when init has not completed (or skipped
      // because not configured). Null is the documented "offline" state
      // for every caller — no log needed on the hot path.
      unavailableClient = null;
    }
    return unavailableClient;
  }

  Future<bool> _rpc(
    String functionName,
    Map<String, dynamic> parameters,
  ) async {
    if (!_emitRemotely) return false;

    final override = _rpcOverride;
    await bounded(
      override != null
          ? override(functionName, parameters)
          : _supabase!.rpc(functionName, params: parameters),
      within: InteractionBudgets.network,
      onTimeout: LogEvents.analyticsEngagementRpcDegraded,
      fields: {'operation': LogValue.token(functionName)},
    );
    if (!_agentMilestones.flushing && _isEnabled) {
      runDetachedAction(
        event: LogEvents.analyticsEngagementRpcDegraded,
        action: _agentMilestones.retry,
      );
    }
    return true;
  }

  String? get _currentAuthIdentity {
    final override = _authIdentityOverride;
    if (override != null) return override();
    return _supabase?.auth.currentSession?.user.id;
  }

  void _observeAuthEpoch() {
    final currentIdentity = _currentAuthIdentity;
    if (_hasObservedAuthIdentity && currentIdentity == _observedAuthIdentity) {
      return;
    }

    _hasObservedAuthIdentity = true;
    _observedAuthIdentity = currentIdentity;
    _anonymousWriteCircuitOpen = false;
    _authenticatedWriteBlockedUntil = null;
  }

  bool get _permissionCircuitBlocksWrite {
    _observeAuthEpoch();
    if (_observedAuthIdentity == null) {
      return _anonymousWriteCircuitOpen;
    }

    final blockedUntil = _authenticatedWriteBlockedUntil;
    if (blockedUntil == null) return false;
    if (_clock().isBefore(blockedUntil)) return true;

    _authenticatedWriteBlockedUntil = null;
    return false;
  }

  bool _handlePermissionDenied(
    Object error,
    _EngagementRpcFamily rpcFamily,
    String warningMessage,
  ) {
    if (error is! PostgrestException || error.code != '42501') {
      return false;
    }

    if (_observedAuthIdentity == null) {
      if (!_anonymousWriteCircuitOpen) {
        _anonymousWriteCircuitOpen = true;
        _eventSink(LogEvents.analyticsEngagementRpcDegraded, {
          'authState': LogValue.name(_EngagementAuthState.anonymous),
          'rpcFamily': LogValue.name(rpcFamily),
        });
      }
      return true;
    }

    _authenticatedWriteBlockedUntil = _clock().add(
      _authenticatedPermissionCooldown,
    );
    _analyticsWarningLog.warning(warningMessage, error);
    return true;
  }

  // =========================================================================
  // MILESTONE EVENTS (sent immediately, once per device lifetime)
  // =========================================================================

  /// Record app install milestone (first app launch)
  ///
  /// Call this on every app launch - the method handles deduplication.
  Future<void> recordInstall() async {
    if (!_isEnabled) return;
    if (_reachedMilestones.contains('install')) return;

    final sent = await _sendMilestone('install');
    if (!sent) return;

    // Cache locally to avoid future DB calls
    _reachedMilestones.add('install');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_installRecordedKey, true);
  }

  /// Record API key added milestone (first API key saved)
  ///
  /// [provider] - The API provider name (e.g., 'openRouter', 'openAi')
  Future<void> recordApiKeyAdded(String provider) async {
    if (!_isEnabled) return;
    if (_reachedMilestones.contains('api_key_added')) return;

    final sent = await _sendMilestone(
      'api_key_added',
      extra: _allowedProviders.contains(provider)
          ? {'provider': provider}
          : null,
    );
    if (!sent) return;

    // Cache locally
    _reachedMilestones.add('api_key_added');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_apiKeyRecordedKey, true);
  }

  /// Credential persistence must never wait for non-critical telemetry.
  void recordApiKeyAddedDetached(String provider) {
    runDetachedAction(
      event: LogEvents.analyticsEngagementRpcDegraded,
      action: () => recordApiKeyAdded(provider),
    );
  }

  /// Record first message sent milestone
  Future<void> recordFirstMessage() async {
    if (!_isEnabled) return;
    if (_reachedMilestones.contains('first_message')) return;

    final sent = await _sendMilestone('first_message');
    if (!sent) return;

    // Cache locally
    _reachedMilestones.add('first_message');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_firstMessageRecordedKey, true);
  }

  /// Record first conversation created milestone
  Future<void> recordFirstConversation() async {
    if (!_isEnabled) return;
    if (_reachedMilestones.contains('first_conversation')) return;

    final sent = await _sendMilestone('first_conversation');
    if (!sent) return;

    // Cache locally
    _reachedMilestones.add('first_conversation');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_firstConversationRecordedKey, true);
  }

  /// Records a trigger with only an allowlisted choice or pairing mechanism.
  Future<void> recordAgentMilestone(
    String name, {
    Map<String, dynamic>? extra,
  }) {
    if (extra == null) {
      return name == 'onboarding_choice'
          ? Future.value()
          : _agentMilestones.record(name);
    }
    final key = name == 'onboarding_choice' ? 'choice' : 'mechanism';
    final value = extra[key];
    if (extra.length != 1 ||
        value is! String ||
        !validAgentDimension(name, value)) {
      return Future.value();
    }
    return _agentMilestones.record(name, dimension: value);
  }

  /// Receives buckets only. No raw latency, token count or identifier is sent.
  Future<void> recordFirstToken({
    required String route,
    required String provider,
    required Duration elapsed,
    required int promptTokens,
    required int toolCalls,
  }) async {
    if (!_isEnabled ||
        !{'plain', 'agent'}.contains(route) ||
        !{
          'free',
          'openrouter',
          'openai',
          'google',
          'chatgpt',
          'self_hosted',
        }.contains(provider)) {
      return;
    }
    if (!await _counterBudget.claim('first_token_$route', limit: 3) ||
        !_isEnabled) {
      return;
    }
    final ms = elapsed.inMilliseconds;
    _eventSink(LogEvents.chatTurnFirstToken, {
      'route': LogValue.token(route),
      'provider': LogValue.token(provider),
      'firstTokenMs': LogValue.token(
        ms < 1000
            ? '<1s'
            : ms < 2000
            ? '1-2s'
            : ms < 4000
            ? '2-4s'
            : ms <= 8000
            ? '4-8s'
            : '>8s',
      ),
      'promptTokens': LogValue.token(
        promptTokens < 1000
            ? '<1k'
            : promptTokens < 4000
            ? '1-4k'
            : promptTokens <= 16000
            ? '4-16k'
            : '>16k',
      ),
      'toolCalls': LogValue.token(
        toolCalls == 0
            ? '0'
            : toolCalls == 1
            ? '1'
            : '2+',
      ),
    });
  }

  /// A fixed first-run choice; no composer or screen content is accepted.
  void recordOnboardingChoice(String choice) {
    if (!validAgentDimension('onboarding_choice', choice)) return;
    runDetachedAction(
      event: LogEvents.analyticsEngagementRpcDegraded,
      action: () =>
          recordAgentMilestone('onboarding_choice', extra: {'choice': choice}),
    );
  }

  /// A durable local send was accepted; content never enters this hook.
  void recordHermesAcceptedDetached() {
    recordFeatureDetached('hermes_message');
    runDetachedAction(
      event: LogEvents.analyticsEngagementRpcDegraded,
      action: () => recordAgentMilestone('hermes_first_message'),
    );
  }

  /// Internal: Send a milestone to the database
  Future<bool> _sendMilestone(
    String milestone, {
    Map<String, dynamic>? extra,
  }) async {
    if (!_isEnabled || !_allowedMilestones.contains(milestone)) return false;
    if ((_rpcOverride == null && _supabase == null) || _deviceId == null) {
      return false;
    }
    if (_permissionCircuitBlocksWrite) return false;

    try {
      final emitted = await _rpc('record_user_milestone', {
        'p_device_id': _deviceId,
        'p_milestone': milestone,
        'p_app_version': _analytics.appVersion,
        'p_platform': _getPlatform(),
        'p_os_version': _analytics.osVersion,
        'p_extra_data': extra,
      });
      if (!emitted) return false;
      AppLogger.instance.event(
        LogEvents.analyticsEngagementMilestoneTrace,
        fields: {'milestone': LogValue.token(milestone)},
      );
      return true;
    } catch (e) {
      if (e is PostgrestException && e.code == '22023') {
        _eventSink(LogEvents.analyticsEngagementRpcDegraded, {
          'rpcFamily': LogValue.token('milestone'),
          'result': LogValue.token('unsupported_name'),
          'failureType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(
            AppErrorCode.analyticsNameUnsupported,
          ),
        });
        return true;
      }
      const warningMessage = 'EngagementAnalytics: failed to record milestone';
      if (!_handlePermissionDenied(
        e,
        _EngagementRpcFamily.milestone,
        warningMessage,
      )) {
        _analyticsWarningLog.warning(warningMessage, e);
      }
      return false;
    }
  }

  // =========================================================================
  // SESSION EVENTS (track DAU and session duration)
  // =========================================================================

  /// Called when app resumes (foreground)
  Future<void> onSessionStart() async {
    if (!_isEnabled) return;

    _sessionStartTime = _clock();

    // Upsert daily active user record (increment session count)
    await _upsertDailyMetric('session_count', 1);
  }

  /// Called when app pauses (background)
  ///
  /// Calculates session duration and updates the daily record.
  Future<void> onSessionEnd() async {
    final startedAt = _sessionStartTime;
    _sessionStartTime = null;
    if (!_isEnabled || startedAt == null) return;

    final duration = _clock().difference(startedAt).inSeconds;

    if (duration > 0) {
      await _upsertDailyMetric('total_duration_seconds', duration);
    }
  }

  /// Increment the daily message count
  Future<void> incrementMessages() async {
    if (!_isEnabled) return;
    await _upsertDailyMetric('messages_sent', 1);
  }

  /// Internal: Upsert a daily metric (increment a counter) via RPC
  ///
  /// Uses a SECURITY DEFINER function for atomic increment operations.
  /// This avoids race conditions and RLS policy issues with direct upserts.
  Future<void> _upsertDailyMetric(String field, int increment) async {
    if (!_allowedDailyMetrics.contains(field) || increment < 0) return;
    if ((_rpcOverride == null && _supabase == null) || _deviceId == null) {
      return;
    }
    if (_permissionCircuitBlocksWrite) return;

    try {
      await _rpc('upsert_daily_metric', {
        'p_device_id': _deviceId,
        'p_field': field,
        'p_increment': increment,
        'p_app_version': _analytics.appVersion,
      });
    } catch (e) {
      const warningMessage =
          'EngagementAnalytics: failed to update daily metric';
      if (!_handlePermissionDenied(
        e,
        _EngagementRpcFamily.daily,
        warningMessage,
      )) {
        _analyticsDailyMetricFailureLog.warning(warningMessage, e);
      }
    }
  }

  // =========================================================================
  // FEATURE USAGE EVENTS (track which features are popular)
  // =========================================================================

  /// Record feature usage (increments daily counter per feature)
  ///
  /// [featureName] - Short identifier like 'voice_input', 'web_search', etc.
  Future<void> recordFeature(String featureName) async {
    if (!_isEnabled || !_allowedFeatures.contains(featureName)) return;
    if (!_dailyPresenceFeatures.contains(featureName)) {
      await _upsertFeatureUsage(featureName);
      return;
    }
    if (featureName.startsWith('tool_') ||
        featureName.startsWith('chat_turn_') ||
        featureName.endsWith('_opened')) {
      final claimedAt = _clock();
      if (!await _counterBudget.claim(featureName, claimedAt: claimedAt)) {
        return;
      }
      if (!_isEnabled || !await _upsertFeatureUsage(featureName)) {
        await _counterBudget.release(featureName, claimedAt: claimedAt);
      }
      return;
    }
    final today = _clock().toUtc().toIso8601String().substring(0, 10);
    if (_presenceRecordedOn[featureName] == today) return;
    // Claimed before the await so a burst of tool calls sends one RPC.
    _presenceRecordedOn[featureName] = today;
    if (!await _upsertFeatureUsage(featureName)) {
      _presenceRecordedOn.remove(featureName);
    }
  }

  /// Record non-critical feature usage without delaying the product action.
  void recordFeatureDetached(String featureName) {
    runDetachedAction(
      event: LogEvents.analyticsEngagementRpcDegraded,
      action: () => recordFeature(featureName),
    );
  }

  /// Internal: Upsert feature usage (increment daily counter) via RPC
  ///
  /// Uses a SECURITY DEFINER function for atomic increment operations.
  /// This ensures usage_count properly increments instead of being overwritten.
  Future<bool> _upsertFeatureUsage(String feature) async {
    if (!_allowedFeatures.contains(feature)) return false;
    if ((_rpcOverride == null && _supabase == null) || _deviceId == null) {
      return false;
    }
    if (_permissionCircuitBlocksWrite) return false;

    try {
      await _rpc('upsert_feature_usage', {
        'p_device_id': _deviceId,
        'p_feature_name': feature,
        'p_increment': 1,
      });
      return true;
    } catch (e) {
      if (e is PostgrestException && e.code == '22023') {
        _eventSink(LogEvents.analyticsEngagementRpcDegraded, {
          'rpcFamily': LogValue.token('feature'),
          'result': LogValue.token('unsupported_name'),
          'failureType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(
            AppErrorCode.analyticsNameUnsupported,
          ),
        });
        return true;
      }
      const warningMessage =
          'EngagementAnalytics: failed to record feature usage';
      if (!_handlePermissionDenied(
        e,
        _EngagementRpcFamily.feature,
        warningMessage,
      )) {
        _analyticsFeatureUsageFailureLog.warning(warningMessage, e);
      }
      return false;
    }
  }

  // =========================================================================
  // HELPERS
  // =========================================================================

  /// Get platform identifier
  String _getPlatform() {
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    return 'unknown';
  }

  /// Check if a milestone has been reached (for testing/debugging)
  bool hasMilestone(String milestone) =>
      _reachedMilestones.contains(milestone) ||
      _agentMilestones.reached.contains(milestone);
}

/// Provider for [EngagementAnalyticsService]. Depends on
/// [analyticsServiceProvider] for device-id/platform/version metadata.
final Provider<EngagementAnalyticsService> engagementAnalyticsServiceProvider =
    Provider<EngagementAnalyticsService>((ref) {
      final service = EngagementAnalyticsService(
        analytics: ref.watch(analyticsServiceProvider),
        observeHermesPairing: () => ref.read(hermesPairingAnalyticsProvider),
      );
      ref.onDispose(service.dispose);
      return service;
    });

class _EngagementAnalyticsWarningThrottle {
  _EngagementAnalyticsWarningThrottle({
    required DateTime Function() clock,
    required EngagementAnalyticsWarningSink warningSink,
  }) : _clock = clock,
       _warningSink = warningSink;

  final Duration window = const Duration(minutes: 15);
  final DateTime Function() _clock;
  final EngagementAnalyticsWarningSink _warningSink;
  DateTime? _lastEmittedAt;
  int _suppressedCount = 0;

  void warning(String message, Object error) {
    final now = _clock();
    final last = _lastEmittedAt;
    if (last != null && now.difference(last) < window) {
      _suppressedCount += 1;
      return;
    }

    final suffix = _suppressedCount == 0
        ? ''
        : ' (suppressed $_suppressedCount similar failures)';
    _suppressedCount = 0;
    _lastEmittedAt = now;
    _warningSink('$message$suffix', error);
  }
}

final class _EngagementAnalyticsWarningLog {
  const _EngagementAnalyticsWarningLog(this._sink);

  final EngagementAnalyticsWarningSink _sink;

  void warning(String message, Object error) => _sink(message, error);
}

enum _EngagementAuthState { anonymous }

enum _EngagementRpcFamily { daily, feature, milestone }
