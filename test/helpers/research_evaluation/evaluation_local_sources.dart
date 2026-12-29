// SPDX-License-Identifier: MIT
import 'evaluation_invocation_observer.dart';
import 'evaluation_pdf_source_witness.dart';
import 'evaluation_seed_aliases.dart';
// Transparent observations of real production reads; no tool result is replaced.
import 'dart:convert';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';

import 'package:crypto/crypto.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';

const nativeSourceProcessingContract = 'stable_native_source_processing_v1';
const nativeSourceUnionContract = 'stable_native_source_union_v1';

String _readbackDigest(Object? value) => sha256
    .convert(utf8.encode(jsonEncode(_readbackCanonical(value))))
    .toString();
Object? _readbackCanonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _readbackCanonical(value[key])};
  }
  if (value is List) return value.map(_readbackCanonical).toList();
  return value;
}

/// Evidence can only be constructed by successful native observer boundaries.
final class EvaluationNativeReadbackEvidence {
  EvaluationNativeReadbackEvidence._(Map<String, Object?> value)
    : _serialized = jsonEncode(value);
  final String _serialized;
  Map<String, Object?> get metadata =>
      (jsonDecode(_serialized) as Map).cast<String, Object?>();
}

/// Derived evidence of one immutable stored revision of a text file.
final class _RevisionView {
  _RevisionView(this.sha256, this.byteLength, this.lines);
  final String sha256;
  final int byteLength;
  final List<String> lines;
}

class EvaluationLocalReads {
  final receipts = <Map<String, Object?>>[];
  final _trustedReads = <Map<String, Object?>>[];

  /// Observer work runs inside the product's code-cell work deadline, because
  /// every RPC read waits for it. Q07 reads 44 slices of one 3.8 MB view;
  /// re-reading, decoding, splitting and hashing it per slice added more
  /// harness time per read than the product read itself and could expire the
  /// product's 30 s cell deadline under load. A view is keyed by the stored
  /// file identity and revision, and cached only after the read proved that
  /// identity stable, so a later read of the same revision sees the same bytes.
  final _revisionViews = <String, _RevisionView>{};

  /// Stored-byte loads made by the observer itself; cost tests read it.
  int revisionViewLoads = 0;
  final _readbackEvidence = <EvaluationNativeReadbackEvidence>[];
  final readbackDiagnostics = <Map<String, Object?>>[];
  List<EvaluationNativeReadbackEvidence> get readbackEvidence =>
      List.unmodifiable(_readbackEvidence);

  void _recordRead(
    Map<String, Object?> receipt,
    String kernelName,
    int? parentStepId,
  ) {
    receipts.add(receipt);
    try {
      _trustedReads.add(
        (jsonDecode(
                  jsonEncode({
                    ...receipt,
                    'kernel_name': kernelName,
                    'parent_step_id': parentStepId,
                  }),
                )
                as Map)
            .cast<String, Object?>(),
      );
    } catch (error) {
      readbackDiagnostics.add({
        'proof': 'kernel_read_unavailable',
        'failure_type': error.runtimeType.toString(),
      });
    }
  }

  AgentCodeRpcSandbox observeSandbox(
    AgentCodeRpcSandbox sandbox,
    int runId,
    String callId,
    String code,
  ) => _ReadbackSandbox(
    sandbox,
    this,
    runId,
    callId,
    sha256.convert(utf8.encode(code)).toString(),
  );

