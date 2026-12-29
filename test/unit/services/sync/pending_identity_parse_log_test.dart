// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';

const _pendingKey = 'sync_pending_encryption_identity';
const _stateType = 'pending_encryption_identity';
const _invalidSalt = 'salt-canary!';
const _shortSalt = 'U2FsdENhbmFyeQ==';
const _ciphertext = 'ciphertext-canary';

String _tuple(String salt) =>
    jsonEncode({'salt': salt, 'ciphertext': _ciphertext, 'nonce': 'nonce'});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group(
    'a malformed pending identity tuple keeps its text out of every log sink',
    () {
      final cases = {
        'broken JSON': (raw: '${_tuple(_invalidSalt)}!', salt: _invalidSalt),
        'non-base64 salt': (raw: _tuple(_invalidSalt), salt: _invalidSalt),
        'wrong-length salt': (raw: _tuple(_shortSalt), salt: _shortSalt),
      };

      for (final MapEntry(key: name, value: fixture) in cases.entries) {
        test(name, () async {
          final debugOutput = <String>[];
          final printOutput = <String>[];
          final originalDebugPrint = debugPrint;
          debugPrint = (message, {wrapWidth}) {
            debugOutput.add(message ?? '');
            debugPrintSynchronously(message, wrapWidth: wrapWidth);
          };
          addTearDown(() => debugPrint = originalDebugPrint);

          await runZoned(
            () => _checkLogSinks(
              raw: fixture.raw,
              salt: fixture.salt,
              debugOutput: debugOutput,
              printOutput: printOutput,
            ),
            zoneSpecification: ZoneSpecification(
              print: (_, _, _, line) => printOutput.add(line),
            ),
          );
        });
      }
    },
  );
}

Future<void> _checkLogSinks({
  required String raw,
  required String salt,
  required List<String> debugOutput,
  required List<String> printOutput,
}) async {
  final storage = SecureStorageService(
    localDataIdentity: LocalDataIdentity.authenticated('owner'),
  );
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    expect(call.method, 'read');
    expect(call.arguments['key'], storage.physicalKeyForTesting(_pendingKey));
    return raw;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

  final directory = await Directory.systemTemp.createTemp('identity-parse-');
  addTearDown(() => directory.delete(recursive: true));
  final file = await File('${directory.path}/app_logs.txt').create();
  final exported = File('${directory.path}/export.txt');
  final originalPicker = FilePickerPlatform.instance;
  FilePickerPlatform.instance = _ExportPicker(exported.path);
  addTearDown(() => FilePickerPlatform.instance = originalPicker);

  final eventId = LogEvents.syncStateValidationFailed.id;
  final events = <({String id, Map<String, Object?>? fields})>[];
  final logger = AppLogger.forTesting(logFile: file);
  logger.installBreadcrumbSink((id, {category, type, data}) {
    if (id == eventId) events.add((id: id, fields: data));
  });
  final previousLogger = AppLogger.instance;
  AppLogger.instanceForTesting = logger;
  addTearDown(() => AppLogger.instanceForTesting = previousLogger);
  final appLines = <String>[];
  logger.installSessionSink(appLines.add);
  final service = SyncAuthService(
    supabaseClient: FakeSupabaseAdapter(
      FakeSyncServer.entitled().newClient(userId: 'owner'),
    ),
    secureStorage: storage,
  );
  try {
    await expectLater(
      service.getPendingEncryptionIdentity(),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'Invalid pending encryption identity state',
        ),
      ),
    );
  } finally {
    await service.dispose();
    await logger.waitForPendingWrites();
  }

  expect(
    await logger.exportLogsWithOutcome(mode: LogExportMode.fullDiagnostic),
    isTrue,
  );

  final captured = events.single;
  expect(captured.fields?['stateType'], _stateType);
  final control = 'event=$eventId stateType=$_stateType';
  expect(
    appLines.where((line) => line.contains('event=$eventId')),
    hasLength(1),
  );
  final sinks = {
    'captured event': captured.toString(),
    'formatted app line': appLines.join('\n'),
    'durable log file': await file.readAsString(),
    'full log export': await exported.readAsString(),
    'debugPrint': debugOutput.join('\n'),
    'zone print': printOutput.join('\n'),
  };
  for (final sink in [
    'formatted app line',
    'durable log file',
    'full log export',
    'debugPrint',
    'zone print',
  ]) {
    expect(sinks[sink], contains(control), reason: 'positive control in $sink');
  }

  final leaks = [
    for (final MapEntry(key: sink, value: output) in sinks.entries)
      for (final (label, sentinel) in [
        ('salt', salt),
        ('ciphertext', _ciphertext),
      ])
        if (output.contains(sentinel)) '$label sentinel in $sink',
  ];
  expect(
    leaks,
    isEmpty,
    reason: 'Pending identity sentinels reached log sinks',
  );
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
