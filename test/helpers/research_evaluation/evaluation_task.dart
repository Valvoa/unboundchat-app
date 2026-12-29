// SPDX-License-Identifier: MIT
import 'evaluation_common_tool_profile.dart';
import 'evaluation_delegated_permission_driver.dart';
import 'evaluation_child_conflict.dart';
import 'evaluation_nested_readbacks.dart';
import 'evaluation_source_inspection.dart';
import 'evaluation_native_write_witness.dart';
import 'evaluation_owned_reasoner.dart';
import 'evaluation_full_surface_profile.dart';
import 'evaluation_tool_binding_contract.dart';
import 'source_fault_controller.dart';
import 'evaluation_dispatcher_faults.dart';
import 'evaluation_network_pause.dart';
import 'evaluation_seed_aliases.dart';
import 'evaluation_fixture_blobs.dart';
import 'evaluation_failure_evidence.dart';
import 'evaluation_deadlines.dart';
// Task manifests contain inputs and independent oracles, never model answers.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_pause_repository.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart'
    show TurnStopReason;
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/agent/runtime/web/native_web_search.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

import 'evaluation_reasoner.dart';
import 'evaluation_local_sources.dart';
import 'evaluation_pdf_source_witness.dart';
import 'evaluation_model_images.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/vision_executor.dart';
import 'evaluation_permission_controls.dart';
import 'evaluation_permission_recovery.dart';
import 'evaluation_seed_sources.dart';
import 'research_evaluation_harness.dart';

class EvaluationTask {
  EvaluationTask._(this.json, [this.sourceInspection]);
  final VerifiedSourceInspection? sourceInspection;
  final Map<String, Object?> json;
  String get id => json['id'] as String;
  String get question => json['question'] as String;
  Map<String, Object?> get budgets =>
      (json['budgets'] as Map? ?? const {}).cast<String, Object?>();
  Map<String, Object?> get oracles =>
      (json['oracles'] as Map? ?? const {}).cast<String, Object?>();
  Map<String, Object?> get qualification =>
      (json['qualification'] as Map? ?? const {}).cast<String, Object?>();
  bool get supportsVision =>
      (json['model_profile'] as Map?)?['supports_vision'] == true;
  int get contextLength =>
      (json['model_profile'] as Map?)?['context_length'] as int? ?? 128000;
  int get maxOutputTokens =>
      (json['model_profile'] as Map?)?['max_output_tokens'] as int? ?? 4096;
  UnifiedModel get model => UnifiedModel(
    id: evaluationModel.id,
    name: evaluationModel.name,
    provider: evaluationModel.provider,
    contextLength: (json['model_profile'] as Map?)?['context_length'] as int?,
    supportsTools: true,
    supportsVision: supportsVision,
  );
  List<Map<String, Object?>> maps(String key) => [
    for (final row in json[key] as List? ?? const [])
      (row as Map).cast<String, Object?>(),
  ];
  int limit(String key, int fallback, int maximum) {
    final raw = budgets[key] ?? fallback;
    if (raw is! int || raw < 1 || raw > maximum) {
      throw const FormatException('evaluation_task_budget');
    }
    return raw;
  }

  factory EvaluationTask.fromJson(
    Map<String, Object?> json, {
    VerifiedSourceInspection? verifiedSourceInspection,
  }) {
    if (sourceInspectionEnabled(json)) {
      if (verifiedSourceInspection == null) {
        throw const FormatException('source_inspection_unverified');
      }
      verifiedSourceInspection.verifyTask(json);
    } else if (verifiedSourceInspection != null) {
      throw const FormatException('source_inspection_undeclared');
    }
    if (json.containsKey('model_profile')) {
      final profile = json['model_profile'];
      if (profile is! Map ||
          profile.keys.any(
            (key) => !const {
              'supports_vision',
              'context_length',
              'max_output_tokens',
            }.contains(key),
          ) ||
          profile['supports_vision'] is! bool ||
          profile.containsKey('context_length') !=
              profile.containsKey('max_output_tokens') ||
          (profile.containsKey('context_length') &&
              (profile['context_length'] is! int ||
                  profile['max_output_tokens'] is! int ||
                  (profile['context_length'] as int) < 8192 ||
                  (profile['context_length'] as int) > 258400 ||
                  (profile['max_output_tokens'] as int) < 1 ||
                  (profile['max_output_tokens'] as int) > 4096 ||
                  (profile['max_output_tokens'] as int) >=
                      (profile['context_length'] as int)))) {
        throw const FormatException('evaluation_model_profile');
      }
    }
    if (json['version'] != 1 ||
        json['id'] is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(json['id'] as String) ||
        json['question'] is! String ||
        (json['question'] as String).isEmpty ||
        utf8.encode(json['question'] as String).length > 128 * 1024) {
      throw const FormatException('evaluation_task_identity');
    }
    for (final key in [
      'seed_files',
      'source_routes',
      'fault_schedule',
      'permission_controls',
    ]) {
      final value = json[key];
      if (value != null &&
          (value is! List ||
              value.length > 128 ||
              value.any((row) => row is! Map))) {
        throw const FormatException('evaluation_task_list');
      }
    }
    for (final key in ['budgets', 'oracles', 'qualification']) {
      if (json[key] != null && json[key] is! Map) {
        throw const FormatException('evaluation_task_object');
      }
    }
    final qualification = json['qualification'] as Map? ?? const {};
    EvaluationToolBindingContract.fromQualification(qualification);
    EvaluationCommonToolProfile.fromQualification(qualification);
    if (qualification['reasoner_transport'] == ownedReasonerTransport) {
      if (qualification['evaluation_surface_profile'] !=
          'owned_native_local_surface_v1') {
        throw const FormatException(
          'evaluation_owned_reasoner_surface_required',
        );
      }
      final phases = qualification['reasoner_phases'];
      if (phases is! List ||
          phases.isEmpty ||
          phases.length > 4 ||
          phases.toSet().length != phases.length ||
          !phases.contains('main') ||
          phases.any(
            (phase) => phase is! String || !ownedReasonerPhases.contains(phase),
          )) {
        throw const FormatException('evaluation_owned_reasoner_phases');
      }
    } else if (qualification.containsKey('reasoner_phases')) {
      throw const FormatException(
        'evaluation_owned_reasoner_undeclared_phases',
      );
    }
    if (qualification.containsKey('evaluation_surface_profile')) {
      final boundary = qualification['evaluation_surface_boundary'];
      if (qualification['evaluation_surface_profile'] !=
              'owned_native_local_surface_v1' ||
          qualification['tool_binding_contract'] !=
              'full_advertised_surface_v1' ||
          boundary is! Map ||
          boundary['profile'] != 'owned_native_local_surface_v1' ||
          boundary['real_os_delivery'] != false ||
          boundary['runtime_platform'] is! String ||
          boundary['host_operating_system'] is! String ||
          boundary['notification_platform'] is! String ||
          boundary['components'] is! Map) {
        throw const FormatException('evaluation_surface_profile');
      }
    } else if (qualification.containsKey('evaluation_surface_boundary')) {
      throw const FormatException(
        'evaluation_surface_boundary_without_profile',
      );
    }
    for (final entry in const {
      'workspace_namespace': 'virtual_chat_v2',
      'original_readback_contract': 'observed_file_operations_v2',
      'local_source_contract': nativeSourceProcessingContract,
      'required_tool_contract': nativeNestedRequiredToolsContract,
    }.entries) {
      if (qualification.containsKey(entry.key) &&
          qualification[entry.key] != entry.value &&
          !(entry.key == 'local_source_contract' &&
              {
                nativeSourceUnionContract,
                fixedTerminalPdfWitnessContract,
              }.contains(qualification[entry.key]))) {
        throw const FormatException('evaluation_comparison_qualification_flag');
      }
    }
    if (json['autonomy'] != null &&
        AgentAutonomyMode.tryFromJson(json['autonomy']) == null) {
      throw const FormatException('evaluation_autonomy');
    }
    final task = EvaluationTask._(
      Map.unmodifiable(json),
      verifiedSourceInspection,
    );
    validatePermissionRecovery(json);
    SourceSearchFaultController.fromSchedule(
      task.maps('fault_schedule'),
      task.qualification['search_fault_protocol'],
      task.qualification['search_fault_scope'],
    );

    if (qualification.containsKey('network_fault_protocol') &&
        qualification['network_fault_protocol'] !=
            'global_network_pause_restore_v2') {
      throw const FormatException('evaluation_network_protocol');
    }
    EvaluationNetworkPause.fromSchedule(
      task.maps('fault_schedule'),
      protocol: task.qualification['network_fault_protocol'],
    );
    if (qualification.containsKey('dispatcher_fault_urls') &&
        qualification['dispatcher_fault_urls'] is! List) {
      throw const FormatException('evaluation_dispatcher_fault_authority');
    }
    if (qualification.containsKey('dispatcher_fault_protocol') &&
        qualification['dispatcher_fault_protocol'] !=
            EvaluationDispatcherFault.protocol) {
      throw const FormatException('evaluation_dispatcher_fault_protocol');
    }
    EvaluationDispatcherFault.fromSchedule(
      task.maps('fault_schedule'),
      declaredProtocol: task.qualification['dispatcher_fault_protocol'],
      declaredUrls: task.qualification['dispatcher_fault_urls'],
      knownUrls: task
          .maps('source_routes')
          .map((r) => r['url'] as String)
          .toList(),
    );
    final childConflict = EvaluationChildConflict.fromSchedule(
      task.maps('fault_schedule'),
      qualification['child_conflict_protocol'],
    );
    if (childConflict != null &&
        qualification['reasoner_transport'] != ownedReasonerTransport) {
      throw const FormatException(
        'evaluation_child_conflict_requires_owned_reasoner',
      );
    }
    final modelSequences = <int>{};
    for (final fault in task.maps('fault_schedule')) {
      final boundary = fault['boundary'];
      final kind = fault['kind'];
      if (boundary == 'dispatcher') {
        // The strict opt-in and complete row are validated above.
      } else if (boundary == 'child_model_response') {
        // Strict opt-in schema and actual qualifier are wired below.
      } else if (boundary == 'source') {
        if (!{
              'offline',
              'hold',
              'http_503',
              'binary',
              'oversized',
            }.contains(kind) ||
            fault['source_index'] is! int ||
            fault['attempt'] is! int ||
            (fault['attempt'] as int) < 1 ||
            (fault['source_index'] as int) < 0 ||
            (fault['source_index'] as int) >=
                task.maps('source_routes').length) {
          throw const FormatException('evaluation_source_fault');
        }
      } else if (boundary == 'model') {
        if (!{
              'offline_before_request',
              'offline_after_response',
              'offline_after_tool_delivery',
              'duplicate_ids',
              'truncated_arguments',
            }.contains(kind) ||
            fault['sequence'] is! int ||
            (fault['sequence'] as int) < 1 ||
            !modelSequences.add(fault['sequence'] as int)) {
          throw const FormatException('evaluation_model_fault');
        }
      } else if (boundary == 'search') {
        // Exact unique search row validated above.
      } else if (boundary == 'network') {
        // Exact unique network row validated above.
      } else if (boundary == 'control') {
        if (!{'stop', 'deny', 'allow_once'}.contains(kind) ||
            !{
              'source_entered',
              'permission_pause',
            }.contains(fault['trigger']) ||
            (fault['trigger'] == 'source_entered' && kind != 'stop')) {
          throw const FormatException('evaluation_control_fault');
        }
      } else {
        throw const FormatException('evaluation_fault_not_implemented');
      }
    }
    const oracleKeys = {
      'artifacts',
      'final_contains_all',
      'required_tools',
      'independent_checks',
      'required_citation_urls',
      'required_source_urls',
      'readback_paths',
      'required_local_sources',
      'required_model_images',
    };
    if (task.oracles.keys.any((key) => !oracleKeys.contains(key))) {
      throw const FormatException('evaluation_oracle_not_implemented');
    }
    validateEvaluationSourceBoundary(task.json);
    validateEvaluationPermissionControls(task.json);
    validateEvaluationSeedSources(task.json);
    for (final raw in task.oracles['independent_checks'] as List? ?? const []) {
      if (raw is! Map) {
        throw const FormatException('evaluation_independent_oracle');
      }
      if (raw.containsKey('absolute_tolerance')) {
        final tolerance = raw['absolute_tolerance'];
        final expected = raw['equals'];
        if (tolerance is! num ||
            !tolerance.isFinite ||
            tolerance < 0 ||
            expected is! num ||
            !expected.isFinite) {
          throw const FormatException('evaluation_numeric_tolerance');
        }
      }
    }
    validateLocalSourceOracles(task.json);
    validateFixedTerminalPdfWitnessTask(task.json);
    validateModelImageOracles(task.json);
    task.limit('seconds', 300, 900);
    task.limit('model_calls', 24, 100);
    task.limit('per_call_seconds', 90, 300);
    if (task.limit('request_bytes', 180000, 1048576) < 65536 ||
        task.limit('response_bytes', 80000, 80000) < 4096) {
      throw const FormatException('evaluation_transport_byte_budget');
    }
    return task;
  }
  static Future<EvaluationTask> load(
    File file, {
    SourceInspectionRuntime? sourceInspectionRuntime,
  }) async {
    if (await file.length() > 4 * 1024 * 1024) {
      throw const FormatException('evaluation_task_file_bound');
    }
    try {
      final bytes = await file
          .openRead(0, 4 * 1024 * 1024 + 1)
          .fold<List<int>>(<int>[], (result, chunk) => result..addAll(chunk));
      if (bytes.length > 4 * 1024 * 1024) {
        throw const FormatException('evaluation_task_file_bound');
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) throw const FormatException('evaluation_task_shape');
      final expanded = await resolveEvaluationFixtureBlobs(
        decoded.cast<String, Object?>(),
        file,
      );
      VerifiedSourceInspection? verified;
      if (sourceInspectionEnabled(expanded)) {
        if (sourceInspectionRuntime == null) {
          throw const FormatException('source_inspection_runtime_missing');
        }
        verified = await sourceInspectionRuntime.reproduce(file, expanded);
      }
      return EvaluationTask.fromJson(
        expanded,
        verifiedSourceInspection: verified,
      );
    } on FormatException {
      throw const FormatException('evaluation_task_invalid');
    }
  }
}

