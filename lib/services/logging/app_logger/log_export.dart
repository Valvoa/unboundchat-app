// SPDX-License-Identifier: MIT
part of '../app_logger.dart';

/// Runs a log export computation and returns its result.
typedef LogExportWorkRunner =
    Future<R> Function<R>(FutureOr<R> Function() work);

Future<R> _runLogExportWorkInIsolate<R>(FutureOr<R> Function() work) =>
    Isolate.run(work);

/// Test seam used to observe or inline log export work.
@visibleForTesting
LogExportWorkRunner logExportWorkRunnerForTesting = _runLogExportWorkInIsolate;

/// Restores [logExportWorkRunnerForTesting] to the production isolate runner.
@visibleForTesting
void resetLogExportWorkRunnerForTesting() {
  logExportWorkRunnerForTesting = _runLogExportWorkInIsolate;
}

// Redacting a multi-MiB history takes seconds; keep it off the UI isolate.
// Each worker closure captures only its String argument.
Future<String> _sanitizeLogTextInWorker(String text) =>
    logExportWorkRunnerForTesting<String>(() => _sanitizeLogText(text));

Future<String> _projectSupportLogMetadataInWorker(String content) =>
    logExportWorkRunnerForTesting<String>(
      () => AppLogger.projectSupportLogMetadata(content),
    );

Future<String> _getLogContent(AppLogger logger, {int? tailChars}) {
  return logger.runSerializedLogFileOperation((_) async {
    final history = await _readHistoryContent(logger, tailChars: tailChars);
    final pendingFailure = logger._pendingAppendFailure;
    final content = pendingFailure == null
        ? history.content
        : '${history.content}\n$pendingFailure';
    if (content.trim().isEmpty) return 'No logs available';
    // Bound from the NEWEST end. A diagnostic export that drops the most
    // recent entries is worse than useless: it is the incident being reported.
    final sanitized = await _sanitizeLogTextInWorker(_tail(content, tailChars));
    return history.safetyLimited
        ? '${AppLogger._exportSafetyLimitMarker}$sanitized'
        : sanitized;
  });
}

Future<String> _getSupportLogContent(AppLogger logger) async {
  return _projectSupportLogMetadataInWorker(await logger.getLogContent());
}

Future<T> _runSerializedLogFileOperation<T>(
  AppLogger logger,
  Future<T> Function(File logFile) operation, {
  Object? unavailableError,
}) {
  final admission = logger._storageInitialization;
  if (!logger._initialized && admission != null) {
    return admission.then(
      (_) => _runSerializedLogFileOperation(
        logger,
        operation,
        unavailableError: unavailableError,
      ),
    );
  }
  final logFile = logger._logFile;
  if (logFile == null || !logger._initialized) {
    return Future<T>.error(
      unavailableError ?? StateError('Logger is not initialized'),
    );
  }

  logger._sealPendingEntries();
  final previousOperation = logger._writeQueue;
  final completer = Completer<T>();
  logger._writeQueue = () async {
    if (previousOperation != null) {
      try {
        await previousOperation;
        // ignore: empty_catches
      } catch (_) {
        // The earlier operation reported its own failure.
      }
    }
    try {
      final result = await _withLogHistoryLock(logger, logFile, () async {
        final result = await operation(logFile);
        logger._currentLogSizeBytes = await logFile.exists()
            ? await logFile.length()
            : 0;
        return result;
      });
      completer.complete(result);
    } catch (error, stackTrace) {
      logger.event(
        LogEvents.storageLogCleanupDegraded,
        fields: {
          'errorCode': LogValue.errorCode(
            stableDiagnosticErrorCode(error, 'storage'),
          ),
        },
        error: error,
      );
      completer.completeError(error, stackTrace);
    }
  }();
  return completer.future;
}

Future<T> _runSerializedLogHistoryOperation<T>(
  AppLogger logger,
  Future<T> Function(File activeFile, List<File> generations) operation,
) {
  return logger.runSerializedLogFileOperation((activeFile) {
    final generations = [
      for (var index = AppLogger._logGenerations; index >= 1; index--)
        File('${activeFile.path}.$index'),
    ];
    return operation(activeFile, generations);
  });
}

