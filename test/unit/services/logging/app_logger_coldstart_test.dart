// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/types.dart';
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';

/// Delay the real store admission, rather than mocking the startup clock.
class _SlowFile implements File {
  _SlowFile(this.delegate, this.admission) {
    unawaited(admission.then((_) => _released = true));
  }
  final File delegate;
  final Future<void> admission;
  final _firstOpen = Completer<void>();
  int opens = 0;

  /// Reads before [admission] is released that did not come from storage
  /// admission in startup.dart.
  int earlyReads = 0;
  bool _released = false;
  bool failFirstOpen = false;

  /// Completes when storage admission itself reaches the file, however long
  /// the logger needs to get there.
  Future<void> get firstOpen => _firstOpen.future;

  @override
  Future<bool> exists() async {
    opens++;
    if (_byAdmission() && !_firstOpen.isCompleted) _firstOpen.complete();
    await admission;
    if (failFirstOpen && opens == 1) {
      throw const FileSystemException('synthetic_private_content');
    }
    return delegate.exists();
  }

  bool _byAdmission() {
    final own = '${StackTrace.current}'.contains('app_logger/startup.dart');
    if (!own && !_released) earlyReads++;
    return own;
  }

  File get _read {
    _byAdmission();
    return delegate;
  }

  @override
  String get path => delegate.path;

  @override
  Future<int> length() => _read.length();

