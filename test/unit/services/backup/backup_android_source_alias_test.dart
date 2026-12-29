// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_workspace_inventory.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

class _Directory extends Fake implements Directory {
  _Directory(this.path);

  @override
  final String path;

  @override
  Directory get absolute => this;

  @override
  Future<bool> exists() async => true;

  @override
  Future<String> resolveSymbolicLinks() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final reverse in [false, true]) {
    for (final sameDirectory in [false, true]) {
      for (final linkedChild in [false, true]) {
        test(
          'Android alternate root reverse=$reverse same=$sameDirectory link=$linkedChild',
          () async {
            const userRoot = '/data/user/0/test.unbound/app_flutter';
            const dataRoot = '/data/data/test.unbound/app_flutter';
            final root = reverse ? dataRoot : userRoot;
            final alias = reverse ? userRoot : dataRoot;
            final oldPaths = PathProviderPlatform.instance;
            PathProviderPlatform.instance = _Paths(root);
            AppDirectories.clearCache();
            var identityChecks = 0;
            try {
              await IOOverrides.runZoned(
                () async {
                  final source = '$alias/attachments/linked/file.bin';
                  final resolved = await BackupOwnedPaths.platformPath(source);
                  expect(
                    resolved,
                    sameDirectory
                        ? '$root/attachments/linked/file.bin'
                        : source,
                  );
                  if (sameDirectory) expect(identityChecks, 1);
                  if (sameDirectory && linkedChild) {
                    await expectLater(
                      BackupOwnedPaths.requireUnlinked(source),
                      throwsA(isA<BackupException>()),
                    );
                  } else if (sameDirectory) {
                    await BackupOwnedPaths.requireUnlinked(source);
                  }
                  final before = identityChecks;
                  for (final foreign in [
                    '/data/user/10/test.unbound/app_flutter/attachments/file.bin',
                    '/data/data/another.app/app_flutter/attachments/file.bin',
                    '/outside/alias/attachments/file.bin',
                  ]) {
                    expect(
                      await BackupOwnedPaths.platformPath(foreign),
                      foreign,
                    );
                  }
                  expect(identityChecks, before);
                },
                createDirectory: _Directory.new,
                fseIdentical: (first, second) async {
                  expect({first, second}, {root, alias});
                  identityChecks++;
                  return sameDirectory;
                },
                fseGetType: (path, followLinks) async {
                  expect(followLinks, isFalse);
                  return linkedChild && path.endsWith('/linked')
                      ? FileSystemEntityType.link
                      : FileSystemEntityType.directory;
                },
              );
            } finally {
              AppDirectories.clearCache();
              PathProviderPlatform.instance = oldPaths;
            }
          },
          skip: Platform.isWindows
              ? 'Android system roots use POSIX paths'
              : false,
        );
      }
    }
  }
}
