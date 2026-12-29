// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';
import 'package:xml/xml_events.dart';

import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/app_directories.dart';
import '../../core/utils/log_ref.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// LRU-evicting cache for raw Mermaid SVGs from
/// mermaid.ink.
///
/// Stores the raw (unprocessed) SVG so that theme-color
/// post-processing can be re-applied on theme changes
/// without refetching.
class DiagramCacheService {
  DiagramCacheService({this.identity = const LocalDataIdentity.guest()});

  final LocalDataIdentity identity;

  static const int _maxMemoryEntries = 50;
  static const int _maxDiskFiles = 200;

  // Bound input before allocating a DOM, and bound repeated descendant walks.
  static const int maxSvgBytes = 1024 * 1024;
  static const int _maxMemoryBytes = 8 * maxSvgBytes;
  static const int _maxDiskBytes = 32 * maxSvgBytes;

  static XmlDocument parseSvg(String content) {
    if (content.length > maxSvgBytes ||
        utf8.encode(content).length > maxSvgBytes) {
      throw const FormatException('SVG byte limit exceeded');
    }
    var depth = 0;
    var events = 0;
    for (final event in parseEvents(
      content,
      validateNesting: true,
      validateDocument: true,
    )) {
      if (++events > 20000 || event is XmlDoctypeEvent) {
        throw const FormatException('SVG complexity limit exceeded');
      }
      if (event is XmlStartElementEvent) {
        if (depth + 1 > 64 || event.attributes.length > 128) {
          throw const FormatException('SVG complexity limit exceeded');
        }
        if (!event.isSelfClosing) depth++;
      } else if (event is XmlEndElementEvent) {
        depth--;
      }
    }
    final document = XmlDocument.parse(content);
    if (document.rootElement.name.local != 'svg') {
      throw const FormatException('Root element is not SVG');
    }
    return document;
  }

  final Map<String, String> _memoryCache = {};
  Directory? _diskCacheDir;
  // Cache services for different account generations may overlap in one app.
  // Join publication/eviction so settled writes honor the shared disk budget.
  static Future<void> _diskWork = Future.value();

  /// Build a cache key from theme and code.
  String _cacheKey(bool isDark, String code) {
    final input = 'mermaid:${isDark ? "dark" : "light"}:$code';
    return sha256.convert(utf8.encode(input)).toString().substring(0, 32);
  }

  Future<Directory> _getDiskCacheDir() async {
    if (_diskCacheDir != null) return _diskCacheDir!;
    final cacheDir = await AppDirectories.getCacheDirectory(identity: identity);
    _diskCacheDir = Directory(p.join(cacheDir.path, 'diagrams'));
    if (!await _diskCacheDir!.exists()) {
      await _diskCacheDir!.create(recursive: true);
    }
    // Apply byte budgets to legacy caches even before the next successful fetch.
    await _evictDisk(directory: _diskCacheDir);
    return _diskCacheDir!;
  }

