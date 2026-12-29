// SPDX-License-Identifier: MIT
// Evaluator preprocessing only; never HTTP acquisition or native parser credit.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'evaluation_seed_aliases.dart';
import 'evaluation_source_document_profile.dart';

const sourceInspectionContract = 'source_inspection_evidence_v1';

bool sourceInspectionEnabled(Map task) {
  final raw = task['qualification'];
  if (raw != null && raw is! Map) {
    throw const FormatException('source_inspection_contract');
  }
  final qualification = raw as Map? ?? const {};
  if (qualification.containsKey('source_reproduction_contract') &&
      (qualification['source_reproduction_contract'] !=
              documentReproductionContract ||
          qualification['source_inspection_contract'] !=
              sourceInspectionContract)) {
    throw const FormatException('source_inspection_document_contract');
  }
  if (!qualification.containsKey('source_inspection_contract')) return false;
  if (qualification['source_inspection_contract'] != sourceInspectionContract ||
      qualification['local_source_contract'] !=
          'stable_native_source_union_v1') {
    throw const FormatException('source_inspection_contract');
  }
  return true;
}

String _hash(List<int> bytes) => sha256.convert(bytes).toString();
String _taskHash(Map task) => _hash(utf8.encode(jsonEncode(task)));

Future<List<int>> _boundedFile(File file, int maximum) async {
  final bytes = await file
      .openRead(0, maximum + 1)
      .fold<List<int>>([], (all, chunk) => all..addAll(chunk));
  if (bytes.length > maximum) {
    throw const FormatException('source_inspection_file_bound');
  }
  return bytes;
}

/// Retains the same actual supervisor and streams when retirement is unproved.
final class SourceInspectionNamespaceRetirementUncertain implements Exception {
  SourceInspectionNamespaceRetirementUncertain(
    this.evidence,
    this.process,
    this.stdoutSettled,
    this.stderrSettled,
    this.primary,
  );
  final Directory evidence;
  final Process process;
  final Future<void> stdoutSettled, stderrSettled;
  final Object primary;
  @override
  String toString() =>
      'source_inspection_namespace_retirement_uncertain:${evidence.path}';
}

/// Decoder only: never constructs source admission or proves a namespace alone.
Future<Map> readSourceInspectionNamespaceRetirement(
  Directory evidence,
  Process process,
  Future<void> stdout,
  Future<void> stderr,
) async {
  try {
    final file = File(
      '${evidence.path}/namespace-owner/namespace-retired.json',
    );
    if (!await file.exists()) {
      throw const FormatException('missing_retirement_ack');
    }
    final value = jsonDecode(utf8.decode(await _boundedFile(file, 16384)));
    if (value is! Map ||
        value['contract'] != 'bounded_document_namespace_owner_v1' ||
        value['namespace_tree_retired'] != true ||
        value['direct_child_reaped'] != true ||
        value['streams_settled'] != true ||
        value['owned_pid'] is! int ||
        (value['owned_pid'] as int) <= 0 ||
        value['returncode'] is! int ||
        value['timed_out'] is! bool ||
        value['retirement_seconds'] != 5) {
      throw const FormatException('invalid_retirement_ack');
    }
    return value;
  } on Object catch (error) {
    throw SourceInspectionNamespaceRetirementUncertain(
      evidence,
      process,
      stdout,
      stderr,
      error,
    );
  }
}

/// Only this file can construct a proof after actual pinned subprocess execution.
final class VerifiedSourceInspection {
  VerifiedSourceInspection._(this._taskDigest, Map receipt)
    : _receiptJson = jsonEncode(receipt);
  final String _taskDigest, _receiptJson;
  Map<String, Object?> get receipt =>
      (jsonDecode(_receiptJson) as Map).cast<String, Object?>();
  void verifyTask(Map task) {
    if (_taskDigest != _taskHash(task)) {
      throw const FormatException('source_inspection_task_changed');
    }
  }
}

// The stdlib-only reproducer still pins the interpreter bytes in each profile.
const sourceInspectionPythonPath = '/usr/bin/python3';

