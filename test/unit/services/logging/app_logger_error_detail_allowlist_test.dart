// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../../helpers/export_picker.dart';

const _canary = 'private input canary';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final request = RequestOptions(path: '/$_canary');

  final cases = <String, (Object, String?)>{
    'platform error': (
      PlatformException(
        code: 'recording.failed-1',
        message: _canary,
        details: _canary,
      ),
      'code=recording.failed-1',
    ),
    'platform error with an invalid code': (
      PlatformException(code: _canary),
      null,
    ),
    'platform error with a multiline code': (
      PlatformException(code: 'recording.failed\n'),
      null,
    ),
    'platform error with an overlong code': (
      PlatformException(code: 'a' * 65),
      null,
    ),
    'Dio error with a response and a nested format error': (
      DioException(
        requestOptions: request,
        response: Response(
          requestOptions: request,
          statusCode: 422,
          data: _canary,
        ),
        type: DioExceptionType.badResponse,
        message: _canary,
        error: const FormatException(_canary),
      ),
      'type=badResponse statusCode=422',
    ),
    'Dio error without a response': (
      DioException(
        requestOptions: request,
        message: _canary,
        error: const FormatException(_canary),
      ),
      'type=unknown',
    ),
    'argument error': (ArgumentError.value(_canary), null),
    'range error': (RangeError.value(-1, null, _canary), null),
    'unsupported JSON object': (JsonUnsupportedObjectError(_canary), null),
    'cyclic JSON object': (JsonCyclicError(_canary), null),
    'state error': (StateError(_canary), null),
    'custom wrapper': (const _WrappedError(FormatException(_canary)), null),
  };

  for (final MapEntry(key: name, value: (error, detail)) in cases.entries) {
    test('$name exposes only approved fields in each local sink', () async {
      final directory = await Directory.systemTemp.createTemp('error-detail-');
      addTearDown(() => directory.delete(recursive: true));
      final file = await File('${directory.path}/app_logs.txt').create();
      final exported = File('${directory.path}/export.txt');
      final originalPicker = FilePickerPlatform.instance;
      FilePickerPlatform.instance = ExportPicker(exported.path);
      addTearDown(() => FilePickerPlatform.instance = originalPicker);

      final console = <String>[];
      final originalDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) console.add(message);
      };
      addTearDown(() => debugPrint = originalDebugPrint);

      final appLines = <String>[];
      final logger = AppLogger.forTesting(logFile: file)
        ..installSessionSink(appLines.add);
      const event = LogEvents.chatSendMessageFailed;
      logger.event(
        event,
        error: error,
        stackTrace: StackTrace.fromString('#0 Fixture.send (fixture.dart:1:1)'),
        localErrorDetail: true,
      );
      await logger.waitForPendingWrites();
      expect(
        await logger.exportLogsWithOutcome(mode: LogExportMode.fullDiagnostic),
        isTrue,
      );

      final sinks = {
        'formatted app line': appLines.join('\n'),
        'durable log file': await file.readAsString(),
        'full log export': await exported.readAsString(),
        'debugPrint': console.join('\n'),
      };
      expect(
        sinks.keys.where((sink) => sinks[sink]!.contains(_canary)),
        isEmpty,
        reason: 'sinks containing private input',
      );
      for (final MapEntry(key: sink, value: output) in sinks.entries) {
        expect(output, contains('event=${event.id}'), reason: sink);
        expect(
          output,
          contains('\n  Error type: ${error.runtimeType}\n'),
          reason: sink,
        );
        expect(
          const LineSplitter()
              .convert(output)
              .where((line) => line.startsWith('  Error: ')),
          [if (detail != null) '  Error: $detail'],
          reason: sink,
        );
      }
    });
  }
}

final class _WrappedError implements Exception {
  const _WrappedError(this.cause);

  final Object cause;

  @override
  String toString() => 'Wrapped error: $cause';
}
