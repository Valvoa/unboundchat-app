// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_logger.dart';
import 'log_fields.dart';
import 'log_events.dart';
import 'log_settings_provider.dart';

/// Service for cleaning up old log entries based on retention settings
class LogCleanupService {
  LogCleanupService({AppLogger? logger})
    : _logger = logger ?? AppLogger.instance;

  final AppLogger _logger;

  // Timer for periodic cleanup
  Timer? _cleanupTimer;

  // The offset is optional so retained logs from older app versions still
  // participate in cleanup and statistics.
  static final _timestampPattern = RegExp(
    r'^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}'
    r'(?:[+-]\d{2}:\d{2})?)\]',
  );

  /// Initialize the cleanup service with periodic cleanup
  void initialize({Duration cleanupInterval = const Duration(hours: 6)}) {
    // Cancel any existing timer
    _cleanupTimer?.cancel();

    // Set up periodic cleanup
    _cleanupTimer = Timer.periodic(cleanupInterval, (_) {
      unawaited(
        runCleanup().catchError((Object error, StackTrace stackTrace) {
          _logger.event(
            LogEvents.storageLogCleanupDegraded,
            error: error,
            stackTrace: stackTrace,
          );
          return 0;
        }),
      );
    });

    debugPrint(
      'LogCleanupService: Initialized with ${cleanupInterval.inHours}h interval',
    );
  }

  /// Dispose of the cleanup timer
  void dispose() {
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
  }

  /// Run retention cleanup against the complete durable history.
  ///
  /// Age is the governing policy, so rotated generations are pruned alongside
  /// the active file. The size limit remains only a storage backstop.
  Future<int> runCleanup() async {
    try {
      final settings = await _loadSettings();
      if (!settings.retentionPeriod.shouldCleanup) {
        debugPrint(
          'LogCleanupService: Retention set to forever, skipping cleanup',
        );
        return 0;
      }

      final removedCount = await _logger.runSerializedLogHistoryOperation((
        activeFile,
        generations,
      ) async {
        var removedCount = 0;
        var foundFile = false;
        final cutoffDate = settings.retentionPeriod.cutoffDate;

        for (final file in [...generations, activeFile]) {
          try {
            // Read directly: exists() treats a damaged generation slot (such as
            // a directory) as absent and would hide its failure indefinitely.
            if (await FileSystemEntity.type(file.path) ==
                FileSystemEntityType.notFound) {
              continue;
            }
            final bytes = await file.readAsBytes();
            foundFile = true;
            String content;
            try {
              content = utf8.decode(bytes);
            } on FormatException catch (error) {
              _logger.event(
                LogEvents.storageLogCleanupDegraded,
                fields: {
                  'errorCode': LogValue.errorCode(
                    stableDiagnosticErrorCode(error, 'storage'),
                  ),
                },
                error: error,
                localOnly: true,
                releaseVisible: true,
              );
              content = utf8.decode(bytes, allowMalformed: true);
            }
            final isActive = file.path == activeFile.path;
            if (content.isEmpty) {
              if (!isActive) await file.delete();
              continue;
            }

            final result = await _filterLogsByDateInWorker(content, cutoffDate);
            if (result.removedCount == 0) continue;

            if (!isActive && result.filteredContent.isEmpty) {
              await file.delete();
            } else {
              await file.writeAsString(result.filteredContent);
            }
            removedCount += result.removedCount;
          } catch (error) {
            _logger.event(
              LogEvents.storageLogCleanupDegraded,
              fields: {
                'errorCode': LogValue.errorCode(
                  stableDiagnosticErrorCode(error, 'storage'),
                ),
              },
              error: error,
              localOnly: true,
              releaseVisible: true,
            );
          }
        }

        if (!foundFile) {
          debugPrint('LogCleanupService: No log file found');
        } else if (removedCount > 0) {
          debugPrint(
            'LogCleanupService: Removed $removedCount old log entries',
          );
        } else {
          debugPrint('LogCleanupService: No old entries to remove');
        }
        return removedCount;
      });

      await LogSettingsNotifier.setLastCleanup(DateTime.now());
      return removedCount;
    } catch (e) {
      _logger.event(
        LogEvents.storageLogCleanupDegraded,
        fields: {
          'errorCode': LogValue.errorCode(
            stableDiagnosticErrorCode(e, 'storage'),
          ),
        },
        error: e,
        localOnly: true,
        releaseVisible: true,
      );
      return 0;
    }
  }

  /// Load settings from SharedPreferences
  Future<LogSettings> _loadSettings() async {
    // We can't use Riverpod here, so load directly from SharedPreferences
    final prefs = await SharedPreferences.getInstance();

    final retentionIndex =
        prefs.getInt('log_retention_period') ??
        LogRetentionPeriod.defaultPeriod.index;

    return LogSettings(
      retentionPeriod:
          LogRetentionPeriod.values[retentionIndex.clamp(
            0,
            LogRetentionPeriod.values.length - 1,
          )],
    );
  }

  /// Runs [_filterLogsByDate] in a worker isolate so multi-MiB histories do
  /// not stall the UI isolate. Static so the closure captures only its
  /// arguments, never the service with its timer and logger.
  static Future<_FilterResult> _filterLogsByDateInWorker(
    String content,
    DateTime cutoffDate,
  ) {
    return Isolate.run(() => _filterLogsByDate(content, cutoffDate));
  }