/// Explicit external, source-frozen profile. A task cannot select commands/pins.
Future<SourceInspectionRuntime?> sourceInspectionRuntimeFromEnvironment(
  Map<String, String> environment,
  File manifest,
  File? boundary,
) async {
  final path = environment['UNBOUND_SOURCE_INSPECTION_PROFILE_FILE'];
  final expected = environment['UNBOUND_SOURCE_INSPECTION_PROFILE_SHA256'];
  if (path == null && expected == null) return null;
  if (path == null ||
      expected == null ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(expected)) {
    throw const FormatException('source_inspection_profile_missing');
  }
  final bytes = await _boundedFile(File(path), 16384);
  if (_hash(bytes) != expected) {
    throw const FormatException('source_inspection_profile_digest');
  }
  final profile = jsonDecode(utf8.decode(bytes));
  if (profile is Map && profile['profile'] == documentReproductionContract) {
    final document = DocumentInspectionProfile.parse(
      profile,
      sourceInspectionPythonPath,
    );
    if (boundary == null ||
        profile['task_sha256'] !=
            _hash(await _boundedFile(manifest, 4 * 1024 * 1024)) ||
        profile['boundary_sha256'] !=
            _hash(await _boundedFile(boundary, 4 * 1024 * 1024)) ||
        _hash(await _boundedFile(File(path), 16384)) != expected) {
      throw const FormatException('source_inspection_document_profile_binding');
    }
    return SourceInspectionRuntime(
      python: File(sourceInspectionPythonPath),
      helper: File(
        '${Directory.current.path}/tool/research_evaluation/source_inspection_evidence.py',
      ),
      resolver: File(
        '${Directory.current.path}/tool/research_evaluation/fixture_blobs.py',
      ),
      pythonSha256: profile['python_sha256'] as String,
      helperSha256: profile['helper_sha256'] as String,
      resolverSha256: profile['resolver_sha256'] as String,
      documentProfile: document,
      externalProfile: File(path),
      externalProfileSha256: expected,
      boundary: boundary,
    );
  }
  const keys = {
    'version',
    'profile',
    'python',
    'python_sha256',
    'helper_sha256',
    'resolver_sha256',
    'task_sha256',
    'boundary_sha256',
  };
  if (profile is! Map ||
      profile.length != keys.length ||
      profile.keys.any((key) => !keys.contains(key)) ||
      profile['version'] is! int ||
      profile['version'] != 1 ||
      profile['profile'] != 'fixed_html_reproduction_v1' ||
      profile['python'] != sourceInspectionPythonPath ||
      boundary == null ||
      profile.values.any((value) => value == null) ||
      keys
          .where((key) => key.endsWith('_sha256'))
          .any(
            (key) =>
                profile[key] is! String ||
                !RegExp(r'^[0-9a-f]{64}$').hasMatch(profile[key] as String),
          ) ||
      profile['task_sha256'] !=
          _hash(await _boundedFile(manifest, 4 * 1024 * 1024)) ||
      profile['boundary_sha256'] !=
          _hash(await _boundedFile(boundary, 4 * 1024 * 1024))) {
    throw const FormatException('source_inspection_profile_binding');
  }
  if (_hash(await _boundedFile(File(path), 16384)) != expected) {
    throw const FormatException('source_inspection_profile_changed');
  }
  return SourceInspectionRuntime(
    python: File(sourceInspectionPythonPath),
    helper: File(
      '${Directory.current.path}/tool/research_evaluation/source_inspection_evidence.py',
    ),
    resolver: File(
      '${Directory.current.path}/tool/research_evaluation/fixture_blobs.py',
    ),
    pythonSha256: profile['python_sha256'] as String,
    helperSha256: profile['helper_sha256'] as String,
    resolverSha256: profile['resolver_sha256'] as String,
  );
}

/// External preparation authority supplies these paths/pins, never the manifest.
class SourceInspectionRuntime {
  SourceInspectionRuntime({
    required this.python,
    required this.helper,
    required this.resolver,
    required this.pythonSha256,
    required this.helperSha256,
    required this.resolverSha256,
    this.documentProfile,
    this.externalProfile,
    this.externalProfileSha256,
    this.boundary,
  });
  final File python, helper, resolver;
  final DocumentInspectionProfile? documentProfile;
  final File? externalProfile, boundary;
  final String? externalProfileSha256;
  final String pythonSha256, helperSha256, resolverSha256;