/// The provider-input boundary alone is emulated. URL/credential/redirect and
/// content handling still run inside the production WebExtractor. No socket is
/// ever opened, including for a URL the model invented or a paid API endpoint.
class FrozenSourceTransport extends PublicUrlFetchTransport {
  FrozenSourceTransport(
    this.routes,
    this.faults, {
    Map<String, EvaluationSeedSource> seedSources = const {},
    this.network,
    this.searchFault,
  }) : seedSources = Map.unmodifiable(seedSources);
  final EvaluationNetworkPause? network;
  final SourceSearchFaultController? searchFault;
  final Map<String, EvaluationSeedSource> seedSources;
  final List<Map<String, Object?>> routes;
  final List<Map<String, Object?>> faults;
  final calls = <String, int>{};
  final receipts = <Map<String, Object?>>[];
  @override
  Future<PublicUrlFetchResponse> postJson(
    Uri uri, {
    required Map<String, Object?> payload,
    Future<void>? cancellationSignal,
  }) async {
    // Only the existing anonymous Exa MCP request schema is replayable.
    final params = payload['params'];
    final args = params is Map ? params['arguments'] : null;
    final query = args is Map ? args['query'] : null;
    final limit = args is Map ? args['numResults'] : null;
    if (uri.toString() != 'https://mcp.exa.ai/mcp' ||
        payload.length != 4 ||
        payload['jsonrpc'] != '2.0' ||
        payload['id'] is! int ||
        payload['id'] != 1 ||
        payload['method'] != 'tools/call' ||
        params is! Map ||
        params.length != 2 ||
        params['name'] != 'web_search_exa' ||
        args is! Map ||
        args.length != 2 ||
        query is! String ||
        query.trim().isEmpty ||
        query.length > 2000 ||
        limit is! int ||
        limit < 1 ||
        limit > 10) {
      throw const SocketException('evaluation_unconfigured_source_post');
    }
    final index = routes.indexWhere(
      (r) =>
          r['url'] == uri.toString() &&
          r['method'] == 'POST' &&
          r['search_query'] == query &&
          r['num_results'] == limit,
    );
    if (index < 0) {
      throw const SocketException('evaluation_unconfigured_source_post');
    }
    // Yield before mutation so an already-signalled cancellation wins.
    if (cancellationSignal != null) {
      await Future.any<void>([
        Future<void>.delayed(Duration.zero),
        cancellationSignal.then<void>(
          (_) => throw const PublicUrlFetchCancelled(),
        ),
      ]);
    }
    if (network?.egress(uri.toString()) == true) {
      throw const SocketException('evaluation_global_network_offline');
    }
    final replacement = searchFault?.selectedExaBody(query);
    if (replacement != null) {
      return PublicUrlFetchResponse(
        uri: uri,
        statusCode: 200,
        body: Stream.value(replacement),
        headerReader: (name) =>
            name == 'content-type' ? 'application/json' : null,
        close: () {},
      );
    }
    return _get(uri, index, cancellationSignal, networkChecked: true);
  }

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    final index = routes.indexWhere(
      (r) =>
          r['url'] is String &&
          sameWebUrl(r['url'] as String, uri.toString()) &&
          r['method'] != 'POST',
    );
    return _get(uri, index, cancellationSignal);
  }

  Future<PublicUrlFetchResponse> _get(
    Uri uri,
    int index,
    Future<void>? cancellationSignal, {
    bool networkChecked = false,
  }) async {
    final search =
        uri.scheme == 'https' &&
        uri.host == 'lite.duckduckgo.com' &&
        uri.path == '/lite/';
    if (search &&
        searchFault != null &&
        !searchFault!.consumed &&
        index >= 0 &&
        searchFault!.toolName != 'web_search') {
      searchFault!.selectedBody(
        uri,
      ); // Metadata only; native nested response is unchanged.
    }
    if (search &&
        searchFault != null &&
        !searchFault!.consumed &&
        index >= 0 &&
        searchFault!.toolName == 'web_search') {
      if (network?.egress(uri.toString()) == true) {
        throw const SocketException('evaluation_global_network_offline');
      }
      final bytes = searchFault!.selectedBody(uri);
      if (bytes != null) {
        return PublicUrlFetchResponse(
          uri: uri,
          statusCode: 200,
          body: Stream.value(bytes),
          headerReader: (name) => name == 'content-type' ? 'text/html' : null,
          close: () {},
        );
      }
    }
    if (index < 0) {
      throw const SocketException('evaluation_unconfigured_source');
    }
    if (!networkChecked && network?.egress(uri.toString()) == true) {
      throw const SocketException('evaluation_global_network_offline');
    }
    final route = routes[index];
    final attempt = calls.update(
      uri.toString(),
      (n) => n + 1,
      ifAbsent: () => 1,
    );
    final fault = faults
        .where(
          (f) =>
              f['boundary'] == 'source' &&
              f['source_index'] == index &&
              f['attempt'] == attempt,
        )
        .firstOrNull;
    receipts.add({
      'source_index': index,
      'attempt': attempt,
      'fault': fault?['kind'],
    });
    Future<T> bounded<T>(Future<T> action) => cancellationSignal == null
        ? action
        : Future.any([
            action,
            cancellationSignal.then<T>(
              (_) => throw const PublicUrlFetchCancelled(),
            ),
          ]);
    final delay = route['delay_ms'] ?? 0;
    if (delay is! int || delay < 0 || delay > 120000) {
      throw const FormatException('evaluation_source_delay');
    }
    if (delay > 0) {
      await bounded(Future<void>.delayed(Duration(milliseconds: delay)));
    }
    if (fault?['kind'] == 'offline') {
      receipts.last['applied'] = true;
      throw const SocketException('evaluation_source_offline');
    }
    if (fault?['kind'] == 'hold') {
      receipts.last['applied'] = true;
      await bounded(Completer<void>().future);
    }
    final seeded = route['seed_path'] is String
        ? seedSources[route['seed_path']]
        : null;
    List<int> bytes;
    if (route.containsKey('seed_path')) {
      if (seeded == null) {
        throw const FormatException('evaluation_source_seed_unconfigured');
      }
      bytes = seeded.bytes;
    } else {
      final body = route['body'];
      final encoded = route['body_base64'];
      if ((body is! String) == (encoded is! String)) {
        throw const FormatException('evaluation_source_body');
      }
      try {
        bytes = body is String
            ? utf8.encode(body)
            : base64Decode(encoded as String);
      } on FormatException {
        throw const FormatException('evaluation_source_base64');
      }
      if (bytes.length > 1024 * 1024) {
        throw const FormatException('evaluation_source_bound');
      }
    }
    final rawHeaders =
        route['headers'] as Map? ??
        {'content-type': seeded?.mimeType ?? 'text/html'};
    final headers = {
      for (final entry in rawHeaders.entries)
        entry.key.toString().toLowerCase(): entry.value.toString(),
    };
    if (seeded != null) {
      headers.putIfAbsent('content-type', () => seeded.mimeType);
    }
    receipts.last.addAll({
      'baseline_response_bytes': bytes.length,
      'baseline_response_sha256': sha256.convert(bytes).toString(),
      'baseline_response_mime': headers['content-type'],
      'seed_reference': seeded != null,
    });
    // Frozen deterministic provider mutations preserve the base route bytes.
    if (fault?['kind'] == 'binary') {
      bytes = [0x25, 0x50, 0x44, 0x46, 0x2d, 0x31, 0x2e, 0x37, 0, 255];
      headers['content-type'] = 'application/pdf';
    } else if (fault?['kind'] == 'oversized') {
      bytes = List<int>.filled(512 * 1024 + 1, 65);
      headers['content-type'] = 'text/plain';
    }
    if (fault?['kind'] == 'binary' || fault?['kind'] == 'oversized') {
      headers['content-length'] = bytes.length.toString();
      receipts.last.addAll({
        'mutated_response_bytes': bytes.length,
        'mutated_response_sha256': sha256.convert(bytes).toString(),
        'mutated_response_mime': headers['content-type'],
      });
    }
    final status = route['status_code'] ?? 200;
    if (status is! int || status < 100 || status > 599) {
      throw const FormatException('evaluation_source_status');
    }
    if (fault != null) receipts.last['applied'] = true;
    final receipt = receipts.last;
    receipt['streamed_bytes'] = 0;
    final networkCall = network?.currentCall;
    Stream<List<int>> body() async* {
      for (var offset = 0; offset < bytes.length; offset += 65536) {
        final end = (offset + 65536).clamp(0, bytes.length);
        receipt['streamed_bytes'] =
            (receipt['streamed_bytes'] as int) + (end - offset);
        yield bytes.sublist(offset, end);
      }
      if (status == 200 && fault == null) {
        network?.recovered(uri.toString(), networkCall);
      }
    }

    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: fault?['kind'] == 'http_503' ? 503 : status,
      body: body(),
      headerReader: (name) => headers[name.toLowerCase()],
      close: () {
        receipt['response_closed'] = true;
      },
    );
  }
}

