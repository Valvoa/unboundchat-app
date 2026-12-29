// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/services/diagram/diagram_cache_service.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Directory diagrams;
  late List<String> logs;
  setUpAll(() async {
    root = await Directory('test').createTemp('diagram-cache-');
    PathProviderPlatform.instance = _Paths(root.absolute.path);
    diagrams = await Directory(
      '${root.path}/local_data/guest/diagrams',
    ).create(recursive: true);
  });
  tearDownAll(() => root.delete(recursive: true));
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  File entry(String code) {
    final key = sha256
        .convert(utf8.encode('mermaid:light:$code'))
        .toString()
        .substring(0, 32);
    return File('${diagrams.path}/$key.svg');
  }

  test(
    'restart rejects and removes truncated cache, then accepts replacement',
    () async {
      const code = 'corrupt';
      await entry(code).writeAsString('<svg><path');
      final cache = DiagramCacheService();
      expect(await cache.get(false, code), isNull);
      expect(await entry(code).exists(), isFalse);
      expect(logs.join('\n'), contains(LogEvents.uiDiagramCacheDegraded.id));
      await cache.put(false, code, '<svg/>');
      expect(await DiagramCacheService().get(false, code), '<svg/>');
    },
  );

  test(
    'publication replaces a final file rather than truncating its inode',
    () async {
      const code = 'atomic';
      await entry(code).writeAsString('<svg>old</svg>');
      final oldHandle = await entry(code).open();
      try {
        await DiagramCacheService().put(false, code, '<svg>new</svg>');
        expect(utf8.decode(await oldHandle.read(100)), '<svg>old</svg>');
        expect(await entry(code).readAsString(), '<svg>new</svg>');
      } finally {
        await oldHandle.close();
      }
    },
  );

  test('oversized disk entries are misses and are retired', () async {
    const code = 'oversized';
    await entry(code).writeAsString('<svg>${'x' * (1024 * 1024)}</svg>');
    expect(await DiagramCacheService().get(false, code) == null, isTrue);
    expect(await entry(code).exists(), isFalse);
    expect(logs.join('\n'), contains(LogEvents.uiDiagramCacheDegraded.id));
  });

  test('memory admission rejects oversized UTF-8 payloads', () async {
    final cache = DiagramCacheService();
    await cache.put(false, 'large', '<svg>${'é' * (600 * 1024)}</svg>');
    expect(await cache.get(false, 'large') == null, isTrue);
    expect(logs.join('\n'), contains(LogEvents.uiDiagramCacheDegraded.id));
  });
  test(
    'byte eviction bounds disk and memory while retaining newest entries',
    () async {
      final cache = DiagramCacheService();
      final svg = '<svg>${'x' * (1024 * 1024 - 32)}</svg>';
      for (var i = 0; i < 34; i++) {
        await cache.put(false, 'budget-$i', svg);
      }
      final files = await diagrams
          .list()
          .where((f) => f.path.endsWith('.svg'))
          .toList();
      var total = 0;
      for (final file in files) {
        total += (await file.stat()).size;
      }
      expect(total, lessThanOrEqualTo(32 * 1024 * 1024));
      // Remove the disk fallback to observe whether the oldest memory item survived.
      if (await entry('budget-0').exists()) await entry('budget-0').delete();
      expect(await cache.get(false, 'budget-0'), isNull);
      expect(await cache.get(false, 'budget-33'), svg);
    },
  );

  test('cache entries stay isolated between accounts and guest', () async {
    final first = DiagramCacheService(
      identity: LocalDataIdentity.authenticated('first'),
    );
    final second = DiagramCacheService(
      identity: LocalDataIdentity.authenticated('second'),
    );
    await first.put(false, 'account-code', '<svg/>');
    expect(await first.get(false, 'account-code'), '<svg/>');
    expect(await second.get(false, 'account-code'), isNull);
    expect(await DiagramCacheService().get(false, 'account-code'), isNull);
  });

  test('failed disk publication preserves usable memory', () async {
    final blocker = await Directory(entry('failed-write').path).create();
    try {
      final cache = DiagramCacheService();
      await cache.put(false, 'failed-write', '<svg>new</svg>');
      expect(await cache.get(false, 'failed-write'), '<svg>new</svg>');
      expect(await blocker.exists(), isTrue);
      expect(logs.join('\n'), contains(LogEvents.uiDiagramCacheDegraded.id));
    } finally {
      await blocker.delete();
    }
  });
  test('restart retires unpublished crash-left candidates', () async {
    final staging = await diagrams.createTemp('.pending-');
    await File('${staging.path}/entry.tmp').writeAsString('<svg><path');
    expect(await DiagramCacheService().get(false, 'abandoned'), isNull);
    expect(await staging.exists(), isFalse);
  });
}