  void _recordRpc(
    int runId,
    String callId,
    String codeSha,
    String tool,
    Map<String, Object?> arguments,
    Map<String, Object?> body,
  ) {
    if (tool != 'read_file') return;
    try {
      final content = body['content'];
      if (content is! String ||
          body['error'] != null ||
          body['encoding'] == 'base64') {
        return;
      }
      // Runs before the RPC reply, inside the cell's work deadline: digest the
      // returned slice once rather than once per earlier read.
      final argumentsDigest = _readbackDigest(arguments);
      final encodedContent = utf8.encode(content);
      final contentDigest = sha256.convert(encodedContent).toString();
      final matches = _trustedReads
          .where(
            (r) =>
                r['run_id'] == runId &&
                r['parent_call_id'] == callId &&
                r['parent_code_sha256'] == codeSha &&
                r['kernel_name'] == 'v2_read_file' &&
                _readbackDigest(r['arguments']) == argumentsDigest &&
                r['path'] == body['path'] &&
                r['revision'] == body['revision'] &&
                r['slice_sha256'] == contentDigest &&
                r['slice_bytes'] == encodedContent.length,
          )
          .toList();
      if (matches.isEmpty) {
        readbackDiagnostics.add({
          'proof': 'rpc_read_unmatched',
          'run_id': runId,
          'parent_call_id': callId,
        });
        return;
      }
      _readbackEvidence.add(
        EvaluationNativeReadbackEvidence._({
          ...matches.last,
          'rpc_result_sha256': sha256
              .convert(utf8.encode(jsonEncode(body)))
              .toString(),
          'rpc_arguments_sha256': _readbackDigest(arguments),
          'returned_truncated': body['truncated'] == true,
          'returned_truncated_by': body['truncated_by'],
          'returned_total_lines': body['total_lines'],
          'native_rpc_body_observed': true,
          'source_slice_delivered_to_main': false,
        }),
      );
    } catch (error) {
      readbackDiagnostics.add({
        'proof': 'rpc_read_unavailable',
        'run_id': runId,
        'parent_call_id': callId,
        'failure_type': error.runtimeType.toString(),
      });
    }
  }

  final _parents = <int, List<String>>{};
  final _codes = <String, String>{};

  Future<T> withinCode<T>(
    int runId,
    String callId,
    Future<T> Function() run, {
    String? code,
  }) async {
    final parents = _parents.putIfAbsent(runId, () => []);
    parents.add(callId);
    if (code != null) {
      _codes['$runId:$callId'] = sha256.convert(utf8.encode(code)).toString();
    }
    try {
      return await run();
    } finally {
      parents.remove(callId);
      _codes.remove('$runId:$callId');
      if (parents.isEmpty) _parents.remove(runId);
    }
  }

  AgentCapabilityExecutor observe(
    AgentCapabilityExecutor delegate,
    WorkspaceFileStore files,
    RuntimeRunContextRegistry contexts,
    AppDatabase db,
  ) => _ObservedRead(delegate, files, contexts, this, db);
}

class _ObservedRead implements AgentCapabilityExecutor {
  _ObservedRead(
    this.delegate,
    this.files,
    this.contexts,
    this.observations,
    this.db,
  );
  final AppDatabase db;
  final AgentCapabilityExecutor delegate;
  final WorkspaceFileStore files;
  final RuntimeRunContextRegistry contexts;
  final EvaluationLocalReads observations;
  @override
  AgentCapabilityDefinition get definition => delegate.definition;

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final raw = call.arguments['path'];
    final path = raw is String ? WorkspacePath.tryParse(raw) : null;
    final turn = contexts.lookup(call.run.id);
    final before = path == null || turn == null
        ? null
        : await files.stat(turn.workspace, path);
    final invocation = evaluationInvocationFor(call);
    final stepId = invocation?.stepId;
    final parentStepId = invocation?.parentStepId;
    final started = DateTime.now();
    final result = await delegate.execute(call);
    if (result.hasError || path == null || turn == null || before == null) {
      return result;
    }
    final encoded = result.data['content_base64'];
    final content = result.data['content'];
    final binary = encoded is String && result.data['encoding'] == 'base64';
    if (!binary && content is! String) return result;
    final offset = call.arguments['offset'] as int? ?? 1;
    final limit = call.arguments['limit'] as int? ?? 2000;
    final String digest;
    final int byteLength;
    String? expected;
    WorkspaceEntry? after;
    if (binary) {
      final bytes = base64Decode(encoded);
      digest = sha256.convert(bytes).toString();
      byteLength = bytes.length;
      after = await files.stat(turn.workspace, path);
    } else {
      final key = result.data['revision'] == before.revision
          ? '${before.fileUuid}@${before.revision}'
          : null;
      var view = key == null ? null : observations._revisionViews[key];
      if (view == null) {
        final bytes = await files.readBytes(
          turn.workspace,
          path,
          maxBytes: 8 * 1024 * 1024,
        );
        observations.revisionViewLoads++;
        try {
          view = _RevisionView(
            sha256.convert(bytes).toString(),
            bytes.length,
            utf8.decode(bytes).split('\n'),
          );
        } on FormatException {
          return result; // A binary/extracted document cannot prove a raw-text slice.
        }
        after = await files.stat(turn.workspace, path);
        if (key != null &&
            after?.fileUuid == before.fileUuid &&
            after?.revision == before.revision) {
          observations._revisionViews[key] = view;
        }
      } else {
        after = await files.stat(turn.workspace, path);
      }
      digest = view.sha256;
      byteLength = view.byteLength;
      expected = view.lines
          .skip(offset - 1)
          .take(limit)
          .indexed
          .map((line) => '${offset + line.$1}|${line.$2}')
          .join('\n');
    }
    final parents = observations._parents[call.run.id];
    observations._recordRead(
      {
        'run_id': call.run.id,
        'step_id': stepId,
        'parent_call_id': parents?.length == 1 ? parents!.single : null,
        'parent_code_sha256': parents?.length == 1
            ? observations._codes['${call.run.id}:${parents!.single}']
            : null,
        'arguments': Map<String, dynamic>.from(call.arguments),
        'path': result.data['path'],
        'sha256': digest,
        'bytes': byteLength,
        'encoding': binary ? 'base64' : 'text',
        if (!binary) ...{
          'offset': offset,
          'limit': limit,
          'slice_sha256': sha256
              .convert(utf8.encode(content as String))
              .toString(),
          'slice_bytes': utf8.encode(content).length,
          'slice_matches_seed':
              content.isNotEmpty &&
              (content == expected ||
                  (result.data['truncated_by'] == 'bytes' &&
                      expected!.startsWith(content))),
        },
        'file_uuid': before.fileUuid,
        'revision': result.data['revision'],
        'identity_stable':
            after?.fileUuid == before.fileUuid &&
            after?.revision == before.revision &&
            result.data['revision'] == before.revision,
        'started_at_ms': started.millisecondsSinceEpoch,
        'finished_at_ms': DateTime.now().millisecondsSinceEpoch,
      },
      definition.name,
      parentStepId,
    );
    return result;
  }
}

