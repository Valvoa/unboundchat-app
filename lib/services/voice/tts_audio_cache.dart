// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/app_directories.dart';
import '../../core/utils/log_ref.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// LRU-evicting cache for TTS-generated WAV files.
///
/// Files are stored in `<appData>/tts_cache/` keyed by message ID
/// and a content hash so edits invalidate the cache entry.
class TtsAudioCache {
  TtsAudioCache({this.identity = const LocalDataIdentity.guest()});

  final LocalDataIdentity identity;

  static const int _maxCacheBytes = 100 * 1024 * 1024; // 100 MB

  Directory? _cacheDir;

  Future<Directory> _getCacheDir() async {
    if (_cacheDir != null) return _cacheDir!;
    final appDir = await AppDirectories.getAppDataDirectory();
    _cacheDir = identity.isGuest
        ? Directory(p.join(appDir.path, 'tts_cache'))
        : Directory(
            p.join(appDir.path, 'tts_cache', 'accounts', identity.namespace),
          );
    if (!await _cacheDir!.exists()) {
      await _cacheDir!.create(recursive: true);
    }
    return _cacheDir!;
  }

  String _cacheKey(int messageId, String content) {
    final contentHash = sha256
        .convert(utf8.encode(content))
        .toString()
        .substring(0, 16);
    return 'tts_${messageId}_$contentHash.wav';
  }

  /// Returns the cached WAV file path if it exists, or null.
  Future<String?> getCachedPath(int messageId, String content) async {
    final dir = await _getCacheDir();
    final file = File(p.join(dir.path, _cacheKey(messageId, content)));
    if (await file.exists()) {
      // Touch modification time for LRU tracking
      try {
        await file.setLastModified(DateTime.now());
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.uiSpeechCacheTouchTrace,
          fields: {'messageRef': LogValue.ref(LogRef.rowId(messageId))},
          error: error,
          stackTrace: stackTrace,
        );
        // LRU mtime update is best-effort.
      }
      AppLogger.instance.event(
        LogEvents.uiSpeechCacheTrace,
        fields: {
          'phase': LogValue.token('hit'),
          'messageRef': LogValue.ref(LogRef.rowId(messageId)),
        },
      );
      return file.path;
    }
    return null;
  }

  /// Store WAV bytes in the cache and trigger LRU eviction.
  Future<String> store(
    int messageId,
    String content,
    Uint8List wavBytes,
  ) async {
    final dir = await _getCacheDir();
    final file = File(p.join(dir.path, _cacheKey(messageId, content)));
    await file.writeAsBytes(wavBytes);
    AppLogger.instance.event(
      LogEvents.uiSpeechCacheStoreOk,
      fields: {
        'messageRef': LogValue.ref(LogRef.rowId(messageId)),
        'audioBytes': LogValue.count(wavBytes.length),
      },
    );
    // The caller owns this complete write lifetime, including eviction.
    // Partition closure must not leave detached preference/file I/O behind.
    await _evict();
    return file.path;
  }

  Future<void> _evict() async {
    try {
      final dir = await _getCacheDir();
      final files = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.wav'))
          .cast<File>()
          .toList();

      if (files.isEmpty) return;

      // Sort oldest first by modification time
      final stats = <File, FileStat>{};
      int totalBytes = 0;
      for (final f in files) {
        final stat = await f.stat();
        stats[f] = stat;
        totalBytes += stat.size;
      }

      if (totalBytes <= _maxCacheBytes) return;

      files.sort((a, b) => stats[a]!.modified.compareTo(stats[b]!.modified));

      int removed = 0;
      for (final f in files) {
        if (totalBytes <= _maxCacheBytes) break;
        try {
          await f.delete();
          totalBytes -= stats[f]!.size;
          removed++;
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.uiSpeechCacheEvictDegraded,
            error: error,
            stackTrace: stackTrace,
          );
          // Cache eviction is best-effort; the next cleanup will retry.
        }
      }

      AppLogger.instance.event(
        LogEvents.uiSpeechCacheEvictOk,
        fields: {
          'removedCount': LogValue.count(removed),
          'remainingBytes': LogValue.count(totalBytes),
        },
      );
    } catch (e) {
      AppLogger.instance.event(LogEvents.uiSpeechCacheEvictDegraded, error: e);
    }
  }
}

final ttsAudioCacheProvider = Provider<TtsAudioCache>((ref) {
  return TtsAudioCache(identity: ref.watch(localDataIdentityProvider));
});
