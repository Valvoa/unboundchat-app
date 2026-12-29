import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as path;

import 'file_system.dart';
import 'notification_info.dart';
import 'platform_info.dart';

const String _kFileName = 'notification_plugin_cache.json';

/// Represents a persisten storage for the notifications info,
/// see [LinuxNotificationInfo].
/// The storage data exists within the user session.
class NotificationStorage {
  /// Constructs an instance of of [NotificationStorageImpl].
  NotificationStorage({LinuxPlatformInfo? platformInfo, FileSystem? fs})
    : _platformInfo = platformInfo ?? LinuxPlatformInfo(),
      _fs = fs ?? LocalFileSystem();

  final LinuxPlatformInfo _platformInfo;
  final FileSystem _fs;

  // UnboundChat patch: temp names stay unique even across
  // isolates of one process, which share a pid.
  final Random _random = Random();

  _Cache? _cachedInfo;

  /// Get all notifications.
  Future<List<LinuxNotificationInfo>> getAll() async {
    final _Cache cache = await _readInfoMap();
    return cache.toImmutableMap().values.toList();
  }

  /// Get notification by [LinuxNotificationInfo.id].
  Future<LinuxNotificationInfo?> getBySystemId(int systemId) async {
    final _Cache cache = await _readInfoMap();
    return cache.getBySystemId(systemId);
  }

  /// Get notification by [LinuxNotificationInfo.systemId].
  Future<LinuxNotificationInfo?> getById(int id) async {
    final _Cache cache = await _readInfoMap();
    return cache.getById(id);
  }

  /// Insert notification to the storage.
  /// Returns `true` if the operation succeeded.
  Future<bool> insert(LinuxNotificationInfo notification) async {
    final _Cache cache = await _readInfoMap();
    cache.insert(notification);
    return _writeInfoList(cache.values.toList());
  }

  /// Remove notification from the storage by [LinuxNotificationInfo.id].
  /// Returns `true` if the operation succeeded.
  Future<bool> removeById(int id) async {
    final _Cache cache = await _readInfoMap();
    cache.removeById(id);
    return _writeInfoList(cache.values.toList());
  }

  /// Remove notification from the storage by [LinuxNotificationInfo.systemId].
  /// Returns `true` if the operation succeeded.
  Future<bool> removeBySystemId(int systemId) async {
    final _Cache cache = await _readInfoMap();
    final LinuxNotificationInfo? info = cache.getBySystemId(systemId);
    if (info != null) {
      cache.removeById(info.id);
    }
    return _writeInfoList(cache.values.toList());
  }

  /// Remove notification from the storage by [idList].
  /// Returns `true` if the operation succeeded.
  Future<bool> removeByIdList(List<int> idList) async {
    final _Cache cache = await _readInfoMap();
    for (final int id in idList) {
      cache.removeById(id);
    }
    return _writeInfoList(cache.values.toList());
  }

  /// Force read info from the disk to the cache.
  Future<void> forceReloadCache() async {
    _cachedInfo = await _readFromCache();
  }

  Future<File?> _getStorageFile() async {
    final String? storagePath = await _getStoragePath();
    if (storagePath == null) {
      return null;
    }
    return _fs.open(storagePath);
  }

  // UnboundChat patch: the atomic write needs the path.
  Future<String?> _getStoragePath() async {
    final LinuxPlatformInfoData data = await _platformInfo.getAll();
    final String? dir = data.runtimePath;
    if (dir == null) {
      return null;
    }
    return path.join(dir, _kFileName);
  }

  /// Gets a [LinuxNotificationInfo] from the stored file.
  /// Once read, the data are maintained in memory.
  Future<_Cache> _readInfoMap() async {
    if (_cachedInfo != null) {
      return _cachedInfo!;
    }
    return _cachedInfo = await _readFromCache();
  }

  Future<_Cache> _readFromCache() async {
    final _Cache cache = _Cache();
    final File? storageFile = await _getStorageFile();
    if (storageFile != null && storageFile.existsSync()) {
      // UnboundChat patch: a partial or corrupt cache costs
      // only old tap payloads, so treat it as empty and rewrite it instead
      // of failing every initialization. Decoding the bytes here makes a torn
      // UTF-8 character corrupt content; read errors still propagate.
      try {
        final String jsonStr = utf8.decode(storageFile.readAsBytesSync());
        if (jsonStr.isNotEmpty) {
          final dynamic json = jsonDecode(jsonStr);
          if (json is List) {
            for (final dynamic j in json) {
              final LinuxNotificationInfo info = LinuxNotificationInfo.fromJson(
                j,
              );
              cache.insert(info);
            }
          } else {
            cache.insert(LinuxNotificationInfo.fromJson(json));
          }
        }
      } on FormatException {
        return _resetCorruptCache();
      } on TypeError {
        return _resetCorruptCache();
      }
    }
    return cache;
  }

  // UnboundChat patch: see [_readFromCache].
  Future<_Cache> _resetCorruptCache() async {
    await _writeInfoList(<LinuxNotificationInfo>[]);
    return _Cache();
  }

  /// Writes info list to disk. Returns [true] if the operation succeeded.
  Future<bool> _writeInfoList(List<LinuxNotificationInfo> infoList) async {
    File? tempFile;
    try {
      final String? storagePath = await _getStoragePath();
      if (storagePath == null) {
        return false;
      }
      // UnboundChat patch: write a uniquely named file in the
      // same directory, flush it and rename it over the cache. A reader in
      // this or another process sees the old or the new file, never a part.
      // Encoded first, so an entry that cannot be encoded creates no file.
      final String jsonStr = jsonEncode(infoList);
      tempFile = _fs.open('$storagePath.$pid.${_random.nextInt(1 << 32)}.tmp');
      tempFile.createSync(recursive: true);
      tempFile.writeAsStringSync(jsonStr, flush: true);
      tempFile.renameSync(storagePath);
      // Renamed over the cache: nothing is left to clean up.
      tempFile = null;
    } on IOException {
      return false;
    } finally {
      // UnboundChat patch: every failure, not only an I/O
      // one, removes the temp file; other errors still propagate.
      _deleteTempFile(tempFile);
    }
    return true;
  }

  // UnboundChat patch: a failed write must not leave its
  // temp file behind in the session's runtime directory.
  void _deleteTempFile(File? tempFile) {
    try {
      if (tempFile != null && tempFile.existsSync()) {
        tempFile.deleteSync();
      }
    } on IOException {
      // The write already reports failure; an undeletable temp file in the
      // session-scoped runtime directory is never read back.
    }
  }
}

class _Cache {
  _Cache()
    : _infoMap = <int, LinuxNotificationInfo>{},
      _systemIdMap = <int, int>{};

  final Map<int, LinuxNotificationInfo> _infoMap;

  /// System ID to ID map.
  final Map<int, int> _systemIdMap;

  LinuxNotificationInfo? getById(int? id) => _infoMap[id];

  LinuxNotificationInfo? getBySystemId(int? id) => _infoMap[_systemIdMap[id]];

  void insert(LinuxNotificationInfo info) {
    _infoMap[info.id] = info;
    _systemIdMap[info.systemId] = info.id;
  }

  void removeById(int id) {
    final LinuxNotificationInfo? info = _infoMap.remove(id);
    _systemIdMap.remove(info?.systemId);
  }

  Iterable<LinuxNotificationInfo> get values => _infoMap.values;

  Map<int, LinuxNotificationInfo> toImmutableMap() =>
      UnmodifiableMapView<int, LinuxNotificationInfo>(_infoMap);
}