Future<bool> _exportLogs(
  AppLogger logger, {
  LogExportMode mode = LogExportMode.fullDiagnostic,
  Rect? sharePositionOrigin,
}) async {
  // Join storage admission and preceding writes before checking availability.
  // Storage initialization owns failure diagnostics; preserve the export error.
  final available = await _runSerializedLogFileOperation(
    logger,
    (file) => file.exists(),
    unavailableError: Exception('No logs available to export'),
  );
  if (!available) {
    throw Exception('No logs available to export');
  }

  final timestamp = DateFormat('yyyyMMdd_HHmmss').format(DateTime.now());
  final fileName = 'chatapp_logs_$timestamp.txt';

  final exportedAt = DateTime.now().toUtc();
  final header = mode == LogExportMode.fullDiagnostic
      ? _buildExportHeader(
          mode: mode,
          exportedAt: exportedAt,
          metadata: await _collectFullDiagnosticExportMetadata(logger),
        )
      : _buildExportHeader(mode: mode, exportedAt: exportedAt);

  final logContent = mode == LogExportMode.fullDiagnostic
      ? await logger.getLogContent()
      : await logger.getSupportLogContent();
  // Full diagnostic only: the metadata projection is a fixed schema that
  // must not gain free-form lines.
  final sources = mode == LogExportMode.fullDiagnostic
      ? '${await logger.describeLogSources()}\n'
      : '';
  final exportContent = _sanitizeLogText(header + sources) + logContent;

  // On desktop, use file picker to let user choose save location
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    final savePath = await NativeDialogScope.run(
      () => FilePicker.saveFile(
        dialogTitle: 'Save Debug Log',
        fileName: fileName,
        type: FileType.custom,
        allowedExtensions: ['txt'],
      ),
    );

    if (savePath != null) {
      final file = File(savePath);
      await file.writeAsString(exportContent);
      return true;
    }
    return false;
  } else {
    // On mobile, use share dialog
    final dir = await getTemporaryDirectory();
    final exportFile = File('${dir.path}/$fileName');
    await exportFile.writeAsString(exportContent);

    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(exportFile.path)],
        subject: 'ChatApp Debug Log',
        sharePositionOrigin: sharePositionOrigin,
      ),
    );
    return true;
  }
}

/// Read the durable history, oldest generation first.
///
/// A caller-requested tail reads only the newest bytes needed for that view.
/// An unbounded read returns every retained byte unless the separate
/// pathological-history safety ceiling binds.
Future<({String content, bool safetyLimited})> _readHistoryContent(
  AppLogger logger, {
  int? tailChars,
}) async {
  final logFile = logger._logFile;
  if (logFile == null) return (content: '', safetyLimited: false);
  if (tailChars != null && tailChars < 0) {
    throw ArgumentError.value(tailChars, 'tailChars', 'must not be negative');
  }

  final files = [
    for (var index = AppLogger._logGenerations; index >= 1; index--)
      File('${logFile.path}.$index'),
    logFile,
  ];
  final sources = <({File file, int size})>[];
  var totalBytes = 0;
  for (final file in files) {
    if (!await file.exists()) continue;
    final size = await file.length();
    sources.add((file: file, size: size));
    totalBytes += size;
  }

  final requestedBytes = tailChars == null ? null : tailChars * 4;
  final byteLimit =
      requestedBytes == null || requestedBytes > logger._maxExportSizeBytes
      ? logger._maxExportSizeBytes
      : requestedBytes;
  var remainingBytes = byteLimit;
  var oldestChunkStartsMidFile = false;
  final newestFirst = <String>[];
  for (final source in sources.reversed) {
    if (remainingBytes <= 0) break;
    final bytesToRead = source.size < remainingBytes
        ? source.size
        : remainingBytes;
    final start = source.size - bytesToRead;
    if (start > 0) oldestChunkStartsMidFile = true;
    newestFirst.add(await _readLogFileRange(source.file, start, source.size));
    remainingBytes -= bytesToRead;
  }

  final safetyLimited = tailChars == null && totalBytes > byteLimit;
  var content = newestFirst.reversed.join('\n');
  if (safetyLimited && oldestChunkStartsMidFile) {
    final firstCompleteEntry = content.indexOf('\n[');
    if (firstCompleteEntry >= 0) {
      content = content.substring(firstCompleteEntry + 1);
    }
  }

  return (content: content, safetyLimited: safetyLimited);
}

Future<String> _readLogFileRange(File file, int start, int end) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in file.openRead(start, end)) {
    bytes.add(chunk);
  }
  return utf8.decode(bytes.takeBytes(), allowMalformed: true);
}

/// Keep the newest [maxChars] characters, trimmed to an entry boundary.
String _tail(String content, int? maxChars) {
  if (maxChars == null || content.length <= maxChars) return content;
  final tail = content.substring(content.length - maxChars);
  final firstEntry = tail.indexOf('\n[');
  return firstEntry < 0 ? tail : tail.substring(firstEntry + 1);
}