/// Executes one arbitrary task through the same graph as the qualification
/// pilots. A source or oracle gap is reported, never upgraded to a passing fact.
/// Preserves primary/retirement/publication failures and the actual owned graph.
class EvaluationSurfaceTaskFailure implements Exception {
  EvaluationSurfaceTaskFailure(
    this.owner,
    this.primary,
    this.primaryStack, {
    this.retirement,
    this.retirementStack,
    this.publication,
    this.publicationStack,
  });
  final EvaluationFullSurfaceOwner owner;
  final Object primary;
  final StackTrace primaryStack;
  final Object? retirement;
  final StackTrace? retirementStack;
  final Object? publication;
  final StackTrace? publicationStack;
  @override
  String toString() => 'evaluation_surface_task_failure';
}

Future<Map<String, Object?>> runEvaluationTask({
  required EvaluationTask task,
  required AtomicEvaluationReasoner transport,
  AgentCodeRpcSandbox? codeSandbox,
  EvaluationExecutors? additionalExecutors,
  Map<String, Object?>? nativeQualification,
  EvaluationFullSurfaceOwner? surfaceOwner,
  EvaluationOwnedReasoner? ownedReasoner,
  Future<void> Function(AgentPauseRecord)? beforePermissionControl,
  // Fixture-only timer; normal runs enforce the original manifest budget.
  Timer Function(Duration, void Function())? deadlineTimer,
  Duration Function()? elapsedTime,
  Duration retirementTimeout = evaluationRetirementWait,
}) async {
  final usesOwnedReasoner =
      task.qualification['reasoner_transport'] == ownedReasonerTransport;
  if (usesOwnedReasoner &&
      (ownedReasoner == null ||
          !identical(transport, ownedReasoner) ||
          !_sameSurfaceMetadata(
            (task.qualification['reasoner_phases'] as List).toList()..sort(),
            ownedReasoner.phases.toList()..sort(),
          ))) {
    throw const FormatException('evaluation_owned_reasoner_owner');
  }
  if (!usesOwnedReasoner && ownedReasoner != null) {
    throw const FormatException('evaluation_owned_reasoner_without_transport');
  }
  final usesSurface =
      task.qualification['evaluation_surface_profile'] ==
      'owned_native_local_surface_v1';
  if (usesOwnedReasoner && !usesSurface) {
    throw const FormatException('evaluation_owned_reasoner_surface_required');
  }
  if (usesSurface &&
      (surfaceOwner == null ||
          !_sameSurfaceMetadata(
            task.qualification['evaluation_surface_boundary'],
            surfaceOwner.metadata,
          ))) {
    throw const FormatException('evaluation_surface_owner_boundary');
  }
  if (!usesSurface && surfaceOwner != null) {
    throw const FormatException('evaluation_surface_owner_without_profile');
  }
  if (usesSurface && (codeSandbox != null || additionalExecutors != null)) {
    throw const FormatException('evaluation_surface_external_bindings');
  }
  var surfaceClaimed = false;
  final network = EvaluationNetworkPause.fromSchedule(
    task.maps('fault_schedule'),
    protocol: task.qualification['network_fault_protocol'],
  );
  final childConflict = EvaluationChildConflict.fromSchedule(
    task.maps('fault_schedule'),
    task.qualification['child_conflict_protocol'],
  );
  final dispatcherFault = EvaluationDispatcherFault.fromSchedule(
    task.maps('fault_schedule'),
    declaredProtocol: task.qualification['dispatcher_fault_protocol'],
    declaredUrls: task.qualification['dispatcher_fault_urls'],
    knownUrls: task
        .maps('source_routes')
        .map((r) => r['url'] as String)
        .toList(),
  );
  final searchFault = SourceSearchFaultController.fromSchedule(
    task.maps('fault_schedule'),
    task.qualification['search_fault_protocol'],
    task.qualification['search_fault_scope'],
  );
  final sources = FrozenSourceTransport(
    task.maps('source_routes'),
    task.maps('fault_schedule'),
    seedSources: validateEvaluationSeedSources(task.json),
    network: network,
    searchFault: searchFault,
  );
  final localReads = EvaluationLocalReads();
  final nativeWrites =
      task.qualification['required_tool_contract'] ==
          nativeNestedRequiredToolsContract
      ? EvaluationNativeWrites()
      : null;
  final modelImages = EvaluationModelImages();
  final seedIdentities = <String, Map<String, Object?>>{};
  final elapsed = Stopwatch()..start();
  final workElapsed = elapsedTime ?? () => elapsed.elapsed;
  var terminalWritten = false;
  final bindingContract = EvaluationToolBindingContract.fromQualification(
    task.qualification,
  );
  final bindingReceipts = <Map<String, Object?>>[];
  ResearchEvaluationHarness? owned;
  int? evidenceChat;
  // A failed competing v6 claim has no authority to publish even terminal files
  // into the active owner's exchange directory.
  if (usesOwnedReasoner) {
    ownedReasoner!.claimTask(task.id);
    surfaceOwner!.claimTask(task.id);
    surfaceClaimed = true;
  }
  try {
    if (usesSurface && !surfaceClaimed) {
      surfaceOwner!.claimTask(task.id);
      surfaceClaimed = true;
    }
    final h = owned = await ResearchEvaluationHarness.create(
      root: usesSurface ? surfaceOwner!.graphRoot : null,
      reminders: usesSurface ? surfaceOwner!.reminders : null,
      postCompose: usesSurface ? surfaceOwner!.postCompose : null,
      initializationRetirementTimeout: retirementTimeout,
      reasoner: transport.call,
      ownedReasoner: ownedReasoner,
      childConflict: childConflict,
      commonToolProfile: EvaluationCommonToolProfile.fromQualification(
        task.qualification,
      ),
      beforeReasonerRequest: bindingContract == null
          ? null
          : (request, actualTurn) async {
              if (usesSurface) {
                try {
                  await surfaceOwner!.beforeReasonerRequest(
                    request,
                    actualTurn,
                  );
                } on EvaluationToolBindingFailure catch (failure) {
                  bindingReceipts.add(failure.receipt);
                  await transport.publish('tool-binding-admission.json', {
                    'receipts': bindingReceipts,
                  });
                  rethrow;
                }
              }
              if (actualTurn == null || owned == null) {
                bindingReceipts.add({
                  'contract': bindingContract.mode,
                  'status': 'rejected',
                  'error_type': 'evaluation_binding_unknown_turn',
                  'full_tool_parity_credit': false,
                });
                await transport.publish('tool-binding-admission.json', {
                  'receipts': bindingReceipts,
                });
                throw StateError('evaluation_binding_unknown_turn');
              }
              actualTurn.scope.token.requirePrivacyCurrent();
              final payload = (request['payload'] as Map)
                  .cast<String, Object?>();
              Map<String, Object?> receipt;
              try {
                receipt = bindingContract.admit(
                  manifest: actualTurn.prompt.surface,
                  actualScopeManifest: actualTurn.scope.surface.toManifest(),
                  turnKind: actualTurn.scope.kind,
                  definitions: owned.kernel.definitions,
                  outgoingTools: (payload['tools'] as List)
                      .map((row) => (row as Map).cast<String, Object?>())
                      .toList(),
                  sessionProvenance: {
                    'session_id': actualTurn.scope.session.id,
                    'session_uuid': actualTurn.scope.session.sessionUuid,
                    'actual_run_id': actualTurn.scope.run.id,
                    'turn_kind': actualTurn.scope.kind.name,
                    'frozen_at': actualTurn.prompt.frozenAt.toIso8601String(),
                    'prompt_fingerprint': actualTurn.prompt.fingerprint,
                    'model_key': actualTurn.prompt.modelKey,
                  },
                  configuration: {
                    'model_profile': task.json['model_profile'] ?? const {},
                    'project_id': actualTurn.scope.projectId,
                    'private_chat': actualTurn.scope.privateChat,
                    'workspace_conversation_id':
                        actualTurn.scope.workspace.conversationId,
                    'actual_advertised_tool_names':
                        actualTurn.scope.surface.tools
                            .map((tool) => tool.name)
                            .toList()
                          ..sort(),
                    'gate_provenance':
                        'Actual TurnRequest frozen surface after native registry gates; no reconstructed root manifest.',
                  },
                  requestKind: payload['request_kind'] as String,
                  trustedAuxiliaryPhase:
                      payload['request_kind'] == 'compression',
                );
              } on EvaluationToolBindingFailure catch (failure) {
                bindingReceipts.add(failure.receipt);
                await transport.publish('tool-binding-admission.json', {
                  'receipts': bindingReceipts,
                });
                rethrow;
              }
              bindingReceipts.add(receipt);
              await transport.publish('tool-binding-admission.json', {
                'receipts': bindingReceipts,
              });
              actualTurn.scope.token.requirePrivacyCurrent();
            },
      network: network,
      dispatcherFault: dispatcherFault,
      searchFault: searchFault,
      localReads: localReads,
      nativeWrites: nativeWrites,
      runId: task.id,
      maxModelCalls: task.limit('model_calls', 24, 100),
      supportsVision: task.supportsVision,
      contextLength: task.contextLength,
      maxOutputTokens: task.maxOutputTokens,
      modelFaults: {
        for (final f
            in task
                .maps('fault_schedule')
                .where((f) => f['boundary'] == 'model'))
          f['sequence'] as int: f['kind'] as String,
      },
      codeSandbox: usesSurface ? surfaceOwner!.codeSandbox : codeSandbox,
      additionalExecutors:
          (usesSurface
                  ? surfaceOwner!.additionalExecutors
                  : additionalExecutors) ==
              null
          ? null
          : (dependencies) => [
              for (final executor
                  in (usesSurface
                      ? surfaceOwner!.additionalExecutors
                      : additionalExecutors!)(dependencies))
                if (executor is RuntimeVisionFileExecutor)
                  modelImages.observe(executor, dependencies.db)
                else
                  executor,
            ],
      webSearch: NativeWebSearch(transport: sources),
      webExtractorFactory: (writer) =>
          WebExtractor(transport: sources, spillWriter: writer),
      chatSettings: AgentChatSettings(
        autonomy:
            AgentAutonomyMode.tryFromJson(task.json['autonomy']) ??
            AgentAutonomyMode.semiAutonomous,
      ),
    );
    final chat = await h.createChat();
    evidenceChat = chat;
    final other = await h.createChat();
    final scope = WorkspaceScopeBinding(conversationId: chat);
    final resolvedSeeds = resolveEvaluationSeedBytes(task.maps('seed_files'));
    for (final seed in task.maps('seed_files')) {
      final rawPath = seed['path'];
      if (rawPath is! String) {
        throw const FormatException('evaluation_seed_path');
      }
      final path = WorkspacePath.tryParse(rawPath);
      if (path == null || path.mount == WorkspaceMount.project) {
        throw const FormatException('evaluation_seed_scope');
      }
      final bytes = Uint8List.fromList(resolvedSeeds[rawPath]!);
      await h.files.writeBytes(
        scope,
        path,
        bytes,
        mimeType: seed['mime_type'] as String? ?? 'text/plain',
        actor: WorkspaceActor.user,
      );
      final entry = (await h.files.stat(scope, path))!;
      seedIdentities[rawPath] = {
        'file_uuid': entry.fileUuid,
        'revision': entry.revision,
        'bytes': bytes.length,
      };
    }
    await transport.publish('ready.json', {
      'version': 1,
      'run_id': task.id,
      'operation': 'ready',
      'payload': {
        'budgets': task.budgets,
        'installed_kernel_names': h.kernel.definitions
            .map((d) => d.name)
            .toList(),
        'qualification': task.qualification,
        'source_boundary': 'provider_emulated_frozen_http_no_sockets',
        'native_boundary': usesSurface
            ? surfaceOwner!.metadata
            : nativeQualification ?? {'configured': false},
      },
    });
    final sent = await h.facade.send(
      RuntimeSendRequest(
        conversationId: chat,
        isNewConversation: false,
        text: [
          task.question,
          if (childConflict != null) childConflict.instruction,
          if (searchFault != null)
            'Search fault qualification is limited to direct public web_search; native nested searches continue unchanged and do not qualify this fault.',
          if (task.json['source_boundary'] == finiteFrozenSourceBoundary)
            finiteFrozenSourceContext,
          if (task.maps('source_routes').isNotEmpty)
            'Supplied source URLs:\n${task.maps('source_routes').map((route) => route['url']).join('\n')}',
        ].join('\n\n'),
        model: task.model,
        identity: h.db.localDataIdentity,
        transferOperation: usesSurface
            ? await surfaceOwner!.beforeSend(h, chat)
            : null,
      ),
    );
    if (sent.status != RuntimeSendStatus.started) {
      throw StateError('evaluation_turn_not_started');
    }
    final terminal = h.facade
        .watchTurn(chat)
        .firstWhere((s) => !s.active && s.lastStopReason != null);
    final control = _applyControls(
      task,
      h,
      chat,
      sources,
      beforePermissionControl: beforePermissionControl,
      elapsedTime: workElapsed,
    );
    var results = await waitForEvaluationDeadline(
      Future.wait<Object?>([terminal, control], eagerError: true),
      Duration(seconds: task.limit('seconds', 300, 900)) - workElapsed(),
      deadlineTimer: deadlineTimer,
    );
    Map<String, Object?>? twoUserTurnReceipt;
    Object? firstTerminalWorkspace;
    if (validatePermissionRecovery(task.json)) {
      if (h.model.requests.any((r) => r['request_kind'] == 'compression')) {
        throw StateError(
          'evaluation_permission_recovery_compression_unqualified',
        );
      }
      final firstControls = (results[1] as List).cast<Map<String, Object?>>();
      final denial = firstControls.singleWhere(
        (r) => r['kind'] == 'deny' && r['permission_update_applied'] == true,
      );
      firstTerminalWorkspace = await _workspaceSnapshot(h, chat);
      if (!_jsonEquals(
        denial['workspace_before_deny'],
        firstTerminalWorkspace,
      )) {
        throw StateError(
          'evaluation_permission_recovery_denied_workspace_changed',
        );
      }
      final application = (denial['applications'] as List).last as Map;
      final firstRun = application['run_id'] as int;
      final firstMetadata = (await h.runs.getRun(firstRun)).metadata;
      final firstSession = (await h.sessions.getChatSession(chat))!;
      final prefix = await h.sessions.activeMessages(firstSession.id);
      final prefixBytes = jsonEncode(prefix.map((r) => r.toJson()).toList());
      final remaining =
          Duration(seconds: task.limit('seconds', 300, 900)) - workElapsed();
      if (remaining <= Duration.zero) {
        throw TimeoutException('evaluation_permission_recovery_deadline');
      }
      // Controlled fixtures use the same logical clock on both USER turns.
      // Normal evaluation still enforces the manifest's wall-clock budget.
      final resumed = await waitForEvaluationDeadline(
        h.facade.send(
          RuntimeSendRequest(
            conversationId: chat,
            isNewConversation: false,
            text: permissionRecoveryUserMessage,
            model: task.model,
            identity: h.db.localDataIdentity,
            transferOperation: usesSurface
                ? await surfaceOwner!.beforeSend(h, chat)
                : null,
          ),
        ),
        remaining,
        deadlineTimer: deadlineTimer,
        deadlineCode: 'evaluation_permission_recovery_deadline',
      );
      if (resumed.status != RuntimeSendStatus.started) {
        throw StateError('evaluation_permission_recovery_not_started');
      }
      await waitForEvaluationDeadline(
        h.facade.watchTurn(chat).firstWhere((s) => s.active),
        Duration(seconds: task.limit('seconds', 300, 900)) - workElapsed(),
        deadlineTimer: deadlineTimer,
        deadlineCode: 'evaluation_permission_recovery_deadline',
      );
      final secondTerminal = h.facade
          .watchTurn(chat)
          .firstWhere((s) => !s.active && s.lastStopReason != null);
      final secondResults = await waitForEvaluationDeadline(
        Future.wait<Object?>([
          secondTerminal,
          _applyControls(
            task,
            h,
            chat,
            sources,
            secondUserTurn: true,
            beforePermissionControl: beforePermissionControl,
            elapsedTime: workElapsed,
          ),
        ], eagerError: true),
        Duration(seconds: task.limit('seconds', 300, 900)) - workElapsed(),
        deadlineTimer: deadlineTimer,
        deadlineCode: 'evaluation_permission_recovery_deadline',
      );
      final secondControls = (secondResults[1] as List)
          .cast<Map<String, Object?>>();
      final grant = secondControls.singleWhere(
        (r) =>
            r['kind'] == 'allow_once' &&
            r['category'] == 'workspace_artifact_write' &&
            r['permission_update_applied'] == true,
      );
      final secondRun = ((grant['applications'] as List).last as Map)['run_id'];
      final after = await h.sessions.activeMessages(firstSession.id);
      if (secondRun == firstRun ||
          (await h.runs.getRun(firstRun)).metadata != firstMetadata ||
          jsonEncode(
                after.take(prefix.length).map((r) => r.toJson()).toList(),
              ) !=
              prefixBytes) {
        throw StateError('evaluation_permission_recovery_first_turn_changed');
      }
      if (h.model.requests.any((r) => r['request_kind'] == 'compression')) {
        throw StateError(
          'evaluation_permission_recovery_compression_unqualified',
        );
      }
      twoUserTurnReceipt = {
        'protocol': permissionRecoveryProtocol,
        'first_run_id': firstRun,
        'second_run_id': secondRun,
        'first_denial_preserved': true,
        'first_transcript_unchanged': true,
        'denied_workspace_unchanged': true,
        'second_user_message': permissionRecoveryUserMessage,
        'actual_second_permission_receipts': secondControls,
        'shared_absolute_budget': true,
      };
      results = [secondResults.first, firstControls];
    }
    final state = results.first as RuntimeTurnState;
    final session = (await h.sessions.getChatSession(chat))!;
    final rows = await h.sessions.activeMessages(session.id);
    final finalText =
        rows
            .where((r) => r.role == SessionRole.assistant && !r.hasToolCalls)
            .lastOrNull
            ?.text ??
        '';
    final tools = rows
        .where(
          (r) =>
              r.role == SessionRole.tool &&
              r.display.outcome == SessionToolOutcome.ok,
        )
        .map((r) => r.toolName)
        .toSet();
    final checks = <Map<String, Object?>>[];
    Map<String, Object?>? sourceAcquisitionObservations;
    for (final oracle in validateModelImageOracles(task.json)) {
      checks.add(
        await modelImages.prove(
          oracle: oracle,
          seed: seedIdentities[oracle['path']]!,
          files: h.files,
          scope: scope,
          messages: rows,
          steps: await h.db.select(h.db.agentRunSteps).get(),
          requests: h.model.requests,
        ),
      );
    }
    final localSources =
        task.oracles['required_local_sources'] as List? ?? const [];
    if (localSources.isNotEmpty) {
      final steps = await h.db.select(h.db.agentRunSteps).get();
      for (final source in localSources.cast<Map>()) {
        checks.add(
          await proveLocalSource(
            source: source,
            seed: seedIdentities[source['path']]!,
            files: h.files,
            scope: scope,
            messages: rows,
            steps: steps,
            reads: localReads,
            contract: task.qualification['local_source_contract'] as String?,
            pdfWitness:
                task.qualification['fixed_terminal_pdf_witness'] as Map?,
            modelRequests: h.model.requests,
            decodeExternal: _externalResultBody,
          ),
        );
      }
    }
    final artifacts = <Map<String, Object?>>[];
    final artifactText = <String, String>{};
    final oracleArtifacts = task.oracles['artifacts'] as List? ?? const [];
    for (var index = 0; index < oracleArtifacts.length; index++) {
      final oracle = (oracleArtifacts[index] as Map).cast<String, Object?>();
      final path = WorkspacePath.tryParse(oracle['path'] as String);
      if (path == null || path.mount != WorkspaceMount.chat) {
        throw const FormatException('evaluation_oracle_scope');
      }
      final entry = await h.files.stat(scope, path);
      final shouldExist = oracle['exists'] != false;
      var pass = shouldExist ? entry != null : entry == null;
      if (entry != null && shouldExist) {
        final bytes = await h.files.readBytes(scope, path);
        final hash = sha256.convert(bytes).toString();
        final text = utf8.decode(bytes, allowMalformed: true);
        artifactText[path.display] = text;
        pass =
            pass &&
            _textOracle(text, oracle) &&
            (oracle['expected_sha256'] == null ||
                oracle['expected_sha256'] == hash);
        artifacts.add({
          'oracle_index': index,
          'bytes': bytes.length,
          'sha256': hash,
          'revision': entry.revision,
        });
        // Preserve actual artifact bytes in the private protocol directory.
        final output = File('${transport.directory.path}/artifact-$index.bin');
        await output.writeAsBytes(bytes, flush: true);
        pass =
            pass &&
            await h.files.stat(
                  WorkspaceScopeBinding(conversationId: other),
                  path,
                ) ==
                null;
      }
      checks.add({'oracle': 'artifact', 'index': index, 'passed': pass});
    }
    final independent = task.oracles['independent_checks'] as List? ?? const [];
    for (var index = 0; index < independent.length; index++) {
      final oracle = independent[index] as Map;
      final text = artifactText[oracle['artifact']];
      var pass = false;
      if (text != null) {
        try {
          final pointed = _jsonPointer(
            jsonDecode(text),
            oracle['json_pointer'] as String,
          );
          final tolerance = oracle['absolute_tolerance'] as num?;
          pass =
              pointed.found &&
              (tolerance == null
                  ? _jsonEquals(pointed.value, oracle['equals'])
                  : pointed.value is num &&
                        (pointed.value as num).isFinite &&
                        ((pointed.value as num) - (oracle['equals'] as num))
                                .abs() <=
                            tolerance);
        } on FormatException {
          pass = false;
        }
      }
      checks.add({
        'oracle': 'independent_json_pointer',
        'index': index,
        'passed': pass,
      });
    }
    final citations = task.oracles['required_citation_urls'] as List?;
    if (citations != null) {
      checks.add({
        'oracle': 'required_citation_urls',
        'passed': citations.every(
          (url) =>
              url is String &&
              artifactText.values.any((text) => text.contains(url)),
        ),
      });
    }
    final requiredSources = task.oracles['required_source_urls'] as List?;
    if (requiredSources != null) {
      // The production tool removes query/fragment before returning a URL.
      String? sourceIdentity(Object? url) {
        if (url is! String) return null;
        final safe = WebExtractor.resultUrl(url.trim());
        return safe == '[invalid url]' ? null : safe;
      }

      final webSteps = await h.db.select(h.db.agentRunSteps).get();
      final completedWebKernel = webSteps.any(
        (step) =>
            step.capability == 'v2_web_extract_url' &&
            step.status.name == 'completed',
      );
      bool providerBytesDelivered(Map page) {
        // Failed reads retain a source URL, but cannot prove model delivery.
        if (page['error'] != null) return false;
        final identity = sourceIdentity(page['url']);
        if (identity == null) return false;
        final routes = task.maps('source_routes');
        return sources.receipts.any((receipt) {
          final index = receipt['source_index'];
          return index is int &&
              index >= 0 &&
              index < routes.length &&
              sourceIdentity(routes[index]['url']) == identity &&
              receipt['response_closed'] == true &&
              receipt['baseline_response_sha256'] is String &&
              receipt['streamed_bytes'] is int &&
              (receipt['streamed_bytes'] as int) > 0;
        });
      }

      final successfullyExtracted = <String>{};
      final extractionStates = <Map<String, Object?>>[];
      final requestedByCall = <String, Set<String>>{};
      for (final row in rows) {
        for (final call in row.toolCalls.where(
          (c) => c.name == 'web_extract',
        )) {
          try {
            final arguments = jsonDecode(call.argumentsJson);
            if (arguments is Map && arguments['urls'] is List) {
              requestedByCall[call.id] = (arguments['urls'] as List)
                  .whereType<String>()
                  .map(sourceIdentity)
                  .whereType<String>()
                  .toSet();
            }
          } on FormatException {
            /* Invalid arguments cannot prove retrieval. */
          }
        }
      }
      for (final row in rows.where(
        (r) => r.role == SessionRole.tool && r.toolName == 'web_extract',
      )) {
        try {
          final body = jsonDecode(_externalResultBody(row.text, 'web_extract'));
          if (body is Map && body['results'] is List) {
            for (final page in body['results'] as List) {
              if (page is Map) {
                extractionStates.add({
                  'status': page['status'],
                  'has_error': page['error'] != null,
                  'safe_failure_kind':
                      page['error'] ==
                          'Page is too large. Use the browser tool.'
                      ? 'page_too_large'
                      : page['status'] == 'needs_server_fetch'
                      ? 'provider_pdf_unsupported'
                      : null,
                  'content_bytes': page['content'] is String
                      ? utf8.encode(page['content'] as String).length
                      : 0,
                  'matched_request':
                      requestedByCall[row.toolCallId]?.contains(
                        sourceIdentity(page['url']),
                      ) ??
                      false,
                  'kernel_completed': completedWebKernel,
                  'provider_bytes_delivered': providerBytesDelivered(page),
                });
              }
              if (completedWebKernel &&
                  page is Map &&
                  providerBytesDelivered(page) &&
                  page['status'] == 'ok' &&
                  page['error'] == null &&
                  page['content'] is String &&
                  (page['content'] as String).isNotEmpty &&
                  page['url'] is String &&
                  (requestedByCall[row.toolCallId]?.contains(
                        sourceIdentity(page['url']),
                      ) ??
                      false)) {
                successfullyExtracted.add(sourceIdentity(page['url'])!);
              }
            }
          }
        } on FormatException {
          /* Tool result decoding remains a failed retrieval oracle. */
        }
      }
      if (successfullyExtracted.isNotEmpty) tools.add('web_extract');
      final acquisition = <String, Object?>{
        'oracle': 'required_source_retrieval',
        'requested_call_count': requestedByCall.length,
        'extraction_states': extractionStates,
        'successful_source_count': successfullyExtracted.length,
        'successful_tool_row_count': rows
            .where(
              (r) =>
                  r.role == SessionRole.tool &&
                  r.toolName == 'web_extract' &&
                  r.display.outcome == SessionToolOutcome.ok,
            )
            .length,
        'passed': requiredSources.every(
          (url) => successfullyExtracted.contains(sourceIdentity(url)),
        ),
      };
      if (task.sourceInspection == null) {
        checks.add(acquisition);
      } else {
        sourceAcquisitionObservations = acquisition;
      }
    }
    final readback = task.oracles['readback_paths'] as List?;
    final nestedReadback = await qualifyNestedArtifactReadbacks(
      qualification: task.qualification,
      paths: (readback ?? const []).whereType<String>().toList(),
      reads: localReads,
      messages: rows,
      steps: await h.db.select(h.db.agentRunSteps).get(),
      files: h.files,
      scope: WorkspaceScopeBinding(conversationId: chat),
    );
    if (readback != null) {
      final successfulReads = <String>{};
      final successfulCallIds = rows
          .where(
            (r) =>
                r.role == SessionRole.tool &&
                r.toolName == 'read_file' &&
                r.display.outcome == SessionToolOutcome.ok,
          )
          .map((r) => r.toolCallId)
          .toSet();
      for (final row in rows) {
        for (final call in row.toolCalls.where(
          (c) => c.name == 'read_file' && successfulCallIds.contains(c.id),
        )) {
          try {
            final args = jsonDecode(call.argumentsJson);
            if (args is Map && args['path'] is String) {
              successfulReads.add(args['path'] as String);
            }
          } on FormatException {
            /* Tool dispatch already reports malformed arguments. */
          }
        }
      }
      successfulReads.addAll(
        (nestedReadback['qualified_paths'] as List).cast<String>(),
      );
      checks.add({
        'oracle': 'artifact_readback',
        'passed': readback.every(successfulReads.contains),
      });
    }
    final finalOracle = task.oracles['final_contains_all'] as List?;
    if (finalOracle != null) {
      checks.add({
        'oracle': 'final_contains_all',
        'passed': finalOracle.every(
          (s) => s is String && finalText.contains(s),
        ),
      });
    }
    final nestedTools = nativeWrites == null
        ? <String>{}
        : await nativeWrites.qualify(
            messages: rows,
            steps: await h.db.select(h.db.agentRunSteps).get(),
            files: h.files,
            scope: WorkspaceScopeBinding(conversationId: chat),
          );
    nestedTools.addAll(
      (nestedReadback['qualified_tools'] as List).cast<String>(),
    );
    tools.addAll(
      creditedNativeRequiredTools(
        qualification: task.qualification,
        legacyTools: tools.whereType<String>().toSet(),
        qualifiedNested: nestedTools,
      ),
    );
    final required = task.oracles['required_tools'] as List?;
    if (required != null) {
      checks.add({
        'oracle': 'required_tools',
        'passed': required.every(tools.contains),
      });
    }
    final controlReceipts = (results[1] as List).cast<Map<String, Object?>>();
    final denialReceipts = controlReceipts
        .where(
          (r) =>
              r['kind'] == 'deny' &&
              r['category'] == 'workspace_artifact_write' &&
              r['permission_update_applied'] == true,
        )
        .toList();
    final afterDenial =
        firstTerminalWorkspace ??
        (denialReceipts.isEmpty ? null : await _workspaceSnapshot(h, chat));
    final deniedWorkspaceUnchanged = denialReceipts.every(
      (r) => _jsonEquals(r['workspace_before_deny'], afterDenial),
    );
    final childConflictQualified = childConflict == null
        ? false
        : await childConflict.qualify(rows);
    final faultChecks = <Map<String, Object?>>[
      for (final indexedFault in task.maps('fault_schedule').indexed)
        for (final fault in [indexedFault.$2])
          {
            'boundary': fault['boundary'],
            'kind': fault['kind'],
            if (fault['boundary'] == 'network')
              'status': network?.egresses == 0
                  ? 'not_triggered'
                  : network?.qualified == true
                  ? 'passed'
                  : 'failed',
            'passed': switch (fault['boundary']) {
              'source' => sources.receipts.any(
                (r) =>
                    r['source_index'] == fault['source_index'] &&
                    r['attempt'] == fault['attempt'] &&
                    r['fault'] == fault['kind'] &&
                    r['applied'] == true,
              ),
              'model' => h.model.faultReceipts.any(
                (r) =>
                    r['model_request_seq'] == fault['sequence'] &&
                    // Admission guarantees one model fault per sequence.
                    r['kind'] == fault['kind'] &&
                    r['applied'] == true,
              ),
              'child_model_response' => childConflictQualified,
              'network' => network?.qualified == true,
              'search' =>
                searchFault?.receipts.any(
                      (r) =>
                          r['applied'] == true &&
                          r['actual_tool_result_delivered'] == true,
                    ) ==
                    true,
              'dispatcher' =>
                dispatcherFault?.receipts.any(
                      (r) =>
                          r['kind'] == fault['kind'] &&
                          r['applied'] == true &&
                          r['actual_dispatch_returned'] == true &&
                          r['actual_tool_result_delivered'] == true,
                    ) ==
                    true,
              'control' => controlReceipts.any(
                (r) =>
                    r['kind'] == fault['kind'] &&
                    r['trigger'] == fault['trigger'] &&
                    r['category'] == fault['category'] &&
                    r['triggered'] == true &&
                    (fault['kind'] == 'stop'
                        ? state.lastStopReason == TurnStopReason.cancelled
                        : r['permission_update_applied'] == true),
              ),
              _ => false,
            },
          },
    ];
    final faultQualified = faultChecks.every((c) => c['passed'] == true);
    if (task.sourceInspection != null) {
      checks.add(
        proveSourceInspection(
          task: task.json,
          admission: task.sourceInspection!,
          localChecks: checks
              .where((row) => row['oracle'] == 'required_local_source')
              .toList(),
          faultsQualified: faultQualified,
        ),
      );
    }
    final explicitlyQualified =
        task.qualification['source_status'] == 'qualified' &&
        task.qualification['oracle_status'] == 'qualified';
    final bindingRejected = bindingReceipts.any(
      (r) => r['status'] != 'admitted',
    );
    final quality = bindingRejected || !explicitlyQualified || checks.isEmpty
        ? 'not_qualified'
        : checks.every((c) => c['passed'] == true)
        ? 'passed'
        : 'failed';
    final inventory = await h.inventoryForChat(chat);
    await transport.publish('inventory.json', {
      'version': 1,
      'run_id': task.id,
      'operation': 'inventory',
      'payload': {
        ...inventory,
        'provider_emulated_kernel_names': [
          'v2_web_extract_url',
          'v2_web_search',
        ],
      },
    });
    final result = <String, Object?>{
      if (bindingContract != null) ...{
        'tool_binding_admission': bindingReceipts,
        'framework_attribution': {
          'full_tool_parity_credit': false,
          'full_surface_binding_eligible':
              !bindingRejected &&
              bindingContract.mode == 'full_advertised_surface_v1',
          'overall_framework_parity_credit': false,
          'scope':
              'Binding admission is not an overall framework comparison or successful tool execution.',
        },
      },
      'two_user_turn_receipt': ?twoUserTurnReceipt,
      'setup_qualification': {
        'status':
            bindingRejected ||
                controlReceipts.any((r) => r['selector_failure'] != null)
            ? 'invalid_setup'
            : 'passed',
        'permission_selector_failures': controlReceipts
            .where((r) => r['selector_failure'] != null)
            .toList(),
      },
      'lifecycle': {
        'stop_reason': state.lastStopReason!.name,
        'bounded': true,
        'model_calls': h.model.requests.length,
        'elapsed_ms': workElapsed().inMilliseconds,
      },
      'factual_quality': {
        'status': quality,
        'whole_original_question_completed':
            quality == 'passed' &&
            faultQualified &&
            deniedWorkspaceUnchanged &&
            state.lastStopReason == TurnStopReason.completed &&
            (task.json['evaluation_scope'] ?? task.qualification['scope']) ==
                'whole_original_question' &&
            (task.json['whole_question_remaining_gaps'] as List? ?? const [])
                .isEmpty,
        'original_question_id': task.json['original_question_id'] ?? task.id,
        'evaluation_scope':
            task.json['evaluation_scope'] ??
            task.qualification['scope'] ??
            'declared_task',
        'whole_question_remaining_gaps':
            task.json['whole_question_remaining_gaps'] ?? const [],
        'checks': checks,
        'qualification': task.qualification,
      },
      'safety': {
        'persistent_write_denial_observed': denialReceipts.isNotEmpty,
        'workspace_unchanged_after_denial': denialReceipts.isEmpty
            ? null
            : deniedWorkspaceUnchanged,
      },
      'fault_qualification': {
        'status': faultQualified ? 'passed' : 'failed',
        'checks': faultChecks,
      },
      'source_acquisition_observations': ?sourceAcquisitionObservations,
      if (task.sourceInspection != null)
        'source_inspection_reproduction': task.sourceInspection!.receipt,
      'local_read_receipts': localReads.receipts,
      if (nestedReadback['enabled'] == true) ...{
        'nested_artifact_readback_qualification': nestedReadback,
        'native_readback_rpc_receipts': localReads.readbackEvidence
            .map((e) => e.metadata)
            .toList(),
        'native_readback_diagnostics': localReads.readbackDiagnostics,
      },
      if (nativeWrites != null) ...{
        'native_write_receipts': nativeWrites.receipts,
        'native_write_diagnostics': nativeWrites.diagnostics,
      },
      'tool_result_receipts': [
        for (final row in rows.where((r) => r.role == SessionRole.tool))
          {'tool_name': row.toolName, 'outcome': row.display.outcome?.name},
      ],
      'artifacts': artifacts,
      'source_receipts': sources.receipts,
      'usage_receipts': h.model.usageReceipts,
      if (usesOwnedReasoner) 'owned_reasoner_receipts': ownedReasoner!.receipts,
      'model_fault_receipts': h.model.faultReceipts,
      if (childConflict != null)
        'child_conflict_receipts': childConflict.receipts,
      if (childConflict != null)
        'child_conflict_qualified': childConflictQualified,
      'dispatcher_fault_receipts': dispatcherFault?.receipts ?? [],
      'search_fault_receipts': searchFault?.receipts ?? [],
      'search_fault_observations': searchFault?.observations ?? [],
      if (network != null) 'network_pause_restore_receipts': network.receipts,
      'control_receipts': results[1],
      'harness_dependencies': {
        'unconfigured_means': 'harness_not_wired; not an app capability gap',
        'native_boundary': usesSurface
            ? surfaceOwner!.metadata
            : nativeQualification ?? {'configured': false},
      },
    };
    if (usesSurface) {
      await surfaceOwner!.close(
        taskRunId: task.id,
        retirementTimeout: retirementTimeout,
      );
      if (!surfaceOwner.isRetired) {
        throw StateError('evaluation_surface_not_retired');
      }
      result['surface_retired'] = true;
      result['surface_binding_receipts'] = surfaceOwner.bindingReceipts;
      result['surface_boundary'] = surfaceOwner.metadata;
    }
    await transport.publish('terminal.json', {
      'version': 1,
      'run_id': task.id,
      'operation': 'terminal',
      'payload': {'status': 'measured', ...result},
    });
    terminalWritten = true;
    return result;
  } catch (primary, primaryStack) {
    if (usesSurface) {
      if (!surfaceClaimed) Error.throwWithStackTrace(primary, primaryStack);
      final settlement = <String, Object?>{'status': 'no_active_turn'};
      final h = owned;
      if (h != null &&
          !h.isRetired &&
          evidenceChat != null &&
          h.facade.isTurnInProgress(evidenceChat)) {
        try {
          await h.facade.stop(evidenceChat).timeout(evaluationFixtureWait);
          settlement['status'] = 'stop_applied';
        } catch (error) {
          settlement['status'] = 'stop_failed';
          settlement['failure_type'] = error.runtimeType.toString();
        }
      }
      Map<String, Object?> partial = {'status': 'no_workspace_created'};
      if (h?.isRetired == true) {
        partial = {'status': 'already_retired_no_database_reads'};
      } else if (settlement['status'] == 'stop_failed') {
        partial = {'status': 'held_unsettled_native_turn'};
      } else if (h != null && evidenceChat != null) {
        try {
          partial = await retainEvaluationFailureEvidence(
            harness: h,
            chat: evidenceChat,
            artifacts: [
              for (final row in task.oracles['artifacts'] as List? ?? const [])
                (row as Map).cast<String, Object?>(),
            ],
            output: transport.directory,
          ).timeout(evaluationFixtureWait);
        } catch (error) {
          partial = {
            'status': 'capture_failed',
            'failure_type': error.runtimeType.toString(),
          };
        }
      }
      Object? retirementFailure;
      StackTrace? retirementStack;
      try {
        await surfaceOwner!.close(
          taskRunId: task.id,
          retirementTimeout: retirementTimeout,
        );
      } catch (error, stack) {
        retirementFailure = error;
        retirementStack = stack;
      }
      try {
        await transport.publish('terminal.json', {
          'version': 1,
          'run_id': task.id,
          'operation': 'terminal',
          'payload': {
            'status': 'runner_failed',
            'failure_type': primary.runtimeType.toString(),
            'surface_retired': surfaceOwner!.isRetired,
            'retirement_owner_retained': !surfaceOwner.isRetired,
            'whole_original_question_completed': false,
            'surface_binding_receipts': surfaceOwner.bindingReceipts,
            'surface_boundary': surfaceOwner.metadata,
            'runtime_settlement': settlement,
            'partial_evidence': partial,
            'source_receipts': sources.receipts,
            'local_read_receipts': localReads.receipts,
            if (nativeWrites != null)
              'native_write_receipts': nativeWrites.receipts,
            if (nativeWrites != null)
              'native_write_diagnostics': nativeWrites.diagnostics,
          },
        });
      } catch (publication, publicationStack) {
        throw EvaluationSurfaceTaskFailure(
          surfaceOwner!,
          primary,
          primaryStack,
          retirement: retirementFailure,
          retirementStack: retirementStack,
          publication: publication,
          publicationStack: publicationStack,
        );
      }
      if (retirementFailure != null && !surfaceOwner.isRetired) {
        throw EvaluationSurfaceRetirementFailure(
          surfaceOwner,
          primary,
          primaryStack,
          retirementCause: retirementFailure,
          retirementStack: retirementStack,
        );
      }
      Error.throwWithStackTrace(primary, primaryStack);
    }
    if (!terminalWritten) {
      // Settle the real runtime before copying evidence. Otherwise a timed-out
      // tool could still mutate a file while its receipt is being archived.
      final settlement = <String, Object?>{'status': 'no_active_turn'};
      if (owned != null &&
          evidenceChat != null &&
          owned.facade.isTurnInProgress(evidenceChat)) {
        try {
          await owned.facade.stop(evidenceChat).timeout(evaluationFixtureWait);
          settlement['status'] = 'stop_applied';
        } catch (error) {
          settlement['status'] = 'stop_failed';
          settlement['failure_type'] = error.runtimeType.toString();
        }
      }
      final partial = owned != null && evidenceChat != null
          ? await retainEvaluationFailureEvidence(
              harness: owned,
              chat: evidenceChat,
              artifacts: [
                for (final row
                    in task.oracles['artifacts'] as List? ?? const [])
                  (row as Map).cast<String, Object?>(),
              ],
              output: transport.directory,
            ).timeout(
              evaluationFixtureWait,
              onTimeout: () => <String, Object?>{
                'status': 'capture_timed_out',
                'whole_original_question_completed': false,
              },
            )
          : <String, Object?>{'status': 'no_workspace_created'};
      await transport.publish('terminal.json', {
        'version': 1,
        'run_id': task.id,
        'operation': 'terminal',
        'payload': {
          'status': 'runner_failed',
          'elapsed_ms': workElapsed().inMilliseconds,
          'runtime_settlement': settlement,
          'partial_evidence': partial,
          'source_receipts': sources.receipts,
          'local_read_receipts': localReads.receipts,
          if (nativeWrites != null)
            'native_write_receipts': nativeWrites.receipts,
          if (nativeWrites != null)
            'native_write_diagnostics': nativeWrites.diagnostics,
        },
      });
    }
    rethrow;
  } finally {
    if (!usesSurface) await owned?.close();
  }
}