  Future<void> _pins() async {
    for (final entry in {
      python: pythonSha256,
      helper: helperSha256,
      resolver: resolverSha256,
      if (documentProfile != null)
        ...documentProfile!.modulePins(helper.parent),
      if (documentProfile != null)
        documentProfile!.pdfExecutable: documentProfile!.pdfExecutableSha256,
      if (documentProfile != null)
        documentProfile!.namespaceExecutable:
            documentProfile!.namespaceExecutableSha256,
    }.entries) {
      if (!entry.key.isAbsolute ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(entry.value) ||
          _hash(
                await _boundedFile(
                  entry.key,
                  entry.key == python ||
                          entry.key.path ==
                              documentProfile?.pdfExecutable.path ||
                          entry.key.path ==
                              documentProfile?.namespaceExecutable.path
                      ? 64 * 1024 * 1024
                      : 1024 * 1024,
                ),
              ) !=
              entry.value) {
        throw const FormatException('source_inspection_runtime_pin');
      }
    }
    if (documentProfile != null) {
      if (externalProfile == null ||
          externalProfileSha256 == null ||
          boundary == null ||
          _hash(await _boundedFile(externalProfile!, 16384)) !=
              externalProfileSha256 ||
          await FileSystemEntity.type(
                documentProfile!.pdfExecutable.path,
                followLinks: false,
              ) !=
              FileSystemEntityType.file ||
          await FileSystemEntity.type(
                documentProfile!.namespaceExecutable.path,
                followLinks: false,
              ) !=
              FileSystemEntityType.file ||
          documentProfile!.values['helper_sha256'] != helperSha256 ||
          documentProfile!.values['resolver_sha256'] != resolverSha256 ||
          documentProfile!.values['python_sha256'] != pythonSha256 ||
          documentProfile!.values['boundary_sha256'] !=
              _hash(await _boundedFile(boundary!, 4 * 1024 * 1024))) {
        throw const FormatException('source_inspection_document_runtime_pin');
      }
    }
    if (resolver.parent.path != helper.parent.path ||
        resolver.uri.pathSegments.last != 'fixture_blobs.py' ||
        helper.uri.pathSegments.last != 'source_inspection_evidence.py') {
      throw const FormatException('source_inspection_runtime_shape');
    }
  }

  Future<VerifiedSourceInspection> reproduce(File manifest, Map task) async {
    if (!sourceInspectionEnabled(task)) {
      throw const FormatException('source_inspection_contract');
    }
    final document = (task['qualification'] as Map).containsKey(
      'source_reproduction_contract',
    );
    if (document != (documentProfile != null)) {
      throw const FormatException(
        'source_inspection_document_profile_mismatch',
      );
    }
    await _pins();
    final manifestBytes = await manifest
        .openRead(0, 4 * 1024 * 1024 + 1)
        .fold<List<int>>([], (all, chunk) => all..addAll(chunk));
    if (manifestBytes.length > 4 * 1024 * 1024) {
      throw const FormatException('source_inspection_manifest_bound');
    }
    final directory = await Directory.systemTemp.createTemp(
      'source-inspection-',
    );
    final output = File('${directory.path}/reproduction.json');
    Process? process;
    var cleanupAllowed = true;
    try {
      process = await Process.start(
        python.path,
        [
          '-I',
          documentProfile == null
              ? helper.path
              : '${helper.parent.path}/source_inspection_owner.py',
          '--manifest',
          manifest.absolute.path,
          '--output',
          output.path,
          if (documentProfile != null) ...[
            '--operator-profile',
            externalProfile!.absolute.path,
            '--operator-profile-sha256',
            externalProfileSha256!,
            '--boundary',
            boundary!.absolute.path,
          ],
        ],
        environment: const {},
        includeParentEnvironment: false,
      );
      cleanupAllowed = documentProfile == null;
      // Python isolated mode needs the fixed sibling resolver; helper handles it.
      final stdout = process.stdout.drain<void>();
      final stderr = process.stderr.drain<void>();
      int code;
      try {
        code = await process.exitCode.timeout(
          Duration(seconds: documentProfile == null ? 30 : 35),
        );
      } on TimeoutException catch (error) {
        if (documentProfile != null) {
          throw SourceInspectionNamespaceRetirementUncertain(
            directory,
            process,
            stdout,
            stderr,
            error,
          );
        }
        process.kill(ProcessSignal.sigkill);
        await process.exitCode;
        throw const FormatException('source_inspection_helper_timeout');
      }
      await Future.wait([stdout, stderr]);
      Map? retired;
      if (documentProfile != null) {
        final value = await readSourceInspectionNamespaceRetirement(
          directory,
          process,
          stdout,
          stderr,
        );
        retired = value;
        cleanupAllowed = true;
        if (value['timed_out'] == true) {
          throw const FormatException('source_inspection_helper_timeout');
        }
      }
      if (code != 0 || await output.length() > 1024 * 1024) {
        throw const FormatException('source_inspection_helper_failed');
      }
      final raw = await output
          .openRead(0, 1024 * 1024 + 1)
          .fold<List<int>>([], (all, chunk) => all..addAll(chunk));
      if (raw.length > 1024 * 1024) {
        throw const FormatException('source_inspection_output_bound');
      }
      final decoded = jsonDecode(utf8.decode(raw));
      if (decoded is! Map ||
          decoded['manifest_sha256'] != _hash(manifestBytes) ||
          decoded['reproducer_sha256'] != helperSha256 ||
          _hash(await _boundedFile(manifest, 4 * 1024 * 1024)) !=
              _hash(manifestBytes)) {
        throw const FormatException('source_inspection_output_binding');
      }
      await _pins();
      final receipt = decoded.cast<String, Object?>();
      if (retired != null) {
        final namespace = receipt['namespace_retirement'];
        if (namespace is! Map ||
            namespace['independent_reproductions'] != 2 ||
            namespace['computation_limit_seconds'] != 30 ||
            jsonEncode({
                  for (final entry in namespace.entries)
                    if (!{
                      'independent_reproductions',
                      'computation_limit_seconds',
                    }.contains(entry.key))
                      entry.key: entry.value,
                }) !=
                jsonEncode(retired)) {
          throw const FormatException('source_inspection_retirement_output');
        }
      }
      documentProfile?.validateRuntimeReceipt(receipt, externalProfileSha256!);
      _validateReceipt(task, receipt, documentProfile: documentProfile);
      return VerifiedSourceInspection._(
        _taskHash(task),
        Map.unmodifiable(
          jsonDecode(jsonEncode(receipt)) as Map<String, dynamic>,
        ),
      );
    } finally {
      if (cleanupAllowed) await directory.delete(recursive: true);
    }
  }
}

