import 'dart:convert';
import 'dart:io';

import 'package:flutter_local_notifications_linux/src/file_system.dart';
import 'package:flutter_local_notifications_linux/src/notification_info.dart';
import 'package:flutter_local_notifications_linux/src/platform_info.dart';
import 'package:flutter_local_notifications_linux/src/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:path/path.dart' as path;

@GenerateNiceMocks(<MockSpec<Object>>[
  MockSpec<LinuxPlatformInfo>(),
  MockSpec<FileSystem>(),
  MockSpec<File>(),
])
import 'storage_test.mocks.dart';

void main() {
  group('Notification storage |', () {
    late NotificationStorage storage;
    late final MockLinuxPlatformInfo mockPlatformInfo;
    late final MockFileSystem mockFs;
    late final MockFile mockStorageFile;
    late final MockFile mockTempFile;

    const LinuxPlatformInfoData platformInfo = LinuxPlatformInfoData(
      appName: 'Test',
      assetsPath: 'assets',
      runtimePath: 'run',
    );

    final String fileStoragePath = path.join(
      platformInfo.runtimePath!,
      'notification_plugin_cache.json',
    );

    setUpAll(() {
      mockPlatformInfo = MockLinuxPlatformInfo();
      mockFs = MockFileSystem();
      mockStorageFile = MockFile();
      mockTempFile = MockFile();

      when(mockPlatformInfo.getAll()).thenAnswer((_) async => platformInfo);
      when(mockFs.open(fileStoragePath)).thenReturn(mockStorageFile);
      // UnboundChat patch (chatapp-bo20t): writes go to a temp file in the
      // same directory, which is then renamed over the cache.
      when(
        mockFs.open(argThat(startsWith('$fileStoragePath.'))),
      ).thenReturn(mockTempFile);
    });

    setUp(() {
      storage = NotificationStorage(platformInfo: mockPlatformInfo, fs: mockFs);
    });

    test('Insert', () async {
      const List<LinuxNotificationInfo> notifications = <LinuxNotificationInfo>[
        LinuxNotificationInfo(id: 1, systemId: 1),
        LinuxNotificationInfo(id: 2, systemId: 2, payload: 'test'),
        LinuxNotificationInfo(
          id: 3,
          systemId: 3,
          payload: 'test',
          actions: <LinuxNotificationActionInfo>[
            LinuxNotificationActionInfo(key: '1'),
            LinuxNotificationActionInfo(key: '2'),
          ],
        ),
      ];

      when(mockStorageFile.existsSync()).thenReturn(false);
      when(mockTempFile.createSync(recursive: true)).thenAnswer((_) {});
      when(mockTempFile.writeAsStringSync(any, flush: true)).thenAnswer((_) {});
      when(mockStorageFile.readAsBytesSync()).thenReturn(utf8.encode(''));

      expect(await storage.insert(notifications[0]), isTrue);
      expect(await storage.insert(notifications[1]), isTrue);
      expect(await storage.insert(notifications[2]), isTrue);

      verify(mockTempFile.createSync(recursive: true)).called(3);
      verify(mockTempFile.renameSync(fileStoragePath)).called(3);
      verify(
        mockTempFile.writeAsStringSync(
          jsonEncode(<LinuxNotificationInfo>[notifications[0]]),
          flush: true,
        ),
      ).called(1);
      verify(
        mockTempFile.writeAsStringSync(jsonEncode(notifications), flush: true),
      ).called(1);
    });

    test('Remove', () async {
      const List<LinuxNotificationInfo> notifications = <LinuxNotificationInfo>[
        LinuxNotificationInfo(id: 1, systemId: 1),
        LinuxNotificationInfo(id: 2, systemId: 2, payload: 'test'),
      ];

      when(mockStorageFile.existsSync()).thenReturn(true);
      when(mockTempFile.writeAsStringSync(any, flush: true)).thenAnswer((_) {});
      when(mockStorageFile.readAsBytesSync()).thenReturn(utf8.encode(''));

      await storage.insert(notifications[0]);
      await storage.insert(notifications[1]);

      expect(await storage.removeById(notifications[0].id), isTrue);
      expect(await storage.removeById(notifications[1].id), isTrue);

      verify(
        mockTempFile.writeAsStringSync(
          jsonEncode(<LinuxNotificationInfo>[notifications[1]]),
          flush: true,
        ),
      ).called(1);
      verify(
        mockTempFile.writeAsStringSync(
          jsonEncode(<LinuxNotificationInfo>[]),
          flush: true,
        ),
      ).called(1);
    });

    test('Get all', () async {
      const List<LinuxNotificationInfo> notifications = <LinuxNotificationInfo>[
        LinuxNotificationInfo(id: 1, systemId: 1),
        LinuxNotificationInfo(id: 2, systemId: 2, payload: 'test'),
        LinuxNotificationInfo(
          id: 3,
          systemId: 3,
          payload: 'test',
          actions: <LinuxNotificationActionInfo>[
            LinuxNotificationActionInfo(key: '1'),
            LinuxNotificationActionInfo(key: '2'),
          ],
        ),
      ];

      when(mockStorageFile.existsSync()).thenReturn(true);
      when(mockTempFile.writeAsStringSync(any, flush: true)).thenAnswer((_) {});

      when(mockStorageFile.readAsBytesSync()).thenReturn(utf8.encode(''));
      expect(await storage.getAll(), <LinuxNotificationInfo>[]);

      when(
        mockStorageFile.readAsBytesSync(),
      ).thenReturn(utf8.encode(jsonEncode(<LinuxNotificationInfo>[])));
      expect(await storage.getAll(), <LinuxNotificationInfo>[]);

      when(
        mockStorageFile.readAsBytesSync(),
      ).thenReturn(utf8.encode(jsonEncode(notifications)));
      await storage.insert(notifications[0]);
      await storage.insert(notifications[1]);
      await storage.insert(notifications[2]);

      expect(await storage.getAll(), notifications);
    });

    test('Get by ID', () async {
      const LinuxNotificationInfo notification = LinuxNotificationInfo(
        id: 1,
        systemId: 1,
      );

      when(mockStorageFile.existsSync()).thenReturn(true);
      when(mockTempFile.writeAsStringSync(any, flush: true)).thenAnswer((_) {});

      when(mockStorageFile.readAsBytesSync()).thenReturn(utf8.encode(''));
      expect(await storage.getAll(), <LinuxNotificationInfo>[]);

      when(
        mockStorageFile.readAsBytesSync(),
      ).thenReturn(utf8.encode(jsonEncode(<LinuxNotificationInfo>[])));
      expect(await storage.getAll(), <LinuxNotificationInfo>[]);

      when(
        mockStorageFile.readAsBytesSync(),
      ).thenReturn(utf8.encode(jsonEncode(notification)));
      await storage.insert(notification);

      expect(await storage.getById(2), isNull);
      expect(await storage.getById(notification.id), notification);
    });

    test('Get by system ID', () async {
      const LinuxNotificationInfo notification = LinuxNotificationInfo(
        id: 1,
        systemId: 2,
      );

      when(mockStorageFile.existsSync()).thenReturn(true);
      when(mockTempFile.writeAsStringSync(any, flush: true)).thenAnswer((_) {});

      when(
        mockStorageFile.readAsBytesSync(),
      ).thenReturn(utf8.encode(jsonEncode(notification)));
      await storage.insert(notification);

      expect(await storage.getBySystemId(notification.systemId), notification);
    });

    test('Get all, file does not exist', () async {
      when(mockStorageFile.existsSync()).thenReturn(false);
      expect(await storage.getAll(), <LinuxNotificationInfo>[]);
    });

    test('Remove by ID list', () async {
      const List<LinuxNotificationInfo> notifications = <LinuxNotificationInfo>[
        LinuxNotificationInfo(id: 1, systemId: 1),
        LinuxNotificationInfo(id: 2, systemId: 2, payload: 'test'),
      ];

      when(mockStorageFile.existsSync()).thenReturn(true);
      when(mockTempFile.writeAsStringSync(any, flush: true)).thenAnswer((_) {});
      when(mockStorageFile.readAsBytesSync()).thenReturn(utf8.encode(''));

      await storage.insert(notifications[0]);
      await storage.insert(notifications[1]);

      expect(
        await storage.removeByIdList(
          notifications.map((LinuxNotificationInfo n) => n.id).toList(),
        ),
        isTrue,
      );
      expect(await storage.getAll(), <LinuxNotificationInfo>[]);

      verify(
        mockTempFile.writeAsStringSync(
          jsonEncode(<LinuxNotificationInfo>[]),
          flush: true,
        ),
      ).called(1);
    });

    test('Remove by system ID', () async {
      const LinuxNotificationInfo notification = LinuxNotificationInfo(
        id: 1,
        systemId: 2,
      );

      when(mockStorageFile.existsSync()).thenReturn(true);
      when(mockTempFile.writeAsStringSync(any, flush: true)).thenAnswer((_) {});
      when(mockStorageFile.readAsBytesSync()).thenReturn(utf8.encode(''));

      await storage.insert(notification);

      expect(await storage.removeBySystemId(notification.systemId), isTrue);

      verify(
        mockTempFile.writeAsStringSync(
          jsonEncode(<LinuxNotificationInfo>[]),
          flush: true,
        ),
      ).called(1);
    });
    // UnboundChat patch (chatapp-bo20t): read errors are not corruption; a
    // rewrite cannot fix them, so they still fail the load.
    test('Unreadable cache still fails', () async {
      final MockFileSystem fs = MockFileSystem();
      final MockFile file = MockFile();
      when(fs.open(fileStoragePath)).thenReturn(file);
      when(file.existsSync()).thenReturn(true);
      when(
        file.readAsBytesSync(),
      ).thenThrow(const FileSystemException('denied'));
      final NotificationStorage unreadable = NotificationStorage(
        platformInfo: mockPlatformInfo,
        fs: fs,
      );

      await expectLater(
        unreadable.forceReloadCache(),
        throwsA(isA<FileSystemException>()),
      );
    });

    // UnboundChat patch (chatapp-bo20t): a failed write reports failure and
    // leaves no temp file behind.
    test('Failed write removes its temp file', () async {
      final MockFileSystem fs = MockFileSystem();
      final MockFile file = MockFile();
      final MockFile temp = MockFile();
      when(fs.open(fileStoragePath)).thenReturn(file);
      when(fs.open(argThat(startsWith('$fileStoragePath.')))).thenReturn(temp);
      when(file.existsSync()).thenReturn(false);
      when(temp.existsSync()).thenReturn(true);
      when(
        temp.writeAsStringSync(any, flush: true),
      ).thenThrow(const FileSystemException('full'));
      final NotificationStorage failing = NotificationStorage(
        platformInfo: mockPlatformInfo,
        fs: fs,
      );

      expect(
        await failing.insert(const LinuxNotificationInfo(id: 1, systemId: 1)),
        isFalse,
      );
      verify(temp.deleteSync()).called(1);
      verifyNever(temp.renameSync(any));
    });

    // UnboundChat patch (chatapp-bo20t): an error that is not an I/O error
    // still propagates, but does not leave its temp file behind either.
    test('A non-I/O write failure removes its temp file', () async {
      final MockFileSystem fs = MockFileSystem();
      final MockFile file = MockFile();
      final MockFile temp = MockFile();
      when(fs.open(fileStoragePath)).thenReturn(file);
      when(fs.open(argThat(startsWith('$fileStoragePath.')))).thenReturn(temp);
      when(file.existsSync()).thenReturn(false);
      when(temp.existsSync()).thenReturn(true);
      when(
        temp.writeAsStringSync(any, flush: true),
      ).thenThrow(StateError('not an I/O error'));
      final NotificationStorage failing = NotificationStorage(
        platformInfo: mockPlatformInfo,
        fs: fs,
      );

      await expectLater(
        failing.insert(const LinuxNotificationInfo(id: 1, systemId: 1)),
        throwsStateError,
      );
      verify(temp.deleteSync()).called(1);
      verifyNever(temp.renameSync(any));
    });
  });

  // UnboundChat patch (chatapp-bo20t): the atomic write and the corrupt-cache
  // recovery depend on real file system semantics, so these use a real
  // runtime directory.
  group('Notification storage on disk |', () {
    late Directory runtimeDir;
    late File cacheFile;
    late NotificationStorage storage;

    setUp(() {
      runtimeDir = Directory.systemTemp.createTempSync('notification_storage.');
      cacheFile = File(
        path.join(runtimeDir.path, 'notification_plugin_cache.json'),
      );
      final MockLinuxPlatformInfo platformInfo = MockLinuxPlatformInfo();
      when(platformInfo.getAll()).thenAnswer(
        (_) async => LinuxPlatformInfoData(runtimePath: runtimeDir.path),
      );
      storage = NotificationStorage(
        platformInfo: platformInfo,
        fs: LocalFileSystem(),
      );
    });

    tearDown(() {
      runtimeDir.deleteSync(recursive: true);
    });

    test('Write replaces the cache instead of rewriting it in place', () async {
      cacheFile.writeAsStringSync('[]');
      // Stands in for another process that is reading the cache right now.
      final RandomAccessFile reader = cacheFile.openSync();
      addTearDown(reader.closeSync);
      const LinuxNotificationInfo notification = LinuxNotificationInfo(
        id: 1,
        systemId: 7,
        payload: 'test',
      );

      expect(await storage.insert(notification), isTrue);

      // A rewrite in place would truncate the file under the reader.
      expect(utf8.decode(reader.readSync(4096)), '[]');
      expect(
        cacheFile.readAsStringSync(),
        jsonEncode(<LinuxNotificationInfo>[notification]),
      );
      expect(
        runtimeDir.listSync().map((FileSystemEntity e) => e.path),
        <String>[cacheFile.path],
      );
    });

    final List<int> tornUtf8 = utf8.encode('[{"id":1,"payload":"\u00e9');
    for (final (String name, List<int> content) in <(String, List<int>)>[
      ('truncated JSON', utf8.encode('[{"id":1,"systemId":')),
      ('torn UTF-8', tornUtf8.sublist(0, tornUtf8.length - 1)),
      ('wrong entry shape', utf8.encode('[1]')),
      ('wrong field type', utf8.encode('{"id":"1","systemId":1}')),
    ]) {
      test('Corrupt cache is treated as empty and rewritten: $name', () async {
        cacheFile.writeAsBytesSync(content);

        await storage.forceReloadCache();

        expect(await storage.getAll(), <LinuxNotificationInfo>[]);
        expect(cacheFile.readAsStringSync(), '[]');
        const LinuxNotificationInfo notification = LinuxNotificationInfo(
          id: 2,
          systemId: 3,
        );
        expect(await storage.insert(notification), isTrue);
        expect(
          cacheFile.readAsStringSync(),
          jsonEncode(<LinuxNotificationInfo>[notification]),
        );
      });
    }
  });
}