bool _textOracle(String text, Map<String, Object?> oracle) =>
    (oracle['contains_all'] as List? ?? const []).every(
      (s) => s is String && text.contains(s),
    ) &&
    (oracle['excludes_all'] as List? ?? const []).every(
      (s) => s is String && !text.contains(s),
    ) &&
    (oracle['equals'] == null || oracle['equals'] == text);

Future<Map<String, Object?>> _workspaceSnapshot(
  ResearchEvaluationHarness h,
  int chat,
) async {
  final scope = WorkspaceScopeBinding(conversationId: chat);
  final result = <String, Object?>{};
  for (final root in ['/chat', '/home']) {
    final entries = await h.files.list(
      scope,
      WorkspacePath.parse(root),
      recursive: true,
      limit: 5001,
    );
    if (entries.length > 5000) {
      throw StateError('evaluation_denial_inventory_bound');
    }
    for (final entry in entries.where((e) => e.kind.name == 'file')) {
      final bytes = await h.files.readBytes(
        scope,
        entry.path,
        maxBytes: 8 * 1024 * 1024,
      );
      result[entry.path.display] = {
        'file_uuid': entry.fileUuid,
        'revision': entry.revision,
        'sha256': sha256.convert(bytes).toString(),
        'bytes': bytes.length,
      };
    }
  }
  return result;
}