  @override
  Future<FileStat> stat() => _read.stat();

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) => delegate.writeAsBytes(bytes, mode: mode, flush: flush);

  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      _read.openRead(start, end);

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _read.readAsString(encoding: encoding);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'malformed startup settings report and preserve conservative consent',
    () async {
      SharedPreferences.setMockInitialValues({
        'log_troubleshooting_enabled': 'synthetic_private_content',
      });
      final preferences = await SharedPreferences.getInstance();
      final directory = await Directory('build').createTemp('logger-settings-');
      final file = await File('${directory.path}/app_logs.txt').create();
      final logger = AppLogger.forTesting(logFile: file);
      final receipt = <String>[];
      logger.installSessionSink(receipt.add);
      addTearDown(() async {
        await logger.waitForPendingWrites();
        await directory.delete(recursive: true);
      });

      logger.restoreSettings(preferences);

      expect(logger.settings.troubleshootingEnabled, isFalse);
      expect(
        receipt,
        contains(
          allOf(
            contains('event=settings.logging_mode.degraded'),
            contains('phase=startup_load'),
            contains('errorType='),
          ),
        ),
      );
      expect(receipt.join(), isNot(contains('synthetic_private_content')));
      await logger.waitForPendingWrites();
      expect(
        await file.readAsString(),
        contains('event=settings.logging_mode.degraded'),
      );
    },
  );
  setUpAll(() async {
    await Directory('build/logger-coldstart').create(recursive: true);
  });
  test(
    'startup reaches runApp boundary while store open takes 3 seconds',
    () async {
      final directory = await Directory(
        'build/logger-coldstart',
      ).createTemp('store-');
      final file = await File('${directory.path}/app_logs.txt').create();
      final open = Completer<void>();
      final store = _SlowFile(file, open.future);
      final logger = AppLogger.forTesting(logFile: store, initialized: false);
      final startup = StartupWaitController();
      addTearDown(startup.dispose);
      addTearDown(() async {
        if (!open.isCompleted) open.complete();
        await logger.init();
        await logger.waitForPendingWrites();
        await directory.delete(recursive: true);
      });
      logger.info('coldstart_before');
      final clock = Stopwatch()..start();
      var reachedRunApp = false;
      final boot = startup.wait('logger', logger.start).then((_) {
        clock.stop();
        reachedRunApp = true;
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(reachedRunApp, isTrue, reason: 'store open must not gate runApp');
      final admissionMs = clock.elapsedMilliseconds;
      expect(admissionMs, lessThan(500));
      logger.info('coldstart_during');
      // The measured open starts here; the delay before it depends on load.
      await store.firstOpen;
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(await file.readAsString(), isEmpty);
      open.complete();
      await boot;
      await logger.init();
      logger.info('coldstart_after');
      await logger.waitForPendingWrites();
      final lines = (await file.readAsLines())
          .where((line) => line.contains('coldstart_'))
          .toList();
      expect(lines, hasLength(3));
      expect(lines[0], contains('coldstart_before'));
      expect(lines[1], contains('coldstart_during'));
      expect(lines[2], contains('coldstart_after'));
      expect(store.opens, 1);
      final observation = (await file.readAsLines()).singleWhere(
        (line) => line.contains('event=performance.logger_storage.observed'),
      );
      final fileOpenMs = int.parse(
        RegExp(r'fileOpenMs=(\d+)').firstMatch(observation)!.group(1)!,
      );
      expect(fileOpenMs, greaterThanOrEqualTo(3000));
      debugPrint(
        'slow store >=3000ms; runApp boundary ${admissionMs}ms; 3/3 events in order',
      );
    },
  );
  test(
    'failed admission reports metadata and retry retains buffered entries',
    () async {
      final directory = await Directory(
        'build/logger-coldstart',
      ).createTemp('retry-');
      final file = await File('${directory.path}/app_logs.txt').create();
      final store = _SlowFile(file, Future.value())..failFirstOpen = true;
      final logger = AppLogger.forTesting(logFile: store, initialized: false);
      final receipt = <String>[];
      logger.installSessionSink(receipt.add);
      addTearDown(() async {
        await logger.waitForPendingWrites();
        await directory.delete(recursive: true);
      });
      logger.info('retry_before');
      await logger.init();
      expect(
        receipt,
        contains(
          allOf(
            contains('event=performance.logger_storage.degraded'),
            contains('phase=file_open'),
            contains('errorType=FileSystemException'),
          ),
        ),
      );
      expect(receipt.join(), isNot(contains('synthetic_private_content')));
      await logger.init();
      await logger.waitForPendingWrites();
      final content = await file.readAsString();
      expect(store.opens, 2);
      expect(content, contains('retry_before'));
      expect(content, contains('event=performance.logger_storage.degraded'));
      expect(content, contains('event=performance.logger_storage.observed'));
      expect(content, isNot(contains('synthetic_private_content')));
    },
  );

  for (final fail in [false, true]) {
    test('export joins pending storage (failure=$fail)', () async {
      final directory = await Directory(
        'build/logger-coldstart',
      ).createTemp('export-');
      final file = await File('${directory.path}/app_logs.txt').create();
      final open = Completer<void>();
      final store = _SlowFile(file, open.future)..failFirstOpen = fail;
      final logger = AppLogger.forTesting(logFile: store, initialized: false);
      final receipt = <String>[];
      logger.installSessionSink(receipt.add);
      final originalPicker = FilePickerPlatform.instance;
      final destination = File('${directory.path}/export.txt');
      FilePickerPlatform.instance = _ExportPicker(destination.path);
      addTearDown(() async {
        if (!open.isCompleted) open.complete();
        await logger.waitForPendingWrites();
        FilePickerPlatform.instance = originalPicker;
        await directory.delete(recursive: true);
      });
      await logger.start();
      logger.event(LogEvents.performanceLoggerStorageObserved);
      final export = logger.exportLogsWithOutcome(
        mode: LogExportMode.metadataOnly,
      );
      var exportSettled = false;
      unawaited(
        export
            .whenComplete(() => exportSettled = true)
            .then<void>((_) {}, onError: (Object _) {}),
      );
      final outcome = fail
          ? expectLater(
              export,
              throwsA(
                predicate<Object>(
                  (error) =>
                      error.toString() ==
                      'Exception: No logs available to export',
                ),
              ),
            )
          : expectLater(export, completion(isTrue));
      // Admission takes the history lock on a worker first, so its distance to
      // the file depends on machine load. Then time for a wrong early read.
      await store.firstOpen;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final opensBeforeAdmission = store.opens;
      final settledBeforeAdmission = exportSettled;
      final exportedBeforeAdmission = await destination.exists();
      open.complete();
      await outcome;
      expect(
        settledBeforeAdmission,
        isFalse,
        reason: 'export must wait for storage admission',
      );
      expect(store.earlyReads, 0, reason: 'only admission may read');
      expect(
        opensBeforeAdmission,
        1,
        reason: 'export must join admission before file I/O',
      );
      expect(exportedBeforeAdmission, isFalse);
      if (fail) {
        expect(
          receipt,
          contains(
            allOf(
              contains('event=performance.logger_storage.degraded'),
              contains('errorType=FileSystemException'),
            ),
          ),
        );
        expect(await destination.exists(), isFalse);
      } else {
        expect(
          await destination.readAsString(),
          contains('event=performance.logger_storage.observed'),
        );
      }
    });
  }

  test(
    'settings delivered during admission govern buffered writes and reads join storage',
    () async {
      final directory = await Directory(
        'build/logger-coldstart',
      ).createTemp('settings-');
      final file = await File('${directory.path}/app_logs.txt').create();
      final open = Completer<void>();
      final store = _SlowFile(file, open.future);
      final logger = AppLogger.forTesting(logFile: store, initialized: false);
      addTearDown(() async {
        if (!open.isCompleted) open.complete();
        await logger.waitForPendingWrites();
        await directory.delete(recursive: true);
      });
      await logger.start();
      logger.info('muted_buffered_info');
      logger.error('retained_buffered_error');
      logger.updateSettings(const LogSettings(loggingEnabled: false));
      var readCompleted = false;
      final content = logger.getLogContent().then((content) {
        readCompleted = true;
        return content;
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(readCompleted, isFalse);
      open.complete();
      final result = await content;
      expect(result, contains('retained_buffered_error'));
      expect(result, isNot(contains('muted_buffered_info')));
      expect(logger.settings.loggingEnabled, isFalse);
    },
  );

  test(
    'unreadable preferences degrade settings without closing the logger',
    () async {
      final previousStore = SharedPreferencesStorePlatform.instance;
      SharedPreferences.resetStatic();
      SharedPreferencesStorePlatform.instance = _UnreadablePreferencesStore();
      final directory = await Directory(
        'build/logger-coldstart',
      ).createTemp('unreadable-settings-');
      final file = await File('${directory.path}/app_logs.txt').create();
      final logger = AppLogger.forTesting(
        logFile: file,
        initialized: false,
        loadsSettings: true,
      );
      final receipt = <String>[];
      logger.installSessionSink(receipt.add);
      final originalPicker = FilePickerPlatform.instance;
      final destination = File('${directory.path}/export.txt');
      FilePickerPlatform.instance = _ExportPicker(destination.path);
      addTearDown(() async {
        await logger.waitForPendingWrites();
        FilePickerPlatform.instance = originalPicker;
        SharedPreferencesStorePlatform.instance = previousStore;
        SharedPreferences.resetStatic();
        await directory.delete(recursive: true);
      });

      await logger.init();

      expect(logger.settings.troubleshootingEnabled, isFalse);
      expect(logger.settings.analyticsEnabled, isFalse);
      expect(logger.settings.debugEnabled, isFalse);
      await expectLater(
        logger.exportLogsWithOutcome(mode: LogExportMode.metadataOnly),
        completion(isTrue),
      );
      await logger.waitForPendingWrites();
      final history = await file.readAsString();
      expect(
        RegExp(r'event=settings\.logging_mode\.degraded ').allMatches(history),
        hasLength(1),
      );
      expect(
        history,
        contains(
          RegExp(
            r'event=settings\.logging_mode\.degraded '
            r'[^\n]*phase=startup_load [^\n]*errorCode=\w',
          ),
        ),
      );
      expect(
        history,
        isNot(contains('event=performance.logger_storage.degraded')),
      );
      expect(history, contains('event=performance.logger_storage.observed'));
      expect(history, isNot(contains('synthetic_private_content')));
      expect(receipt.join(), isNot(contains('synthetic_private_content')));

      SharedPreferences.setMockInitialValues({
        'log_troubleshooting_enabled': true,
        'log_logging_enabled': true,
      });
      logger.restoreSettings(await SharedPreferences.getInstance());
      expect(logger.settings.troubleshootingEnabled, isTrue);
      expect(logger.settings.loggingEnabled, isTrue);
    },
  );
}

/// A desktop preferences file that cannot be decoded.
class _UnreadablePreferencesStore extends InMemorySharedPreferencesStore {
  _UnreadablePreferencesStore() : super.empty();

  @override
  Future<Map<String, Object>> getAll() =>
      Future.error(const FormatException('synthetic_private_content'));

  @override
  Future<Map<String, Object>> getAllWithParameters(
    GetAllParameters parameters,
  ) => Future.error(const FormatException('synthetic_private_content'));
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
