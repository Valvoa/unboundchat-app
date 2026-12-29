// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../data/agent_profile_provider.dart';
import '../../../hermes/agent_display_name_provider.dart';

export '../../data/agent_profile_provider.dart';

/// Identity and policy shared by a transcript's pure presentation widgets.
class AgentIdentityScope extends InheritedWidget {
  const AgentIdentityScope({
    super.key,
    required this.profile,
    required this.name,
    required super.child,
  });

  final AgentProfile profile;
  final String name;

  static AgentIdentityScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AgentIdentityScope>();

  static AgentProfile profileOf(BuildContext context) =>
      maybeOf(context)?.profile ?? AgentProfile.hermesDefaults;

  static String nameOf(BuildContext context) =>
      maybeOf(context)?.name ?? AgentProfile.hermesDefaults.label;

  @override
  bool updateShouldNotify(AgentIdentityScope oldWidget) =>
      profile != oldWidget.profile || name != oldWidget.name;
}

/// Keeps authenticated policy live without subscribing to the model catalog.
class AgentIdentityHost extends ConsumerStatefulWidget {
  const AgentIdentityHost({
    super.key,
    required this.gatewayId,
    this.conversationId,
    required this.child,
  });

  final String? gatewayId;
  final int? conversationId;
  final Widget child;

  @override
  ConsumerState<AgentIdentityHost> createState() => _AgentIdentityHostState();
}

class _AgentIdentityHostState extends ConsumerState<AgentIdentityHost> {
  ProviderSubscription<dynamic>? _subscription;
  AgentProfile? _lastProfile;
  final _readWatch = Stopwatch();

  @override
  void initState() {
    super.initState();
    _observe();
  }

  @override
  void didUpdateWidget(AgentIdentityHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.conversationId != oldWidget.conversationId ||
        widget.conversationId == null &&
            widget.gatewayId != oldWidget.gatewayId) {
      _lastProfile = null;
    }
    if (widget.gatewayId != oldWidget.gatewayId ||
        widget.conversationId != oldWidget.conversationId) {
      _observe();
    }
  }

  void _observe() {
    _subscription?.close();
    final id = widget.gatewayId;
    final conversationId = widget.conversationId;
    if (conversationId != null) {
      _subscription = ref.listenManual<AsyncValue<AgentProfile>>(
        conversationAgentProfileProvider((conversationId, id)),
        (_, value) {
          if (value.isLoading) {
            _readWatch.reset();
            _readWatch.start();
            AppLogger.instance.event(
              LogEvents.apiAgentProfileStarted,
              fields: {
                'operation': LogValue.token('conversation_engine_snapshot'),
              },
            );
          } else if (value.hasError) {
            _readWatch.stop();
            // The initial error panel owns its diagnostics. Retained chats
            // stay mounted, so refresh failures are reported here instead.
            if (_lastProfile == null) return;
            AppLogger.instance.event(
              LogEvents.apiAgentProfileFailed,
              fields: {
                'operation': LogValue.token('conversation_engine_snapshot'),
                'reason': LogValue.token('presentation_read_failed'),
                'errorRuntimeType': LogValue.errorType(value.error!),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
                'elapsedMs': LogValue.elapsed(_readWatch.elapsed),
              },
            );
          } else if (value.asData?.value case final profile?) {
            _readWatch.stop();
            AppLogger.instance.event(
              LogEvents.apiAgentProfileOk,
              fields: {
                'operation': LogValue.token('conversation_engine_snapshot'),
                'elapsedMs': LogValue.elapsed(_readWatch.elapsed),
              },
            );
            _logProfile(profile);
          }
        },
        fireImmediately: true,
      );
    } else if (id != null) {
      _subscription = ref.listenManual<AgentProfile>(
        agentProfileProvider(id),
        (_, profile) => _logProfile(profile),
        fireImmediately: true,
      );
    }
  }

  void _logProfile(AgentProfile profile) {
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'operation': LogValue.token('agent_presentation_policy'),
        'engine': LogValue.token(profile.engine.name),
        'state': LogValue.token(profile.stateToken),
        'modelAccess': LogValue.flag(profile.capabilities.modelAccess),
        'historyImport': LogValue.flag(profile.capabilities.historyImport),
        'branch': LogValue.flag(profile.capabilities.branch),
        'rollback': LogValue.flag(profile.capabilities.rollback),
        'modelSwitch': LogValue.flag(profile.capabilities.modelSwitch),
        'slashCommands': LogValue.flag(profile.capabilities.slashCommands),
        'voiceTranscription': LogValue.flag(
          profile.capabilities.voiceTranscription,
        ),
        if (profile.maxUploadBytes case final maximum?)
          'maxUploadBytes': LogValue.count(maximum),
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final id = widget.gatewayId;
    final conversationId = widget.conversationId;
    final AgentProfile profile;
    if (conversationId != null) {
      final value = ref.watch(
        conversationAgentProfileProvider((conversationId, id)),
      );
      // Wait for the first identity read, then retain it during refresh so
      // profile updates cannot dispose the composer and its unsent draft.
      final saved = value.value ?? _lastProfile;
      if (saved == null) {
        if (value.isLoading) return const SizedBox.shrink();
        return value.view(
          data: (_) => const SizedBox.shrink(),
          loading: () => const SizedBox.shrink(),
          event: LogEvents.apiAgentProfileFailed,
          fields: {
            'operation': LogValue.token('conversation_engine_snapshot'),
            'reason': LogValue.token('presentation_read_failed'),
            'elapsedMs': LogValue.elapsed(_readWatch.elapsed),
          },
          style: AsyncErrorStyle.panel,
          onRetry: () => ref.invalidate(
            conversationAgentProfileProvider((conversationId, id)),
          ),
        );
      }
      _lastProfile = profile = saved;
    } else {
      profile = id == null
          ? AgentProfile.hermesDefaults
          : ref.watch(agentProfileProvider(id));
    }
    final name = id == null ? null : ref.watch(agentDisplayNamesProvider)[id];
    return AgentIdentityScope(
      profile: profile,
      name: name ?? profile.label,
      child: widget.child,
    );
  }
}