void _validateReceipt(
  Map task,
  Map receipt, {
  DocumentInspectionProfile? documentProfile,
}) {
  if (receipt['version'] is! int ||
      receipt['version'] != 1 ||
      receipt['contract'] != sourceInspectionContract ||
      receipt['status'] != 'reproduced_pretrial_only' ||
      receipt['source_inspection_qualified'] != false ||
      receipt['native_consumption_qualified'] != false ||
      receipt['mandatory_fault_recovery_qualified'] != false ||
      receipt['network_acquisition_qualified'] != false) {
    throw const FormatException('source_inspection_receipt_status');
  }
  final seeds = resolveEvaluationSeedBytes(
    (task['seed_files'] as List).cast<Map>(),
  );
  if (documentProfile != null) {
    documentProfile.validateReceipt(task, receipt, seeds);
    inspectionRangeJoins(task, receipt);
    return;
  }
  final routes = {
    for (final row in (task['source_routes'] as List).cast<Map>())
      row['url']: row,
  };
  final provenance = (task['local_source_companion_provenance'] as List)
      .cast<Map>();
  final sources = receipt['sources'];
  if (sources is! List ||
      sources.length != provenance.length ||
      sources.length > 128) {
    throw const FormatException('source_inspection_receipt_sources');
  }
  final paths = <String>{};
  for (final row in sources.cast<Map>()) {
    final path = row['seed_path'];
    final parent = provenance.where((p) => p['path'] == path).toList();
    if (path is! String ||
        !paths.add(path) ||
        parent.length != 1 ||
        parent.single['origin_url'] != row['source_url'] ||
        parent.single['parent_raw_sha256'] != row['parent_raw_sha256'] ||
        parent.single['sha256'] != row['derived_sha256'] ||
        parent.single['full_source'] != true ||
        row['complete_transform_reproduced'] != true ||
        seeds[path] == null ||
        _hash(seeds[path]!) != row['derived_sha256'] ||
        seeds[path]!.length != row['derived_bytes']) {
      throw const FormatException('source_inspection_receipt_seed');
    }
    final body = routes[row['source_url']]?['body'];
    if (body is! String ||
        _hash(utf8.encode(body)) != row['parent_raw_sha256'] ||
        utf8.encode(body).length != row['parent_raw_bytes']) {
      throw const FormatException('source_inspection_receipt_raw');
    }
  }
  inspectionRangeJoins(task, receipt);
}

