// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';

import '../../../helpers/mock_secure_storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final validKey = base64Encode(List<int>.filled(32, 0));
  final validSalt = base64Encode(List<int>.filled(16, 0));
  const keyCanary = '!key-canary';
  const saltCanary = '!salt-canary';

  final cases = {
    'malformed stored key': (
      key: keyCanary,
      salt: validSalt,
      canary: keyCanary,
    ),
    'malformed stored salt': (
      key: validKey,
      salt: saltCanary,
      canary: saltCanary,
    ),
  };

  for (final MapEntry(key: name, value: fixture) in cases.entries) {
    test('$name stays out of legacy restore logs', () async {
      final storage = MockSecureStorageService();
      when(() => storage.read(any())).thenAnswer((_) async => null);
      when(
        () => storage.read('sync_derived_key'),
      ).thenAnswer((_) async => fixture.key);
      when(
        () => storage.read('sync_key_salt'),
      ).thenAnswer((_) async => fixture.salt);

      final provider =
          NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
            () => SyncEncryptionService(secureStorage: storage),
          );
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final directory = await Directory(
        'build',
      ).createTemp('legacy-key-restore-');
      addTearDown(() => directory.delete(recursive: true));
      final file = await File('${directory.path}/app_logs.txt').create();
      final exported = File('${directory.path}/export.txt');

      final originalPicker = FilePickerPlatform.instance;
      FilePickerPlatform.instance = _ExportPicker(exported.path);
      addTearDown(() => FilePickerPlatform.instance = originalPicker);

      final debugOutput = <String>[];
      final printOutput = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        debugOutput.add(message ?? '');
        debugPrintSynchronously(message, wrapWidth: wrapWidth);
      };
      addTearDown(() => debugPrint = originalDebugPrint);

      final eventId = LogEvents.syncEncryptionKeyFailed.id;
      final breadcrumbs = <Map<String, Object?>>[];
      final appLines = <String>[];
      final logger = AppLogger.forTesting(logFile: file)
        ..installSessionSink(appLines.add)
        ..installBreadcrumbSink((id, {category, type, data}) {
          if (id == eventId) breadcrumbs.add({'id': id, 'data': data});
        });
      final previousLogger = AppLogger.instance;
      AppLogger.instanceForTesting = logger;
      addTearDown(() => AppLogger.instanceForTesting = previousLogger);

      await runZoned(
        () async {
          final service = container.read(provider.notifier);
          expect(await service.tryRestoreKey(), SyncKeyRestoreOutcome.failed);
          await logger.waitForPendingWrites();
          expect(
            await logger.exportLogsWithOutcome(
              mode: LogExportMode.fullDiagnostic,
            ),
            isTrue,
          );
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => printOutput.add(line),
        ),
      );

      final localSinks = {
        'formatted app line': appLines.join('\n'),
        'durable log file': await file.readAsString(),
        'full log export': await exported.readAsString(),
        'debugPrint': debugOutput.join('\n'),
        'zone print': printOutput.join('\n'),
      };
      final header = 'event=$eventId step=restore errorType=FormatException';
      for (final MapEntry(key: sink, value: output) in localSinks.entries) {
        expect(output, contains(header), reason: 'restore event in $sink');
        expect(
          output,
          contains('\n  Error type: FormatException\n'),
          reason: sink,
        );
        expect(output, contains('Stack: #0'), reason: sink);
        expect(
          output,
          contains('SyncEncryptionService.tryRestoreKey'),
          reason: sink,
        );
      }
      expect(breadcrumbs, [
        {
          'id': eventId,
          'data': {'step': 'restore'},
        },
      ]);

      final leaks = [
        for (final MapEntry(key: sink, value: output) in {
          ...localSinks,
          'breadcrumb': breadcrumbs.toString(),
        }.entries)
          if (output.contains(fixture.canary)) '${fixture.canary} in $sink',
      ];
      expect(leaks, isEmpty, reason: 'Legacy restore canary reached log sinks');

      for (final MapEntry(key: sink, value: output) in localSinks.entries) {
        expect(output, contains('\n  Error: offset 0\n'), reason: sink);
      }
    });
  }
}

class _ExportPicker extends FilePickerPlatform {
  _ExportPicker(this.destination);

  final String destination;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async => destination;
}