  /// Get cached SVG string, checking memory first then
  /// disk.
  Future<String?> get(bool isDark, String code) async {
    final key = _cacheKey(isDark, code);

    // Check memory cache
    if (_memoryCache.containsKey(key)) {
      AppLogger.instance.event(
        LogEvents.uiDiagramCacheTrace,
        fields: {
          'action': LogValue.token('hit'),
          'tier': LogValue.token('memory'),
          'ref': LogValue.ref(LogRef.opaque(key)),
        },
      );
      final content = _memoryCache.remove(key)!;
      _memoryCache[key] = content;
      return content;
    }

    // Check disk cache
    try {
      final dir = await _getDiskCacheDir();
      final file = File(p.join(dir.path, '$key.svg'));
      if (await file.exists()) {
        String content;
        try {
          // A bounded read also protects against a file growing after stat.
          final bytes = BytesBuilder(copy: false);
          await for (final chunk in file.openRead()) {
            if (bytes.length + chunk.length > maxSvgBytes) {
              throw const FormatException('SVG byte limit exceeded');
            }
            bytes.add(chunk);
          }
          content = utf8.decode(bytes.takeBytes());
          parseSvg(content);
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.uiDiagramCacheDegraded,
            fields: {
              'action': LogValue.token('invalidate'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                AppErrorCode.diagramRenderInvalidOutput,
              ),
            },
          );
          await file.delete();
          return null;
        }
        // Promote to memory cache
        _putMemory(key, content);
        // Touch for LRU
        try {
          await file.setLastModified(DateTime.now());
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.uiDiagramCacheTouchTrace,
            fields: {'ref': LogValue.ref(LogRef.opaque(key))},
            error: error,
            stackTrace: stackTrace,
          );
          // LRU mtime update is best-effort.
        }
        AppLogger.instance.event(
          LogEvents.uiDiagramCacheTrace,
          fields: {
            'action': LogValue.token('hit'),
            'tier': LogValue.token('disk'),
            'ref': LogValue.ref(LogRef.opaque(key)),
          },
        );
        return content;
      }
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiDiagramCacheDegraded,
        fields: {
          'action': LogValue.token('read'),
          'errorRuntimeType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: e,
      );
    }

    return null;
  }

  /// Store SVG string in both memory and disk cache.
  Future<void> put(bool isDark, String code, String svgContent) async {
    try {
      parseSvg(svgContent);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.uiDiagramCacheDegraded,
        fields: {
          'action': LogValue.token('admission'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.diagramRenderInvalidOutput,
          ),
        },
      );
      return;
    }
    final key = _cacheKey(isDark, code);

    // Store in memory
    _putMemory(key, svgContent);

    // Serialize publication and eviction so settled writes honor the disk budget.
    final previous = _diskWork;
    final completed = Completer<void>();
    _diskWork = completed.future;
    await previous;
    Directory? staging;
    try {
      final dir = await _getDiskCacheDir();
      staging = await dir.createTemp('.pending-');
      final file = File(p.join(staging.path, 'entry.tmp'));
      await file.writeAsString(svgContent, flush: true);
      await file.rename(p.join(dir.path, '$key.svg'));
      AppLogger.instance.event(
        LogEvents.uiDiagramCacheTrace,
        fields: {
          'action': LogValue.token('store'),
          'charCount': LogValue.count(svgContent.length),
          'ref': LogValue.ref(LogRef.opaque(key)),
        },
      );
      await _evictDisk();
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiDiagramCacheDegraded,
        fields: {
          'action': LogValue.token('write'),
          'errorRuntimeType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(
            AppErrorCode.fileSaveStagingOutcomeUnknown,
          ),
        },
        error: e,
      );
    } finally {
      try {
        if (staging != null && await staging.exists()) {
          await staging.delete(recursive: true);
        }
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.uiDiagramCacheDegraded,
          fields: {
            'action': LogValue.token('staging_cleanup'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.fileSaveStagingOutcomeUnknown,
            ),
          },
        );
      } finally {
        completed.complete();
      }
    }
  }

  void _putMemory(String key, String content) {
    _memoryCache.remove(key);
    _memoryCache[key] = content;
    var bytes = _memoryCache.values.fold<int>(
      0,
      (total, value) => total + utf8.encode(value).length,
    );
    while (_memoryCache.length > _maxMemoryEntries || bytes > _maxMemoryBytes) {
      final oldest = _memoryCache.keys.first;
      bytes -= utf8.encode(_memoryCache.remove(oldest)!).length;
    }
  }

  Future<void> _evictDisk({Directory? directory}) async {
    try {
      final dir = directory ?? await _getDiskCacheDir();
      // An interrupted publication is never a cache entry. Retire its bytes
      // on the next access. A concurrent process may lose a best-effort cache
      // write, but a unique candidate can never truncate a published inode.
      await for (final entity in dir.list()) {
        if (entity is Directory &&
            p.basename(entity.path).startsWith('.pending-')) {
          await entity.delete(recursive: true);
        }
      }
      final files = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.svg'))
          .cast<File>()
          .toList();

      // Sort oldest first
      final stats = <File, FileStat>{};
      for (final f in files) {
        stats[f] = await f.stat();
      }
      files.sort((a, b) => stats[a]!.modified.compareTo(stats[b]!.modified));

      // Remove oldest until under limit
      var bytes = stats.values.fold<int>(0, (sum, stat) => sum + stat.size);
      int removed = 0;
      for (final f in files) {
        if (files.length - removed <= _maxDiskFiles && bytes <= _maxDiskBytes) {
          break;
        }
        try {
          await f.delete();
          removed++;
          bytes -= stats[f]!.size;
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.uiDiagramCacheDegraded,
            fields: {'action': LogValue.token('evict')},
            error: error,
            stackTrace: stackTrace,
          );
          // Cache eviction is best-effort; the next cleanup will retry.
        }
      }

      AppLogger.instance.event(
        LogEvents.uiDiagramCacheOk,
        fields: {
          'action': LogValue.token('evict'),
          'fileCount': LogValue.count(removed),
        },
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiDiagramCacheDegraded,
        fields: {'action': LogValue.token('evict')},
        error: e,
      );
    }
  }
}

final diagramCacheServiceProvider = Provider<DiagramCacheService>((ref) {
  return DiagramCacheService(identity: ref.watch(localDataIdentityProvider));
});
