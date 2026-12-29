// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../../../../features/agent/domain/skills/skill_model.dart';

part 'skill_zip_preflight.dart';
part 'skill_zip_output.dart';
part 'skill_import_worker.dart';
part 'skill_folder_reader.dart';

/// Reads and writes portable agentskills.io folders and ZIP files.
class SkillPackageIo {
  /// Uses an owned paused worker; [workerSpawner] can hold startup in tests.
  const SkillPackageIo({SkillImportWorkerSpawner? workerSpawner})
    : _workerSpawner = workerSpawner ?? _spawnSkillImportWorker;

  final SkillImportWorkerSpawner _workerSpawner;

  static const maxArchiveBytes = 20971520;
  static const maxTotalTextBytes = 5242880;
  static const maxFileCount = 100;

  /// The folder itself is one skill and must contain SKILL.md.
  /// Enumeration, bounded reads and parsing run in an owned worker.
  Future<SkillPackage> importFolder(
    Directory folder, {
    SkillImportCancellation? cancellation,
    Duration deadline = const Duration(seconds: 30),
  }) => _runSkillImportWorker(
    _SkillImportRequest.folder(folder.absolute.path),
    cancellation: cancellation,
    deadline: deadline,
    spawner: _workerSpawner,
  );

  /// Caller supplies bytes fetched through the app's approved web extraction path.
  Future<SkillPackage> importUrl(
    Uri url, {
    required Future<Uint8List> Function(Uri url) fetchThroughWebExtract,
  }) async => importBytes(await fetchThroughWebExtract(url));

  /// Rejects traversal, links and decompression bombs before decoding text.
  SkillPackage importZip(Uint8List bytes) {
    final entries = _inflateSkillZip(bytes);
    if (!entries.containsKey('SKILL.md') && entries.isNotEmpty) {
      final first = entries.keys.first.split('/').first;
      if (entries.keys.every((path) => path.startsWith('$first/'))) {
        final nested = <String, String>{
          for (final entry in entries.entries)
            entry.key.substring(first.length + 1): entry.value,
        };
        return _package(nested);
      }
    }
    return _package(entries);
  }

  /// Parses a ZIP or bare SKILL.md away from the UI isolate.
  /// Cancellation and deadline terminate only the worker owned by this call.
  Future<SkillPackage> importBytes(
    Uint8List bytes, {
    SkillImportCancellation? cancellation,
    Duration deadline = const Duration(seconds: 30),
  }) => _importSkillInWorker(
    bytes,
    cancellation: cancellation,
    deadline: deadline,
    spawner: _workerSpawner,
  );

  SkillPackage _package(Map<String, String> entries) {
    for (final path in entries.keys) {
      _checkPath(path);
    }
    final source = entries.remove('SKILL.md');
    if (source == null) throw const FormatException('SKILL.md is missing.');
    final parsed = SkillPackage.fromSkillMd(source);
    return parsed.copyWith(
      files: {
        for (final entry in entries.entries)
          entry.key: SkillFile(
            content: entry.value,
            kind: kindForPath(entry.key),
          ),
      },
    );
  }

  void _checkPath(String path) {
    if (path != 'SKILL.md' && validateSkillFilePath(path) != null) {
      throw const FormatException('Invalid skill path.');
    }
    if (path.startsWith('/') ||
        path.contains('\\') ||
        path.split('/').contains('..') ||
        path.contains(':')) {
      throw const FormatException('Invalid skill path.');
    }
  }

  /// Returns a portable ZIP with SKILL.md at its root.
  Uint8List exportZip(SkillPackage package) {
    final archive = Archive()
      ..addFile(ArchiveFile.string('SKILL.md', package.toSkillMd()));
    for (final entry in package.files.entries) {
      archive.addFile(ArchiveFile.string(entry.key, entry.value.content));
    }
    return Uint8List.fromList(ZipEncoder().encode(archive));
  }

  /// Writes one folder only when that destination does not already exist.
  Future<void> exportFolder(SkillPackage package, Directory destination) async {
    if (await destination.exists()) {
      throw const FormatException('Export folder already exists.');
    }
    await destination.create(recursive: true);
    await File(
      '${destination.path}/SKILL.md',
    ).writeAsString(package.toSkillMd());
    for (final entry in package.files.entries) {
      final file = File('${destination.path}/${entry.key}');
      await file.parent.create(recursive: true);
      await file.writeAsString(entry.value.content);
    }
  }
}