String _buildExportHeader({
  required LogExportMode mode,
  required DateTime exportedAt,
  ({
    String appVersion,
    String buildNumber,
    String platform,
    String deviceModel,
    String osVersion,
    String sessionId,
  })?
  metadata,
}) {
  if (mode == LogExportMode.metadataOnly) {
    return '''
=== UnboundChat Diagnostic Metadata ===
Exported: ${exportedAt.toUtc().toIso8601String()}
Contents: metadata only - timestamps, levels, categories and error types.
=======================================

''';
  }

  final values = metadata!;
  return '''
=== UnboundChat Diagnostic Log ===
Exported: ${exportedAt.toUtc().toIso8601String()}
App version: ${values.appVersion}
Build number: ${values.buildNumber}
Platform: ${values.platform}
Device model: ${values.deviceModel}
OS version: ${values.osVersion}
Session: ${values.sessionId}
Contents: redacted diagnostics - event messages, error detail, and stack
frames. Credentials, tokens, email addresses and account paths are stripped
automatically. Your conversations, prompts and file contents are never logged.
==================================

''';
}

Future<
  ({
    String appVersion,
    String buildNumber,
    String platform,
    String deviceModel,
    String osVersion,
    String sessionId,
  })
>
_collectFullDiagnosticExportMetadata(AppLogger logger) async {
  var appVersion = 'unknown';
  var buildNumber = 'unknown';
  try {
    final packageInfo = await PackageInfo.fromPlatform();
    appVersion = packageInfo.version;
    buildNumber = packageInfo.buildNumber;
  } catch (error) {
    debugPrint(
      'Failed to collect export app version '
      '(errorType=${error.runtimeType})',
    );
  }

  var deviceModel = 'unknown';
  var osVersion = 'unknown';
  try {
    final deviceInfo = DeviceInfoPlugin();
    if (Platform.isAndroid) {
      final info = await deviceInfo.androidInfo;
      deviceModel = '${info.brand} ${info.model}';
      osVersion =
          'Android ${info.version.release} (SDK ${info.version.sdkInt})';
    } else if (Platform.isIOS) {
      final info = await deviceInfo.iosInfo;
      deviceModel = info.model;
      osVersion = '${info.systemName} ${info.systemVersion}';
    } else if (Platform.isWindows) {
      final info = await deviceInfo.windowsInfo;
      deviceModel = info.productName;
      osVersion = 'Windows ${info.displayVersion}';
    } else if (Platform.isMacOS) {
      final info = await deviceInfo.macOsInfo;
      deviceModel = info.model;
      osVersion = 'macOS ${info.osRelease}';
    } else if (Platform.isLinux) {
      final info = await deviceInfo.linuxInfo;
      deviceModel = info.prettyName;
      osVersion = info.versionId ?? 'unknown';
    }
  } catch (error) {
    debugPrint(
      'Failed to collect export device info '
      '(errorType=${error.runtimeType})',
    );
  }

  return (
    appVersion: appVersion,
    buildNumber: buildNumber,
    platform: Platform.operatingSystem,
    deviceModel: deviceModel,
    osVersion: osVersion,
    sessionId: logger._sessionId ?? 'unknown',
  );
}

