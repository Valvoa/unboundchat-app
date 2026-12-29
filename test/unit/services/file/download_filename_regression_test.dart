// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/services/file/image_saver_service.dart';

final class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getDownloadsPath() async => root.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PathProviderPlatform previous;
  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    SharedPreferences.setMockInitialValues({});
    root = await Directory('build').createTemp('download-regression-');
    previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
  });
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    PathProviderPlatform.instance = previous;
    await root.delete(recursive: true);
  });

  test('simultaneous same-name saves never overwrite either file', () async {
    final saver = FileSaverService(useGallery: false);
    final results = await Future.wait([
      saver.saveImageBytes(Uint8List.fromList([1]), fileName: 'report.png'),
      saver.saveImageBytes(Uint8List.fromList([2]), fileName: 'report.png'),
    ]);
    expect(results.toSet(), hasLength(2));
    expect(
      results.map(p.basename),
      containsAll(['report.png', 'report (1).png']),
    );
    expect(
      await Future.wait(results.map((path) => File(path).readAsBytes())),
      unorderedEquals([
        [1],
        [2],
      ]),
    );
  });

  test('display names cannot traverse out of the download directory', () async {
    final saved = await FileSaverService(
      useGallery: false,
    ).saveImageBytes(Uint8List(0), fileName: '../private.png');
    expect(p.dirname(p.normalize(saved)), p.join(root.path, 'UnboundChat'));
    expect(p.basename(saved), 'private.png');
    expect(await File(saved).length(), 0);
  });
}