/// Transparent RPC observer: handler returns and sandbox ownership stay native.
class _ReadbackSandbox implements AgentCodeRpcSandbox {
  _ReadbackSandbox(
    this.delegate,
    this.reads,
    this.runId,
    this.callId,
    this.codeSha,
  );
  final AgentCodeRpcSandbox delegate;
  final EvaluationLocalReads reads;
  final int runId;
  final String callId, codeSha;
  @override
  Future<CodeRunResult> run(CodeRunRequest request) => delegate.run(request);
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) => delegate.runWithRpc(request, (tool, arguments) async {
    final body = await handler(tool, arguments);
    reads._recordRpc(runId, callId, codeSha, tool, arguments, body);
    return body;
  }, clockPaused: clockPaused);
}

/// Admission validates exact declared binary seed bytes before any model call.
///
/// [resolveSeeds] exists so a test can count resolutions; callers keep the
/// default.
void validateLocalSourceOracles(
  Map<String, Object?> task, {
  Map<String, List<int>> Function(List<Map> seeds) resolveSeeds =
      resolveEvaluationSeedBytes,
}) {
  final oracles = task['oracles'] as Map? ?? const {};
  final rows = oracles['required_local_sources'];
  if (rows == null) return;
  if (rows is! List || rows.length > 128) {
    throw const FormatException('evaluation_local_sources_shape');
  }
  final seeds = task['seed_files'] as List? ?? const [];
  // Every row reads the same immutable seed list, so its bytes, digests and
  // line counts are computed at most once. Re-resolving per row decoded and
  // copied every seed again: Q07 (51 rows, 11.6 MB of seeds) spent ~30 s of
  // pure-Dart CPU per validation, twice per run, which pushed the native
  // admission test past its deadline on loaded coverage shards. Resolution
  // stays lazy so the first row that needs bytes fails exactly as before.
  Map<String, List<int>>? resolved;
  final digests = <String, String>{};
  final lineCounts = <String, int>{};
  for (final row in rows) {
    if (row is! Map ||
        row.keys.any(
          (k) => !{
            'path',
            'sha256',
            'required_tool',
            'source_url',
            'encoding',
            'offset',
            'limit',
          }.contains(k),
        ) ||
        row['path'] is! String ||
        row['sha256'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(row['sha256'] as String) ||
        !{
          'pdf_read',
          'execute_code',
          'read_file',
        }.contains(row['required_tool'])) {
      throw const FormatException('evaluation_local_source_oracle');
    }
    if (row['encoding'] != null &&
        row['encoding'] != 'text' &&
        row['encoding'] != 'base64') {
      throw const FormatException('evaluation_local_source_encoding');
    }
    if (row['encoding'] == 'text' || row['required_tool'] == 'read_file') {
      if (row['offset'] is! int ||
          row['limit'] is! int ||
          (row['offset'] as int) < 1 ||
          (row['limit'] as int) < 1 ||
          (row['limit'] as int) > 2000 ||
          row['required_tool'] == 'pdf_read') {
        throw const FormatException('evaluation_local_source_slice');
      }
    }
    final path = WorkspacePath.tryParse(row['path'] as String);
    final seed = seeds
        .whereType<Map>()
        .where((s) => s['path'] == path?.display)
        .firstOrNull;
    if (path == null || seed == null) {
      throw const FormatException('evaluation_local_source_seed_missing');
    }
    final origin = row['source_url'];
    if (row.containsKey('source_url')) {
      final matches = (task['source_routes'] as List? ?? const [])
          .whereType<Map>()
          .where(
            (route) =>
                route['url'] == origin && route['seed_path'] == row['path'],
          )
          .toList();
      final captures = (task['source_receipts'] as List? ?? const [])
          .whereType<Map>()
          .where((receipt) => receipt['url'] == origin)
          .toList();
      final citations = oracles['required_citation_urls'] as List? ?? const [];
      if (origin is! String ||
          Uri.tryParse(origin)?.scheme != 'https' ||
          matches.length != 1 ||
          matches.single['sha256'] != row['sha256'] ||
          captures.length != 1 ||
          captures.single['sha256'] != row['sha256'] ||
          !citations.contains(origin)) {
        throw const FormatException('evaluation_local_source_origin_binding');
      }
    }
    final key = row['path'] as String;
    resolved ??= resolveSeeds(seeds.whereType<Map>().toList());
    final bytes = resolved[key]!;
    if (bytes.length > 8 * 1024 * 1024 ||
        (digests[key] ??= sha256.convert(bytes).toString()) != row['sha256']) {
      throw const FormatException('evaluation_local_source_seed_hash');
    }
    if ({
      nativeSourceProcessingContract,
      nativeSourceUnionContract,
    }.contains((task['qualification'] as Map?)?['local_source_contract'])) {
      final rawMime = seed['mime_type'] ?? 'text/plain';
      final mime = rawMime is String
          ? rawMime.split(';').first.trim().toLowerCase()
          : '';
      if (!{'read_file', 'execute_code'}.contains(row['required_tool']) ||
          (row['encoding'] != 'text' &&
              !(row['required_tool'] == 'read_file' &&
                  !row.containsKey('encoding'))) ||
          row['offset'] is! int ||
          row['limit'] is! int ||
          (row['offset'] as int) < 1 ||
          (row['limit'] as int) < 1 ||
          (row['limit'] as int) > 2000 ||
          !(mime.startsWith('text/') ||
              {
                'application/json',
                'application/xml',
                'application/xhtml+xml',
                'application/javascript',
                'application/csv',
                'application/sql',
              }.contains(mime))) {
        throw const FormatException('evaluation_native_text_processing_range');
      }
      final lineCount = lineCounts[key] ??= _seedLineCount(bytes);
      if ((row['offset'] as int) - 1 + (row['limit'] as int) > lineCount) {
        throw const FormatException(
          'evaluation_native_text_processing_missing_lines',
        );
      }
    }
  }
}

int _seedLineCount(List<int> bytes) {
  try {
    return const LineSplitter().convert(utf8.decode(bytes)).length;
  } on FormatException {
    throw const FormatException('evaluation_native_text_processing_utf8');
  }
}

Future<Map<String, Object?>> proveLocalSource({
  required Map source,
  required Map seed,
  required WorkspaceFileStore files,
  required WorkspaceScopeBinding scope,
  required List<SessionMessage> messages,
  required List<AgentRunStep> steps,
  required EvaluationLocalReads reads,
  required String Function(String, String) decodeExternal,
  String? contract,
  Map? pdfWitness,
  List<Map<String, Object?>> modelRequests = const [],
}) async {
  if (contract != null) {
    if (contract == fixedTerminalPdfWitnessContract) {
      if (pdfWitness == null) {
        throw const FormatException('evaluation_pdf_witness_contract');
      }
      return proveFixedTerminalPdfSource(
        source: source,
        seed: seed,
        files: files,
        scope: scope,
        messages: messages,
        requests: modelRequests,
        decodeExternal: decodeExternal,
        contract: pdfWitness.cast<String, Object?>(),
      );
    }
    if (!{
      nativeSourceProcessingContract,
      nativeSourceUnionContract,
    }.contains(contract)) {
      throw const FormatException('evaluation_local_source_contract');
    }
    return _proveNativeProcessing(
      union: contract == nativeSourceUnionContract,
      source: source,
      seed: seed,
      files: files,
      scope: scope,
      messages: messages,
      steps: steps,
      reads: reads,
      decodeExternal: decodeExternal,
    );
  }
  final path = WorkspacePath.parse(source['path'] as String);
  final entry = await files.stat(scope, path);
  final bytes = entry == null
      ? null
      : await files.readBytes(scope, path, maxBytes: 8 * 1024 * 1024);
  final unchanged =
      entry?.fileUuid == seed['file_uuid'] &&
      entry?.revision == seed['revision'] &&
      bytes != null &&
      sha256.convert(bytes).toString() == source['sha256'];
  final calls = <String, String>{};
  for (final message in messages) {
    for (final call in message.toolCalls) {
      try {
        final args = jsonDecode(call.argumentsJson);
        if (args is Map && args['path'] == path.display) {
          calls[call.id] = call.name;
        }
      } on FormatException {
        /* Malformed calls cannot prove a source read. */
      }
    }
  }
  var observed = false;
  if (source['required_tool'] == 'pdf_read') {
    for (final row in messages.where(
      (r) =>
          r.role == SessionRole.tool &&
          r.toolName == 'pdf_read' &&
          r.display.outcome == SessionToolOutcome.ok,
    )) {
      if (calls[row.toolCallId] != 'pdf_read') continue;
      try {
        final data = jsonDecode(decodeExternal(row.text, 'pdf_read'));
        final identity = data is Map ? data['source'] : null;
        if (data is Map &&
            data['path'] == path.display &&
            identity is Map &&
            identity['sha256'] == source['sha256'] &&
            identity['file_uuid'] == seed['file_uuid'] &&
            identity['revision'] == seed['revision']) {
          observed = true;
        }
      } on FormatException {
        /* An undecodable result is a failed read oracle. */
      }
    }
  } else {
    final successfulParents = messages
        .where(
          (r) =>
              r.role == SessionRole.tool &&
              r.toolName == 'execute_code' &&
              r.display.outcome == SessionToolOutcome.ok,
        )
        .map((r) => r.toolCallId)
        .toSet();
    final actualParents = messages
        .expand((m) => m.toolCalls)
        .where((c) => c.name == 'execute_code')
        .map((c) => c.id)
        .toSet();
    for (final read in reads.receipts) {
      final text =
          source['encoding'] == 'text' ||
          source['required_tool'] == 'read_file';
      final direct = source['required_tool'] == 'read_file';
      final directRead = messages.any(
        (m) =>
            m.role == SessionRole.tool &&
            m.toolName == 'read_file' &&
            m.display.outcome == SessionToolOutcome.ok &&
            calls[m.toolCallId] == 'read_file',
      );
      final child = steps.any(
        (s) =>
            s.id == read['step_id'] &&
            s.runId == read['run_id'] &&
            s.capability == 'v2_read_file' &&
            s.status == AgentRunStepStatus.completed,
      );
      if (child &&
          (direct
              ? directRead && read['parent_call_id'] == null
              : successfulParents.contains(read['parent_call_id']) &&
                    actualParents.contains(read['parent_call_id'])) &&
          (text
              ? read['encoding'] == 'text' &&
                    read['offset'] == source['offset'] &&
                    read['limit'] == source['limit'] &&
                    read['slice_matches_seed'] == true
              : read['encoding'] == 'base64') &&
          read['path'] == path.display &&
          read['sha256'] == source['sha256'] &&
          read['bytes'] == seed['bytes'] &&
          read['identity_stable'] == true &&
          read['file_uuid'] == seed['file_uuid'] &&
          read['revision'] == seed['revision']) {
        observed = true;
      }
    }
  }
  return {
    'oracle': 'required_local_source',
    'path': path.display,
    'required_tool': source['required_tool'],
    'passed': unchanged && observed,
    'seed_identity_unchanged': unchanged,
    'observed_successful_read': observed,
  };
}

Future<Map<String, Object?>> _proveNativeProcessing({
  bool union = false,
  required Map source,
  required Map seed,
  required WorkspaceFileStore files,
  required WorkspaceScopeBinding scope,
  required List<SessionMessage> messages,
  required List<AgentRunStep> steps,
  required EvaluationLocalReads reads,
  required String Function(String, String) decodeExternal,
}) async {
  final path = WorkspacePath.parse(source['path'] as String);
  final entry = await files.stat(scope, path);
  final bytes = entry == null
      ? null
      : await files.readBytes(scope, path, maxBytes: 8 * 1024 * 1024);
  final unchanged =
      entry?.fileUuid == seed['file_uuid'] &&
      entry?.revision == seed['revision'] &&
      bytes != null &&
      bytes.length == seed['bytes'] &&
      sha256.convert(bytes).toString() == source['sha256'];
  final lines = bytes == null ? <String>[] : utf8.decode(bytes).split('\n');
  final start = source['offset'], length = source['limit'];
  final rangeValid =
      start is int &&
      length is int &&
      start >= 1 &&
      length >= 1 &&
      length <= 2000 &&
      start - 1 + length <= lines.length &&
      (source['encoding'] == 'text' || source['required_tool'] == 'read_file');
  final calls = <String, Map>{};
  final duplicates = <String>{};
  final seenCalls = <String>{};
  for (final message in messages) {
    for (final call in message.toolCalls) {
      if (!seenCalls.add(call.id)) duplicates.add(call.id);
      try {
        final args = jsonDecode(call.argumentsJson);
        if (args is Map && {'read_file', 'execute_code'}.contains(call.name)) {
          calls[call.id] = {'name': call.name, 'arguments': args};
        }
      } on FormatException {
        /* Invalid native arguments cannot bind an observation. */
      }
    }
  }
  final successful = <String, Map>{};
  final seenResults = <String>{};
  for (final row in messages.where((m) => m.role == SessionRole.tool)) {
    final id = row.toolCallId;
    if (id == null || !calls.containsKey(id) || duplicates.contains(id)) {
      continue;
    }
    if (!seenResults.add(id)) {
      duplicates.add(id);
      continue;
    }
    final name = calls[id]!['name'] as String;
    if (row.toolName != name || row.display.outcome != SessionToolOutcome.ok) {
      continue;
    }
    try {
      final body = jsonDecode(decodeExternal(row.text, name));
      if (body is Map && body['error'] == null && body['is_error'] != true) {
        successful[id] = body;
      }
    } on FormatException {
      /* Undecodable native output fails qualification. */
    }
  }
  final observations = <Map<String, Object?>>[];
  if (rangeValid && unchanged) {
    for (final read in reads.receipts) {
      final offset = read['offset'], limit = read['limit'];
      if (offset is! int ||
          limit is! int ||
          offset < 1 ||
          limit < 1 ||
          limit > 2000 ||
          (!union && offset > start) ||
          read['encoding'] != 'text' ||
          read['identity_stable'] != true ||
          read['path'] != path.display ||
          read['file_uuid'] != seed['file_uuid'] ||
          read['revision'] != seed['revision'] ||
          read['sha256'] != source['sha256'] ||
          read['bytes'] != seed['bytes']) {
        continue;
      }
      final selected = lines.skip(offset - 1).take(limit).toList();
      if (!union && offset - 1 + selected.length < start - 1 + length) {
        continue;
      }
      final numbered = selected.indexed
          .map((line) => '${offset + line.$1}|${line.$2}')
          .join('\n');
      final sliceSha = sha256.convert(utf8.encode(numbered)).toString();
      if (read['slice_sha256'] != sliceSha ||
          read['slice_bytes'] != utf8.encode(numbered).length) {
        continue;
      }
      final child = steps
          .where(
            (s) =>
                s.id == read['step_id'] &&
                s.runId == read['run_id'] &&
                s.capability == 'v2_read_file' &&
                s.status == AgentRunStepStatus.completed,
          )
          .toList();
      if (child.length != 1) {
        continue;
      }
      final parent = read['parent_call_id'];
      for (final id in calls.keys.where(
        (id) => !duplicates.contains(id) && successful.containsKey(id),
      )) {
        final call = calls[id]!, body = successful[id]!;
        final args = call['arguments'] as Map;
        final direct = parent == null;
        var creditedLength = selected.length;
        var creditedSha = sliceSha;
        if (direct && union) {
          final content = body['content'];
          if (content is! String || content.isEmpty) continue;
          creditedLength = content.split('\n').length;
          if (creditedLength > selected.length) continue;
          final delivered = selected
              .take(creditedLength)
              .indexed
              .map((line) => '${offset + line.$1}|${line.$2}')
              .join('\n');
          if (content != delivered) continue;
          creditedSha = sha256.convert(utf8.encode(delivered)).toString();
        }
        if (direct) {
          if (call['name'] != 'read_file' ||
              args['path'] != path.display ||
              (args['offset'] ?? 1) != offset ||
              (args['limit'] ?? 2000) != limit ||
              (!union && body['content'] != numbered) ||
              body['path'] != path.display ||
              body['revision'] != seed['revision']) {
            continue;
          }
        } else {
          if (id != parent ||
              call['name'] != 'execute_code' ||
              args['code'] is! String ||
              read['parent_code_sha256'] !=
                  sha256
                      .convert(utf8.encode(args['code'] as String))
                      .toString()) {
            continue;
          }
        }
        observations.add({
          'call_id': id,
          'native_tool': call['name'],
          'step_id': read['step_id'],
          'offset': offset,
          'limit': limit,
          'returned_slice_sha256': creditedSha,
          if (union) 'raw_observed_slice_sha256': sliceSha,
          if (union) 'actual_end_exclusive': offset + creditedLength,
          'stdout_truncated': body['stdout_truncated'] == true,
          'source_slice_delivered_to_main': !union && direct,
          if (union) 'source_slice_available_in_native_tool_body': direct,
          if (union) 'native_tool_body_observed': direct,
          if (union) 'main_model_request_delivery_qualified': false,
        });
      }
    }
  }
  final covered = <List<int>>[];
  if (union && rangeValid) {
    final intervals =
        observations
            .map(
              (row) => [
                (row['offset'] as int).clamp(start, start + length),
                (row['actual_end_exclusive'] as int).clamp(
                  start,
                  start + length,
                ),
              ],
            )
            .toList()
          ..sort((a, b) => a[0].compareTo(b[0]));
    for (final interval in intervals) {
      if (interval[0] >= interval[1]) continue;
      if (covered.isNotEmpty && interval[0] <= covered.last[1]) {
        if (interval[1] > covered.last[1]) covered.last[1] = interval[1];
      } else {
        covered.add(interval);
      }
    }
  }
  final gaps = <List<int>>[];
  if (union && rangeValid) {
    var cursor = start;
    for (final interval in covered) {
      if (cursor < interval[0]) gaps.add([cursor, interval[0]]);
      cursor = interval[1];
    }
    if (cursor < start + length) gaps.add([cursor, start + length]);
  }
  return {
    'oracle': 'required_local_source',
    'path': path.display,
    'required_tool': source['required_tool'],
    'passed':
        unchanged &&
        (union
            ? covered.length == 1 &&
                  covered.first[0] == start &&
                  covered.first[1] == start + length
            : observations.isNotEmpty),
    'seed_identity_unchanged': unchanged,
    'observed_successful_read': observations.isNotEmpty,
    'contract': union
        ? nativeSourceUnionContract
        : nativeSourceProcessingContract,
    if (union) 'covered_intervals': covered,
    if (union) 'uncovered_intervals': gaps,
    'observations': observations,
    'whole_file_content_delivered': false,
    'nested_source_body_delivered_to_main': false,
  };
}
