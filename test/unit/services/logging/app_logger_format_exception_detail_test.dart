// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

import '../../../helpers/export_picker.dart';

const _messageCanary = 'message-canary';
const _sourceCanary = 'source-canary';
const _overrideCanary = 'override-canary';
const _runtimeTypeCanary = 'runtime-type-canary';
const _stackFrame = 'Fixture.decode';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final releaseVisible in [false, true]) {
    final visibility = releaseVisible ? 'release-visible' : 'ordinary';
    test('$visibility FormatException omits its message and source', () async {
      await _expectKeyFailureLog(
        (logger) => _emit(
          logger,
          const FormatException(_messageCanary, _sourceCanary, 3),
          releaseVisible: releaseVisible,
        ),
        errorType: 'FormatException',
        continuation: 'offset 3',
        stackFrame: _stackFrame,
        canaries: [_messageCanary, _sourceCanary],
      );
    });
    test('$visibility FormatException omits both override canaries', () async {
      await _expectKeyFailureLog(
        (logger) => _emit(
          logger,
          const _RuntimeTypeDecodeFailure(),
          releaseVisible: releaseVisible,
        ),
        errorType: 'FormatException',
        structuredErrorType: 'ApplicationError',
        continuation: 'offset 0',
        stackFrame: _stackFrame,
        canaries: [_runtimeTypeCanary, _overrideCanary],
      );
    });
  }

  test('FormatException subtype omits overridden detail', () async {
    await _expectKeyFailureLog(
      (logger) => _emit(logger, const _DecodeFailure(0)),
      errorType: 'FormatException',
      structuredErrorType: 'ApplicationError',
      continuation: 'offset 0',
      stackFrame: _stackFrame,
      canaries: [_overrideCanary, _messageCanary, _sourceCanary],
    );
  });

  test('FormatException without an offset emits only its type', () async {
    await _expectKeyFailureLog(
      (logger) => _emit(logger, const FormatException(_messageCanary)),
      errorType: 'FormatException',
      stackFrame: _stackFrame,
      canaries: [_messageCanary],
    );
  });

  test('StateError emits only its type', () async {
    await _expectKeyFailureLog(
      (logger) => _emit(logger, StateError('restore checkpoint failed')),
      errorType: 'StateError',
      canaries: ['restore checkpoint failed'],
      stackFrame: _stackFrame,
    );
  });
}

void _emit(AppLogger logger, Object error, {bool releaseVisible = false}) {
  logger.event(
    LogEvents.syncEncryptionKeyFailed,
    fields: {'step': LogValue.token('restore')},
    error: error,
    stackTrace: StackTrace.fromString('#0 $_stackFrame (fixture.dart:1:1)'),
    localErrorDetail: true,
    releaseVisible: releaseVisible,
  );
}

Future<void> _expectKeyFailureLog(
  void Function(AppLogger) emit, {
  required String errorType,
  required String stackFrame,
  String? continuation,
  String? structuredErrorType,
  List<String> canaries = const [],
}) async {
  final directory = await Directory('build').createTemp('key-failure-log-');
  addTearDown(() => directory.delete(recursive: true));
  final file = await File('${directory.path}/app_logs.txt').create();
  final exported = File('${directory.path}/export.txt');

  final originalPicker = FilePickerPlatform.instance;
  FilePickerPlatform.instance = ExportPicker(exported.path);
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

  await runZoned(
    () async {
      emit(logger);
      await logger.waitForPendingWrites();
      expect(
        await logger.exportLogsWithOutcome(mode: LogExportMode.fullDiagnostic),
        isTrue,
      );
    },
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => printOutput.add(line),
    ),
  );

  final header =
      'event=$eventId step=restore errorType=${structuredErrorType ?? errorType}';
  final localSinks = {
    'formatted app line': appLines.join('\n'),
    'durable log file': await file.readAsString(),
    'full log export': await exported.readAsString(),
    'debugPrint': debugOutput.join('\n'),
    'zone print': printOutput.join('\n'),
  };
  for (final MapEntry(key: sink, value: output) in localSinks.entries) {
    expect(output, contains(header), reason: 'restore event in $sink');
    expect(output, contains('Stack: #0'), reason: sink);
    expect(output, contains(stackFrame), reason: sink);
  }
  expect(breadcrumbs, [
    {
      'id': eventId,
      'data': {'step': 'restore'},
    },
  ]);

  final metadata = await logger.getSupportLogContent();
  expect(metadata.trimRight(), endsWith(header));
  expect(metadata, isNot(contains('\n  Error')));
  expect(metadata, isNot(contains('\n  Stack:')));

  final leaks = [
    for (final MapEntry(key: sink, value: output) in {
      ...localSinks,
      'breadcrumb': breadcrumbs.toString(),
      'metadata-only projection': metadata,
    }.entries)
      for (final canary in canaries)
        if (output.contains(canary)) '$canary in $sink',
  ];
  expect(leaks, isEmpty, reason: 'Exception canaries reached log sinks');

  for (final MapEntry(key: sink, value: output) in localSinks.entries) {
    expect(output, contains('\n  Error type: $errorType\n'), reason: sink);
    if (continuation == null) {
      expect(output, isNot(contains('\n  Error:')), reason: sink);
    } else {
      expect(output, contains('\n  Error: $continuation\n'), reason: sink);
    }
  }
}

class _DecodeFailure extends FormatException {
  const _DecodeFailure(int offset)
    : super(_messageCanary, _sourceCanary, offset);

  @override
  String toString() => _overrideCanary;
}

class _RuntimeTypeDecodeFailure extends _DecodeFailure {
  const _RuntimeTypeDecodeFailure() : super(0);

  @override
  Type get runtimeType => const _CanaryType();

  @override
  String toString() => _overrideCanary;
}

class _CanaryType implements Type {
  const _CanaryType();

  @override
  String toString() => _runtimeTypeCanary;
}