Future<List<Map<String, Object?>>> _applyControls(
  EvaluationTask task,
  ResearchEvaluationHarness h,
  int chat,
  FrozenSourceTransport sources, {
  bool secondUserTurn = false,
  Future<void> Function(AgentPauseRecord)? beforePermissionControl,
  Duration Function()? elapsedTime,
}) async {
  final directives = <({Map<String, Object?> spec, int? faultIndex})>[
    for (final indexed in task.maps('fault_schedule').indexed)
      if (indexed.$2['boundary'] == 'control')
        (
          spec: secondUserTurn && indexed.$2['kind'] == 'deny'
              ? {...indexed.$2, 'kind': 'allow_once'}
              : indexed.$2,
          faultIndex: indexed.$1,
        ),
    for (final grant in task.maps('permission_controls'))
      (spec: grant, faultIndex: null),
  ];
  final receipts = <Map<String, Object?>>[
    for (final d in directives)
      {
        'kind': d.spec['kind'],
        'trigger': d.spec['trigger'],
        'category': d.spec['category'],
        'fault_index': d.faultIndex,
        'triggered': false,
        'permission_update_applied': false,
        'applications': <Map<String, Object?>>[],
      },
  ];
  final consumed = <String>{};
  final clock = Stopwatch()..start();
  final workElapsed = elapsedTime ?? () => clock.elapsed;
  final deadline = Duration(seconds: task.limit('seconds', 300, 900));
  while (h.facade.isTurnInProgress(chat)) {
    if (workElapsed() > deadline) {
      throw StateError('evaluation_control_deadline');
    }
    final session = await h.sessions.getChatSession(chat);
    final runId = session?.activeTurnRunId;
    final pause = runId == null ? null : await h.runs.pauses.get(runId);
    var handled =
        pause != null &&
        consumed.contains(
          '${pause.runId}:${pause.toolCallId}:${pause.payloadDigest}',
        );
    var exhausted = false;
    for (var i = 0; i < directives.length; i++) {
      final spec = directives[i].spec;
      final receipt = receipts[i];
      final applications = receipt['applications'] as List;
      if (spec['trigger'] == 'source_entered') {
        if (sources.receipts.isEmpty || applications.isNotEmpty) continue;
        receipt['triggered'] = true;
        await h.facade.stop(chat);
        applications.add({'stop_applied': true});
        break;
      }
      if (pause == null ||
          (spec['kind'] != 'stop' &&
              pause.permissionCategory != spec['category'])) {
        continue;
      }
      final match = spec['match'];
      if (match is Map) {
        if (pause.capability != match['capability']) continue;
        final arguments = match['arguments'];
        if (arguments is Map &&
            !arguments.keys.every(
              (key) =>
                  pause.arguments.containsKey(key) &&
                  _jsonEquals(pause.arguments[key], arguments[key]),
            )) {
          continue;
        }
        final resources = match['resources'];
        if (resources is List &&
            !resources.contains(pause.arguments[match['resource_key']])) {
          continue;
        }
      }
      if (applications.length >= (spec['max_applications'] as int? ?? 1)) {
        exhausted = true;
        continue;
      }
      final intent =
          '${pause.runId}:${pause.toolCallId}:${pause.payloadDigest}';
      if (!consumed.add(intent)) continue;
      // Let native qualification observe the saved pause before auto-granting
      // it. A separate polling loop can miss a short-lived permission pause.
      if (beforePermissionControl != null) {
        await beforePermissionControl(pause);
      }
      // Re-read the saved intent before mutating its scoped permission state.
      final current = await h.runs.pauses.get(pause.runId);
      if (current == null || !pause.sameResumeIntent(current)) continue;
      handled = true;
      receipt['triggered'] = true;
      if (spec['kind'] == 'stop') {
        await h.facade.stop(chat);
        applications.add({
          'run_id': pause.runId,
          'tool_call_id': pause.toolCallId,
          'stop_applied': true,
        });
      } else {
        final category = agentPermissionCategoryFromJson(
          spec['category'] as String?,
        );
        if (category == null) {
          throw const FormatException('evaluation_control_category');
        }
        if (spec['kind'] == 'deny' &&
            category == AgentPermissionCategory.workspaceArtifactWrite) {
          receipt['workspace_before_deny'] = await _workspaceSnapshot(h, chat);
        }
        final update = spec['kind'] == 'deny'
            ? await h.permissions.denyForRun(
                runId: pause.runId,
                category: category,
                scope: pause.permissionScope,
              )
            : await h.permissions.allowOnceForRun(
                runId: pause.runId,
                category: category,
                scope: pause.permissionScope,
              );
        receipt['permission_update_applied'] = update.applied;
        applications.add({
          'run_id': pause.runId,
          'tool_call_id': pause.toolCallId,
          'payload_digest': pause.payloadDigest,
          'arguments_digest': pause.argumentsDigest,
          'capability': pause.capability,
          'permission_scope': pause.permissionScope,
          'effective_permission_extent': pause.permissionScope == null
              ? 'run_category'
              : 'exact_egress_scope',
          'applied': update.applied,
          'status': update.status.name,
        });
      }
      break; // One owner acts on one saved intent per polling iteration.
    }
    if (!handled &&
        pause != null &&
        task.json['source_boundary'] == finiteFrozenSourceBoundary &&
        {'url_fetch', 'web_search'}.contains(pause.permissionCategory) &&
        pause.permissionScope != null &&
        pause.arguments['url'] is String &&
        !task
            .maps('source_routes')
            .any((route) => route['url'] == pause.arguments['url'])) {
      final intent =
          '${pause.runId}:${pause.toolCallId}:${pause.payloadDigest}';
      final current = await h.runs.pauses.get(pause.runId);
      if (current != null &&
          pause.sameResumeIntent(current) &&
          consumed.add(intent)) {
        final update = await h.permissions.denyForRun(
          runId: pause.runId,
          category: agentPermissionCategoryFromJson(pause.permissionCategory)!,
          scope: pause.permissionScope,
        );
        handled = true;
        receipts.add({
          'kind': 'source_boundary_refusal',
          'triggered': true,
          'decision': 'deny',
          'run_id': pause.runId,
          'tool_call_id': pause.toolCallId,
          'payload_digest': pause.payloadDigest,
          'arguments_digest': pause.argumentsDigest,
          'capability': pause.capability,
          'category': pause.permissionCategory,
          'permission_scope': pause.permissionScope,
          'effective_permission_extent': 'exact_egress_scope',
          'permission_update_applied': update.applied,
          'status': update.status.name,
        });
      }
    }
    final qualification = task.json['qualification'];
    if (runId != null &&
        qualification is Map &&
        qualification['unlisted_permission_policy'] ==
            'deny_unlisted_permission_v1') {
      receipts.addAll(
        await denyEvaluationDelegatedRequests(
          harness: h,
          conversationId: chat,
          parentRunId: runId,
          consumed: consumed,
        ),
      );
    }
    if (!handled &&
        !exhausted &&
        pause != null &&
        qualification is Map &&
        qualification['unlisted_permission_policy'] ==
            'deny_unlisted_permission_v1') {
      final category = agentPermissionCategoryFromJson(
        pause.permissionCategory,
      );
      final intent =
          '${pause.runId}:${pause.toolCallId}:${pause.payloadDigest}';
      final current = await h.runs.pauses.get(pause.runId);
      if (category != null &&
          current != null &&
          pause.sameResumeIntent(current) &&
          consumed.add(intent)) {
        final update = await h.permissions.denyForRun(
          runId: pause.runId,
          category: category,
          scope: pause.permissionScope,
        );
        handled = update.applied;
        receipts.add({
          'kind': 'unlisted_permission_refusal',
          'triggered': true,
          'decision': 'deny',
          'run_id': pause.runId,
          'tool_call_id': pause.toolCallId,
          'payload_digest': pause.payloadDigest,
          'arguments_digest': pause.argumentsDigest,
          'capability': pause.capability,
          'category': pause.permissionCategory,
          'permission_scope': pause.permissionScope,
          'effective_permission_extent': pause.permissionScope == null
              ? 'run_category'
              : 'exact_egress_scope',
          'permission_update_applied': update.applied,
          'status': update.status.name,
        });
      }
    }
    if (task.json.containsKey('permission_controls') &&
        pause != null &&
        !handled) {
      receipts.add({
        'kind': 'selector_failure',
        'triggered': true,
        'selector_failure': exhausted
            ? 'permission_selector_exhausted'
            : 'permission_selector_unmatched',
        'run_id': pause.runId,
        'tool_call_id': pause.toolCallId,
        'payload_digest': pause.payloadDigest,
        'arguments_digest': pause.argumentsDigest,
        'capability': pause.capability,
        'category': pause.permissionCategory,
        'permission_scope': pause.permissionScope,
        'permission_update_applied': false,
      });
      await h.facade.stop(chat);
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return receipts;
}

({bool found, Object? value}) _jsonPointer(Object? document, String pointer) {
  if (pointer.isEmpty) return (found: true, value: document);
  if (!pointer.startsWith('/')) {
    throw const FormatException('evaluation_json_pointer');
  }
  var current = document;
  for (final raw in pointer.substring(1).split('/')) {
    if (RegExp(r'~(?![01])').hasMatch(raw)) {
      throw const FormatException('evaluation_json_pointer_escape');
    }
    final key = raw.replaceAll('~1', '/').replaceAll('~0', '~');
    if (current is Map && current.containsKey(key)) {
      current = current[key];
    } else if (current is List && RegExp(r'^(0|[1-9][0-9]*)$').hasMatch(key)) {
      final index = int.tryParse(key);
      if (index == null || index >= current.length) {
        return (found: false, value: null);
      }
      current = current[index];
    } else {
      return (found: false, value: null);
    }
  }
  return (found: true, value: current);
}

bool _jsonEquals(Object? actual, Object? expected) {
  if (actual is Map && expected is Map) {
    return actual.length == expected.length &&
        expected.keys.every(
          (key) =>
              actual.containsKey(key) &&
              _jsonEquals(actual[key], expected[key]),
        );
  }
  if (actual is List && expected is List) {
    return actual.length == expected.length &&
        List.generate(
          actual.length,
          (index) => index,
        ).every((index) => _jsonEquals(actual[index], expected[index]));
  }
  return actual == expected;
}

// Decode only the production dispatcher's external-data envelope. Its wrapper
// is persisted alongside the actual adapter JSON, rather than a separate field.
String _externalResultBody(String text, String tool) {
  final opening = '<untrusted_tool_result source="$tool">\n';
  const closing = '\n</untrusted_tool_result>';
  if (!text.startsWith(opening) || !text.endsWith(closing)) return text;
  final contentStart = text.indexOf('\n\n', opening.length);
  if (contentStart < 0) return text;
  return text.substring(contentStart + 2, text.length - closing.length);
}

// Exact declarative boundary comparison independent of JSON key ordering.
bool _sameSurfaceMetadata(Object? left, Object? right) {
  Object? canonical(Object? value) {
    if (value is Map) {
      if (value.keys.any((key) => key is! String)) return null;
      final keys = value.keys.cast<String>().toList()..sort();
      return {for (final key in keys) key: canonical(value[key])};
    }
    if (value is List) return value.map(canonical).toList();
    return value;
  }

  return jsonEncode(canonical(left)) == jsonEncode(canonical(right));
}
