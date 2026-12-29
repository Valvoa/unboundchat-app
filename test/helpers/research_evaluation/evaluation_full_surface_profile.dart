// SPDX-License-Identifier: MIT
// Opt-in evaluation resource ownership; installation is not semantic qualification.
import 'dart:io';
import 'dart:async';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'evaluation_local_capability_bindings.dart';
import 'research_evaluation_harness.dart';
import 'evaluation_tool_binding_contract.dart';
import 'evaluation_context_compressor.dart';
import 'evaluation_deadlines.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';

/// Caller owns a genuine controlled plugin/channel, never real OS delivery.
typedef EvaluationPlatformBoundary = ({
  FlutterLocalNotificationsPlugin notifications,
  TargetPlatform notificationPlatform,
  Future<void> Function() retire,
});
typedef EvaluationPlatformFactory =
    Future<EvaluationPlatformBoundary> Function(
      void Function(Future<void> Function()) registerCleanup,
    );

typedef EvaluationSandboxBoundary = ({
  AgentCodeRpcSandbox sandbox,
  Future<void> Function() retire,
});
typedef EvaluationSandboxFactory =
    Future<EvaluationSandboxBoundary> Function(
      void Function(Future<void> Function()) registerCleanup,
    );

/// Genuine supplied bindings and their initialization/awaited retirement.
class EvaluationSurfaceComponent {
  const EvaluationSurfaceComponent({
    required this.name,
    required this.executors,
    required this.compose,
    required this.disclosure,
  });
  final String name;
  final EvaluationExecutors executors;
  final EvaluationPostCompose compose;
  final Map<String, Object?> disclosure;
}

/// A failed preparation retains globals and can rejoin the same cleanup future.
class EvaluationSurfacePreparationFailure implements Exception {
  EvaluationSurfacePreparationFailure(
    this.root,
    this.cause,
    this.causeStack,
    this.retire,
  );
  final Directory root;
  final Object cause;
  final StackTrace causeStack;
  final Future<void> Function() retire;
  @override
  String toString() => 'evaluation_full_surface_preparation_retained';
}

/// Caller retains this owner and retries retirement; the primary failure survives.
class EvaluationSurfaceRetirementFailure implements Exception {
  EvaluationSurfaceRetirementFailure(
    this.owner,
    this.cause,
    this.causeStack, {
    this.retirementCause,
    this.retirementStack,
  });
  final EvaluationFullSurfaceOwner owner;
  final Object? retirementCause;
  final StackTrace? retirementStack;
  final Object cause;
  final StackTrace causeStack;
  @override
  String toString() => 'evaluation_full_surface_owner_retained';
}

/// Exclusive process-local globals remain owned until actual graph retirement.
class EvaluationFullSurfaceOwner {
  EvaluationFullSurfaceOwner._(
    this.root,
    this._previousPaths,
    this.boundary,
    this.reminders,
    this.cron,
    this.components,
    this.metadata,
    this.transferAdmission,
    this._retireBoundary,
    this.codeSandbox,
  );
  static bool _leased = false;
  final Directory root;
  Directory get graphRoot => Directory(p.join(root.path, 'graph'));
  bool get isRetired => _closed;
  String? _claimedTask;
  final AgentCodeRpcSandbox codeSandbox;
  final PathProviderPlatform _previousPaths;
  final EvaluationPlatformBoundary boundary;
  final AgentReminderService reminders;
  final EvaluationLocalCronBindings cron;
  final List<EvaluationSurfaceComponent> components;
  final Map<String, Object?> metadata;
  final AiTransferClientAdmission Function() transferAdmission;
  final Future<void> Function() _retireBoundary;
  ResearchEvaluationHarness? _harness;
  bool _closed = false;
  final bindingReceipts = <Map<String, Object?>>[];