  /// Filter log content by date, keeping only entries newer than cutoff
  static _FilterResult _filterLogsByDate(String content, DateTime cutoffDate) {
    final lines = content.split('\n');
    final filteredLines = <String>[];
    int removedCount = 0;

    DateTime? currentEntryDate;
    final currentEntry = <String>[];

    for (final line in lines) {
      final match = _timestampPattern.firstMatch(line);

      if (match != null) {
        // This is a new log entry, process the previous one
        if (currentEntry.isNotEmpty) {
          if (currentEntryDate != null &&
              currentEntryDate.isAfter(cutoffDate)) {
            filteredLines.addAll(currentEntry);
          } else if (currentEntryDate != null) {
            removedCount++;
          }
        }

        // Start new entry
        currentEntry.clear();
        currentEntry.add(line);

        // The timestamp regex guarantees the shape consumed by the parser.
        currentEntryDate = _parseTimestamp(match.group(1)!);
      } else {
        // Continuation of previous entry (stack trace, etc.)
        currentEntry.add(line);
      }
    }

    // Process last entry
    if (currentEntry.isNotEmpty) {
      if (currentEntryDate != null && currentEntryDate.isAfter(cutoffDate)) {
        filteredLines.addAll(currentEntry);
      } else if (currentEntryDate != null) {
        removedCount++;
      }
    }

    return _FilterResult(
      filteredContent: filteredLines.join('\n'),
      removedCount: removedCount,
    );
  }

  /// Parse current offset-bearing and legacy local timestamps.
  static DateTime _parseTimestamp(String timestamp) {
    return DateTime.parse(timestamp.replaceFirst(' ', 'T'));
  }

  /// Runs [_scanEntries] in a worker isolate; see [_filterLogsByDateInWorker].
  static Future<_EntryScan> _scanEntriesInWorker(String content) {
    return Isolate.run(() => _scanEntries(content));
  }

  /// Count entries and find the oldest and newest timestamp in one file.
  static _EntryScan _scanEntries(String content) {
    var entryCount = 0;
    DateTime? oldest;
    DateTime? newest;
    for (final line in content.split('\n')) {
      final match = _timestampPattern.firstMatch(line);
      if (match == null) continue;
      entryCount++;
      final date = _parseTimestamp(match.group(1)!);
      if (oldest == null || date.isBefore(oldest)) oldest = date;
      if (newest == null || date.isAfter(newest)) newest = date;
    }
    return (entryCount: entryCount, oldest: oldest, newest: newest);
  }

  /// Get statistics about log file
  Future<LogStats> getLogStats() async {
    try {
      return await _logger.runSerializedLogHistoryOperation((
        activeFile,
        generations,
      ) async {
        var activeFileSize = 0;
        var activeEntryCount = 0;
        var archivedFileSize = 0;
        var archivedEntryCount = 0;
        var archivedFileCount = 0;
        DateTime? oldest;
        DateTime? newest;

        for (final file in [...generations, activeFile]) {
          if (!await file.exists()) continue;

          final stat = await file.stat();
          final isActive = file.path == activeFile.path;
          if (isActive) {
            activeFileSize = stat.size;
          } else {
            archivedFileSize += stat.size;
            archivedFileCount++;
          }

          final scan = await _scanEntriesInWorker(await file.readAsString());
          if (isActive) {
            activeEntryCount = scan.entryCount;
          } else {
            archivedEntryCount += scan.entryCount;
          }

          final fileOldest = scan.oldest;
          if (fileOldest != null &&
              (oldest == null || fileOldest.isBefore(oldest))) {
            oldest = fileOldest;
          }
          final fileNewest = scan.newest;
          if (fileNewest != null &&
              (newest == null || fileNewest.isAfter(newest))) {
            newest = fileNewest;
          }
        }

        return LogStats(
          fileSize: activeFileSize + archivedFileSize,
          entryCount: activeEntryCount + archivedEntryCount,
          activeFileSize: activeFileSize,
          activeEntryCount: activeEntryCount,
          archivedFileSize: archivedFileSize,
          archivedEntryCount: archivedEntryCount,
          archivedFileCount: archivedFileCount,
          oldestEntry: oldest,
          newestEntry: newest,
        );
      });
    } catch (e) {
      debugPrint(
        'LogCleanupService: stats failed (errorType=${e.runtimeType})',
      );
      return LogStats.empty();
    }
  }
}

/// Result of filtering logs
class _FilterResult {
  final String filteredContent;
  final int removedCount;

  _FilterResult({required this.filteredContent, required this.removedCount});
}

/// Entry count and timestamp range of one log file.
typedef _EntryScan = ({int entryCount, DateTime? oldest, DateTime? newest});

/// Log file statistics
class LogStats {
  final int fileSize;
  final int entryCount;
  final int activeFileSize;
  final int activeEntryCount;
  final int archivedFileSize;
  final int archivedEntryCount;
  final int archivedFileCount;
  final DateTime? oldestEntry;
  final DateTime? newestEntry;

  LogStats({
    required this.fileSize,
    required this.entryCount,
    required this.activeFileSize,
    required this.activeEntryCount,
    required this.archivedFileSize,
    required this.archivedEntryCount,
    required this.archivedFileCount,
    this.oldestEntry,
    this.newestEntry,
  });

  factory LogStats.empty() => LogStats(
    fileSize: 0,
    entryCount: 0,
    activeFileSize: 0,
    activeEntryCount: 0,
    archivedFileSize: 0,
    archivedEntryCount: 0,
    archivedFileCount: 0,
  );

  String get fileSizeFormatted => formatFileSize(fileSize);

  static String formatFileSize(int size) {
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) {
      return '${(size / 1024).toStringAsFixed(1)} KB';
    }
    return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

/// Provider for [LogCleanupService]. The cleanup timer is cancelled when
/// the container is disposed. main.dart reads the provider eagerly via
/// container.read in the boot fire-and-forget call so the
/// periodic timer is wired up before any other initialization.
final logCleanupServiceProvider = Provider<LogCleanupService>((ref) {
  final service = LogCleanupService();
  ref.onDispose(service.dispose);
  return service;
});