Map<String, List<int>> inspectionRangeJoins(Map task, Map receipt) {
  final oracles = task['oracles'] as Map;
  final rawRequired = oracles['required_source_urls'];
  final rawRanges = oracles['required_local_sources'];
  if (rawRequired is! List ||
      rawRequired.isEmpty ||
      rawRequired.length > 128 ||
      rawRequired.any((url) => url is! String) ||
      rawRequired.toSet().length != rawRequired.length ||
      rawRanges is! List ||
      rawRanges.isEmpty ||
      rawRanges.length > 128) {
    throw const FormatException('source_inspection_native_ranges_missing');
  }
  final required = rawRequired;
  final ranges = rawRanges;
  final seeds = resolveEvaluationSeedBytes(
    (task['seed_files'] as List).cast<Map>(),
  );
  final sources = {
    for (final row in (receipt['sources'] as List).cast<Map>())
      row['seed_path']: row,
  };
  final joins = <String, List<int>>{};
  for (var index = 0; index < ranges.length; index++) {
    final row = ranges[index] as Map;
    final source = sources[row['path']];
    if (source == null) continue;
    if ((row.containsKey('source_url') &&
            row['source_url'] != source['source_url']) ||
        row['sha256'] != source['derived_sha256']) {
      throw const FormatException('source_inspection_native_range_join');
    }
    if (row['offset'] is! int ||
        (row['offset'] as int) < 1 ||
        row['limit'] is! int ||
        (row['limit'] as int) < 1 ||
        (row['limit'] as int) > 2000 ||
        !{'read_file', 'execute_code'}.contains(row['required_tool']) ||
        (row['encoding'] != 'text' &&
            !(row['required_tool'] == 'read_file' &&
                !row.containsKey('encoding')))) {
      throw const FormatException('source_inspection_native_range_join');
    }
    final text = utf8.decode(seeds[row['path']]!);
    if (text.runes.any(
          (value) =>
              const {11, 12, 13, 28, 29, 30, 133, 8232, 8233}.contains(value),
        ) ||
        (row['offset'] as int) - 1 + (row['limit'] as int) >
            const LineSplitter().convert(text).length) {
      throw const FormatException('source_inspection_native_range_bounds');
    }
    joins.putIfAbsent(source['source_url'] as String, () => []).add(index);
  }
  if (required.isEmpty || required.any((url) => !joins.containsKey(url))) {
    throw const FormatException('source_inspection_native_ranges_missing');
  }
  return joins;
}

Map<String, Object?> proveSourceInspection({
  required Map task,
  required VerifiedSourceInspection admission,
  required List<Map<String, Object?>> localChecks,
  required bool faultsQualified,
}) {
  admission.verifyTask(task);
  final joins = inspectionRangeJoins(task, admission.receipt);
  final ranges = ((task['oracles'] as Map)['required_local_sources'] as List)
      .cast<Map>();
  final valid = localChecks.length == ranges.length;
  final sources = <Map<String, Object?>>[];
  for (final url
      in ((task['oracles'] as Map)['required_source_urls'] as List)) {
    final observed = <Map<String, Object?>>[];
    for (final index in joins[url]!) {
      final requirement = ranges[index];
      final check = valid ? localChecks[index] : const <String, Object?>{};
      final expected = [
        [
          requirement['offset'],
          (requirement['offset'] as int) + (requirement['limit'] as int),
        ],
      ];
      observed.add({
        'path': requirement['path'],
        'offset': requirement['offset'],
        'limit': requirement['limit'],
        'passed':
            check['passed'] == true &&
            check['contract'] == 'stable_native_source_union_v1' &&
            check['path'] == requirement['path'] &&
            jsonEncode(check['covered_intervals']) == jsonEncode(expected) &&
            jsonEncode(check['uncovered_intervals']) == '[]' &&
            (check['observations'] as List? ?? const []).isNotEmpty,
        'covered_intervals': check['covered_intervals'] ?? const [],
        'uncovered_intervals': check['uncovered_intervals'] ?? const [],
      });
    }
    sources.add({
      'source_url': url,
      'passed': observed.every((row) => row['passed'] == true),
      'observed_required_ranges': observed,
      'network_acquisition_qualified': false,
    });
  }
  final passed =
      sources.every((row) => row['passed'] == true) && faultsQualified;
  return {
    'oracle': 'required_source_inspection',
    'contract': sourceInspectionContract,
    'passed': passed,
    'sources': sources,
    'mandatory_declared_faults_qualified': faultsQualified,
    'source_inspection_qualified': passed,
    'network_acquisition_qualified': false,
    'main_model_whole_source_delivery_qualified': false,
  };
}