Future<void> _drainLogEntries(
  AppLogger logger,
  Future<void>? previousWrite,
  _LogWriteBatch batch,
) async {
  if (previousWrite != null) {
    try {
      await previousWrite;
      // ignore: empty_catches
    } catch (_) {
      // The earlier operation reported its own failure.
    }
  } else {
    // Allow synchronous bursts to coalesce without one Future per entry.
    await Future<void>.value();
  }
  if (identical(logger._pendingBatch, batch)) logger._sealPendingEntries();
  logger._queuedBatches.remove(batch);
  final entries = batch.entries;
  logger._queuedBytes -= entries.fold(0, (sum, entry) => sum + entry.bytes);
  // Keep one content-free receipt when the disk itself cannot accept it.
  // Reads include it immediately; the next append makes it durable.
  final previousFailure = logger._pendingAppendFailure;
  logger._pendingAppendFailure = null;
  if (previousFailure != null) {
    entries.addFirst((text: previousFailure, bytes: 0, terminal: true));
  }
  if (batch.dropped > 0) {
    entries.add((
      text: _historyDegradationEntry(
        _LogHistoryDegradationPhase.pendingOverflow,
        entriesDropped: batch.dropped,
        terminalEntriesDropped: batch.terminalDropped,
      ),
      bytes: 0,
      terminal: false,
    ));
  }

  try {
    await _withLogHistoryLock(logger, logger._logFile!, () async {
      // Another engine may have appended, cleared or rotated since our turn.
      final stat = await logger._logFile!.stat();
      logger._currentLogSizeBytes = stat.type == FileSystemEntityType.notFound
          ? 0
          : stat.size;
      // Never append a coalesced burst as one oversized segment. Rotate
      // before the next bounded append, keeping complete records together.
      while (entries.isNotEmpty) {
        final buffer = StringBuffer();
        var size = 0;
        final appendLimit = logger._maxLogSizeBytes < AppLogger._maxAppendBytes
            ? logger._maxLogSizeBytes
            : AppLogger._maxAppendBytes;
        while (entries.isNotEmpty) {
          final next = entries.first;
          final bytes = utf8.encode('${next.text}\n').length;
          if (size > 0 && size + bytes > appendLimit) break;
          entries.removeFirst();
          buffer.writeln(next.text);
          size += bytes;
        }
        if (logger._currentLogSizeBytes > 0 &&
            logger._currentLogSizeBytes + size > logger._maxLogSizeBytes) {
          await logger._rollGenerations();
        }
        await logger._logFile!.writeAsBytes(
          utf8.encode(buffer.toString()),
          mode: FileMode.append,
        );
        logger._currentLogSizeBytes += size;
      }
    });
  } catch (error) {
    // A file failure cannot safely report back into the same write queue.
    // The session sink and console remain observable without recursion.
    final entry = _historyDegradationEntry(
      _LogHistoryDegradationPhase.append,
      error: error,
    );
    logger._pendingAppendFailure = entry;
    debugPrint(entry);
    logger._writeSessionMetadata(entry);
  }
}

enum _LogHistoryDegradationPhase { pendingOverflow, append }

String _historyDegradationEntry(
  _LogHistoryDegradationPhase phase, {
  int entriesDropped = 0,
  int terminalEntriesDropped = 0,
  Object? error,
}) {
  final fields = <String, LogValue>{
    'phase': LogValue.name(phase),
    if (entriesDropped > 0) 'entriesDropped': LogValue.count(entriesDropped),
    if (terminalEntriesDropped > 0)
      'terminalEntriesDropped': LogValue.count(terminalEntriesDropped),
    if (error != null) ...{
      'errorType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(
        stableDiagnosticErrorCode(error, 'storage'),
      ),
    },
  };
  return _formatEntry(
    LogEvents.storageLogCleanupDegraded.level,
    'event=${LogEvents.storageLogCleanupDegraded.id} '
    '${fields.entries.map((e) => '${e.key}=${e.value.encoded}').join(' ')}',
    category: LogCategory.storage,
  );
}

// A batch owns its queue position even when a later operation seals it.
final class _LogWriteBatch {
  final Queue<({String text, int bytes, bool terminal})> entries = Queue();
  int dropped = 0;
  int terminalDropped = 0;
}

/// Bytes accepted for [logger]'s file and not yet handed to an append.
int queuedLogBytes(AppLogger logger) => logger._queuedBytes;

/// [AppLogger.waitForPendingWrites] for process exit. From here on [logger]
/// releases its history lock on a worker isolate, so a stalled native close
/// cannot stop the exit deadline; the process end frees that lock.
Future<void> waitForLogWritesBeforeExit(AppLogger logger) {
  _exitDrainLoggers[logger] = true;
  return logger.waitForPendingWrites();
}

final _exitDrainLoggers = Expando<bool>('exitDrain');

// A permanent sidecar survives active-file replacement during rotation. The
// descriptor-owned lock also excludes other engines in the same Unix process;
// Dart's process-owned fcntl locks cannot provide that guarantee.
Future<T> _withLogHistoryLock<T>(
  AppLogger logger,
  File activeFile,
  Future<T> Function() operation,
) async {
  final file = File(activeFile.path);
  final parent = await file.parent.resolveSymbolicLinks();
  final name = file.uri.pathSegments.last;
  final lockFile = File('$parent/$name.lock');
  OwnedFileLock? owner;
  while (owner == null) {
    owner = await OwnedFileLock.tryAcquire(lockFile);
    if (owner == null) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
  try {
    return await operation();
  } finally {
    // Read at release time: a write already running when exit began is
    // released off the exit isolate too.
    await owner.close(offIsolate: _exitDrainLoggers[logger] ?? false);
  }
}
