// SPDX-License-Identifier: MIT
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'protocol/protocol.dart';

/// Authenticated engine identity. Binding IDs and URLs convey no engine kind.
enum AgentEngineKind { hermes, openclaw }

enum AgentProfileState { ready, approvalRequired, unreachable }

/// Initial engine policy; presentation consumes these flags in its own lane.
final class AgentCapabilities {
  const AgentCapabilities({
    required this.modelAccess,
    required this.historyImport,
    required this.branch,
    required this.rollback,
    required this.modelSwitch,
    required this.slashCommands,
    required this.voiceTranscription,
  });

  static const hermes = AgentCapabilities(
    modelAccess: true,
    historyImport: true,
    branch: true,
    rollback: true,
    modelSwitch: true,
    slashCommands: true,
    voiceTranscription: true,
  );
  static const openclaw = AgentCapabilities(
    modelAccess: false,
    historyImport: false,
    branch: false,
    rollback: false,
    modelSwitch: false,
    slashCommands: false,
    voiceTranscription: false,
  );
  final bool modelAccess;
  final bool historyImport;
  final bool branch;
  final bool rollback;
  final bool modelSwitch;
  final bool slashCommands;
  final bool voiceTranscription;

  Map<String, dynamic> toJson() => {
    'modelAccess': modelAccess,
    'historyImport': historyImport,
    'branch': branch,
    'rollback': rollback,
    'modelSwitch': modelSwitch,
    'slashCommands': slashCommands,
    'voiceTranscription': voiceTranscription,
  };

  factory AgentCapabilities.fromJson(Map<String, dynamic> body) {
    exact(body, hermes.toJson().keys.toList());
    if (body.values.any((value) => value is! bool)) {
      protocolFail('invalid_shape');
    }
    return AgentCapabilities(
      modelAccess: body['modelAccess'] as bool,
      historyImport: body['historyImport'] as bool,
      branch: body['branch'] as bool,
      rollback: body['rollback'] as bool,
      modelSwitch: body['modelSwitch'] as bool,
      slashCommands: body['slashCommands'] as bool,
      voiceTranscription: body['voiceTranscription'] as bool,
    );
  }
}

/// Last connector-verified profile, stored separately from local user renames.
final class AgentProfile {
  const AgentProfile({
    required this.engine,
    this.engineVersion,
    this.displayName,
    required this.state,
    this.approvalRequestId,
    required this.capabilities,
    this.maxUploadBytes,
  });

  static const hermesDefaults = AgentProfile(
    engine: AgentEngineKind.hermes,
    state: AgentProfileState.ready,
    capabilities: AgentCapabilities.hermes,
  );
  final AgentEngineKind engine;
  final String? engineVersion;
  final String? displayName;
  final AgentProfileState state;
  final String? approvalRequestId;
  final AgentCapabilities capabilities;
  final int? maxUploadBytes;

  String get engineName => switch (engine) {
    AgentEngineKind.hermes => 'Hermes',
    AgentEngineKind.openclaw => 'OpenClaw',
  };
  String get label =>
      displayName == null || displayName!.isEmpty ? engineName : displayName!;
  String get stateToken => switch (state) {
    AgentProfileState.ready => 'ready',
    AgentProfileState.approvalRequired => 'approval_required',
    AgentProfileState.unreachable => 'unreachable',
  };

  Map<String, dynamic> toJson() => {
    'v': 1,
    'engine': engine.name,
    'engineVersion': engineVersion,
    'displayName': displayName,
    'state': stateToken,
    'approval': approvalRequestId == null
        ? null
        : {'requestId': approvalRequestId},
    'capabilities': capabilities.toJson(),
    'limits': {'maxUploadBytes': maxUploadBytes},
  };

  factory AgentProfile.fromJson(Map<String, dynamic> body) {
    try {
      exact(body, [
        'v',
        'engine',
        'engineVersion',
        'displayName',
        'state',
        'approval',
        'capabilities',
        'limits',
      ]);
      if (body['v'] != 1 ||
          !['hermes', 'openclaw'].contains(body['engine']) ||
          ![
            'ready',
            'approval_required',
            'unreachable',
          ].contains(body['state'])) {
        protocolFail('invalid_shape');
      }
      _optionalText(body['engineVersion'], 40, RegExp(r'^[0-9A-Za-z.+-]+$'));
      _optionalText(body['displayName'], 80);
      final approval = body['approval'];
      if ((body['state'] == 'approval_required') != (approval != null)) {
        protocolFail('invalid_shape');
      }
      if (approval != null) {
        exact(approval, ['requestId']);
        if (approval['requestId'] == null) protocolFail('invalid_shape');
        _optionalText(approval['requestId'], 128, RegExp(r'^[0-9A-Za-z_-]+$'));
      }
      final limits = protocolMap(body['limits']);
      exact(limits, ['maxUploadBytes']);
      final max = limits['maxUploadBytes'];
      if (max != null && (max is! int || max < 0 || max > 9007199254740991)) {
        protocolFail('invalid_shape');
      }
      return AgentProfile(
        engine: AgentEngineKind.values.byName(body['engine'] as String),
        engineVersion: body['engineVersion'] as String?,
        displayName: body['displayName'] as String?,
        state: switch (body['state']) {
          'ready' => AgentProfileState.ready,
          'approval_required' => AgentProfileState.approvalRequired,
          _ => AgentProfileState.unreachable,
        },
        approvalRequestId: approval?['requestId'] as String?,
        capabilities: AgentCapabilities.fromJson(
          protocolMap(body['capabilities']),
        ),
        maxUploadBytes: max as int?,
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiAgentProfileFailed,
        fields: {
          'reason': LogValue.token('invalid'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.agentProfileInvalid),
        },
      );
      rethrow;
    }
  }
}

void _optionalText(dynamic value, int max, [RegExp? pattern]) {
  if (value == null) return;
  if (value is! String ||
      value.runes.length > max ||
      RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(value) ||
      pattern != null && !pattern.hasMatch(value)) {
    protocolFail('invalid_shape');
  }
}