  static Future<EvaluationFullSurfaceOwner> prepare({
    required EvaluationPlatformFactory platformBoundary,
    required EvaluationSandboxFactory sandboxBoundary,
    Future<Directory> Function()? createRoot,
    required AiTransferClientAdmission Function() transferAdmission,
    required DateTime Function() clock,
    required TargetPlatform runtimePlatform,
    required List<EvaluationSurfaceComponent> components,
    Duration retirementTimeout = evaluationRetirementWait,
  }) async {
    if (_leased) throw StateError('evaluation_platform_owner_already_active');
    if (runtimePlatform != defaultTargetPlatform) {
      throw ArgumentError('evaluation_runtime_platform_disclosure_mismatch');
    }
    final names = components.map((c) => c.name).toSet();
    if (names.length != components.length ||
        !names.containsAll({'browser', 'ocr_ui', 'vision_url'})) {
      throw ArgumentError('evaluation_full_surface_component_declaration');
    }
    for (final component in components) {
      if (component.disclosure['native_executors'] != true ||
          component.disclosure['semantic_branches'] is! Map ||
          component.disclosure['provider_boundary'] is! String) {
        throw ArgumentError('evaluation_full_surface_component_disclosure');
      }
    }
    _leased = true;
    final previous = PathProviderPlatform.instance;
    late final Directory root;
    try {
      root =
          await (createRoot?.call() ??
              Directory.systemTemp.createTemp('owned-native-surface-'));
    } catch (_) {
      _leased = false;
      rethrow;
    }
    EvaluationPlatformBoundary? boundary;
    final cleanups = <Future<void> Function()>[];
    Future<void>? pending;
    Future<void> retireBoundary() async {
      while (cleanups.isNotEmpty) {
        pending ??= Future<void>.sync(cleanups.last);
        await pending!.timeout(retirementTimeout);
        cleanups.removeLast();
        pending = null;
      }
    }

    Future<void> retirePreparation() async {
      await retireBoundary();
      AppDirectories.clearCache();
      PathProviderPlatform.instance = previous;
      await root.delete(recursive: true);
      _leased = false;
    }

    try {
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _OwnedSurfacePaths(root);
      final actual = await AppDirectories.getAppDataDirectory();
      if (!p.isWithin(root.path, await actual.resolveSymbolicLinks())) {
        throw StateError('evaluation_platform_root_escape');
      }
      boundary = await platformBoundary(cleanups.add);
      if (!cleanups.any((cleanup) => identical(cleanup, boundary!.retire))) {
        cleanups.add(boundary.retire);
        throw StateError('evaluation_platform_cleanup_identity');
      }
      if (runtimePlatform != defaultTargetPlatform) {
        throw StateError('evaluation_initialized_platform_disclosure_mismatch');
      }
      final sandbox = await sandboxBoundary(cleanups.add);
      if (!cleanups.any((cleanup) => identical(cleanup, sandbox.retire))) {
        cleanups.add(sandbox.retire);
        throw StateError('evaluation_sandbox_cleanup_identity');
      }
      await Directory(p.join(root.path, 'graph')).create();
      final reminders = AgentReminderService(
        channelName: () => 'Controlled evaluation reminders',
        channelDescription: () => 'No real OS notification delivery',
        notifications: boundary.notifications,
        platform: boundary.notificationPlatform,
        clock: clock,
        enabled: () => true,
      );
      return EvaluationFullSurfaceOwner._(
        root,
        previous,
        boundary,
        reminders,
        EvaluationLocalCronBindings(
          notifications: boundary.notifications,
          clock: clock,
        ),
        List.unmodifiable(components),
        {
          'profile': 'owned_native_local_surface_v1',
          'runtime_platform': defaultTargetPlatform.name,
          'host_operating_system': Platform.operatingSystem,
          'notification_platform': boundary.notificationPlatform.name,
          'notification_transport': 'controlled_native_plugin_channel',
          'real_os_delivery': false,
          'sandbox_boundary': 'owned_existing_native_body',
          'image_generation_provider': 'unconfigured',
          'speech_provider': 'unconfigured',
          'audio_transcription_provider': 'unconfigured',
          'ssh_targets': 'unconfigured',
          'mcp_servers': 'unconfigured',
          'components': {for (final c in components) c.name: c.disclosure},
          'claim':
              'executor installation only; actual binding admission required',
        },
        transferAdmission,
        retireBoundary,
        sandbox.sandbox,
      );
    } catch (error, stack) {
      try {
        await retirePreparation();
      } catch (_) {
        throw EvaluationSurfacePreparationFailure(
          root,
          error,
          stack,
          retirePreparation,
        );
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  List<AgentCapabilityExecutor> additionalExecutors(
    ResearchEvaluationDependencies dependencies,
  ) => [
    ...evaluationLocalDocumentBindings(dependencies),
    ...evaluationLocalReminderBindings(dependencies),
    ...cron.executors(dependencies),
    for (final component in components) ...component.executors(dependencies),
  ];

  Future<void> postCompose(
    EvaluationComposedGraph graph,
    void Function(Future<void> Function()) registerCleanup,
  ) async {
    attach(graph.harness);
    for (final component in components) {
      await component.compose(graph, registerCleanup);
    }
    await cron.compose(graph, registerCleanup);
  }

  void claimTask(String runId) {
    if (_closed ||
        _claimedTask != null ||
        runId.isEmpty ||
        runId.length > 200) {
      throw StateError('evaluation_full_surface_task_owner');
    }
    _claimedTask = runId;
  }

  void attach(ResearchEvaluationHarness harness) {
    if (_closed ||
        _claimedTask == null ||
        harness.model.runId != _claimedTask ||
        !identical(harness.codeSandbox, codeSandbox) ||
        (_harness != null && !identical(_harness, harness)) ||
        harness.root.path != graphRoot.path) {
      throw StateError('evaluation_full_surface_graph_owner');
    }
    _harness = harness;
  }

  Future<void> beforeReasonerRequest(
    Map<String, Object?> request,
    TurnRequest? turn,
  ) async {
    final harness = _harness;
    if (_closed || harness == null || turn == null) {
      throw StateError('evaluation_full_surface_unknown_turn');
    }
    turn.scope.token.requirePrivacyCurrent();
    final payload = (request['payload'] as Map).cast<String, Object?>();
    final contract = EvaluationToolBindingContract.fromQualification({
      'tool_binding_contract': 'full_advertised_surface_v1',
    })!;
    try {
      bindingReceipts.add(
        contract.admit(
          manifest: turn.prompt.surface,
          actualScopeManifest: turn.scope.surface.toManifest(),
          definitions: harness.kernel.definitions,
          outgoingTools: (payload['tools'] as List)
              .map((row) => (row as Map).cast<String, Object?>())
              .toList(),
          sessionProvenance: {
            'session_id': turn.scope.session.id,
            'session_uuid': turn.scope.session.sessionUuid,
            'actual_run_id': turn.scope.run.id,
            'turn_kind': turn.scope.kind.name,
            'frozen_at': turn.prompt.frozenAt.toIso8601String(),
            'prompt_fingerprint': turn.prompt.fingerprint,
            'model_key': turn.prompt.modelKey,
          },
          configuration: {
            ...metadata,
            'actual_advertised_tool_names':
                turn.scope.surface.tools.map((tool) => tool.name).toList()
                  ..sort(),
          },
          requestKind: payload['request_kind'] as String,
          trustedAuxiliaryPhase:
              (payload['request_kind'] == 'compression' &&
                  evaluationModelRequestKind == 'compression') ||
              evaluationAuxiliaryPhaseIsCurrent(
                payload['request_kind'] as String,
              ),
          turnKind: turn.scope.kind,
        ),
      );
    } on EvaluationToolBindingFailure catch (failure) {
      bindingReceipts.add(failure.receipt);
      rethrow;
    }
  }

  Future<AiTransferConsentOperation> beforeSend(
    ResearchEvaluationHarness harness,
    int conversationId,
  ) async {
    if (_closed || !identical(_harness, harness)) {
      throw StateError('evaluation_full_surface_transfer_owner');
    }
    final admission = transferAdmission();
    await admission.requireCurrent();
    if (admission.service.identity != harness.db.localDataIdentity) {
      throw StateError('evaluation_full_surface_transfer_identity');
    }
    final operation = admission.service.beginOperation();
    if (!admission.service.isOperationCurrent(operation)) {
      throw StateError('evaluation_full_surface_transfer_stale');
    }
    return operation;
  }

  Future<void> close({
    String? taskRunId,
    Duration retirementTimeout = evaluationRetirementWait,
  }) async {
    if (_claimedTask != null && taskRunId != _claimedTask) {
      throw StateError('evaluation_full_surface_wrong_task_retirement');
    }
    if (_closed) return;
    final harness = _harness;
    try {
      await harness?.close(
        keepRoot: true,
        retirementTimeout: retirementTimeout,
      );
    } catch (error, stack) {
      if (harness?.isRetired != true) {
        throw EvaluationSurfaceRetirementFailure(this, error, stack);
      }
      try {
        await _retirePlatform();
      } catch (cleanup, cleanupStack) {
        throw EvaluationSurfaceRetirementFailure(
          this,
          error,
          stack,
          retirementCause: cleanup,
          retirementStack: cleanupStack,
        );
      }
      Error.throwWithStackTrace(error, stack);
    }
    try {
      await _retirePlatform();
    } catch (error, stack) {
      throw EvaluationSurfaceRetirementFailure(this, error, stack);
    }
  }

  Future<void> _retirePlatform() async {
    await _retireBoundary();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _previousPaths;
    await root.delete(recursive: true);
    _leased = false;
    _closed = true;
  }
}

class _OwnedSurfacePaths extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _OwnedSurfacePaths(this.root);
  final Directory root;
  Future<String> _path(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;
  @override
  Future<String?> getApplicationSupportPath() => _path('support');
  @override
  Future<String?> getApplicationDocumentsPath() => _path('documents');
  @override
  Future<String?> getTemporaryPath() => _path('temporary');
  @override
  Future<String?> getApplicationCachePath() => _path('cache');
}
