// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
}

/// Even remote cleanup checks the local partition for set-aside receipts.
Future<void> useEmptyBackupPartition() async {
  final root = await Directory.systemTemp.createTemp('remote-retention-');
  final previous = PathProviderPlatform.instance;
  PathProviderPlatform.instance = _Paths(root);
  AppDirectories.clearCache();
  addTearDown(() async {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previous;
    await root.delete(recursive: true);
  });
}
