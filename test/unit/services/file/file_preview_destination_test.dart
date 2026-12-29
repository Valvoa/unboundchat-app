// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:file_picker/src/api/file_picker_types.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/workspace/data/file_preview_actions.dart';
import 'package:unboundchat/services/file/download_location.dart';

class _Picker extends FilePickerPlatform {
  int calls = 0;
  Uint8List? received;
  String? receipt;
  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    calls++;
    received = bytes;
    expect(fileName, 'original.pdf');
    return receipt;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late FilePickerPlatform previous;
  late _Picker picker;
  late ProviderContainer container;
  setUp(() {
    root = Directory('build').createTempSync('preview-destination-');
    previous = FilePickerPlatform.instance;
    picker = _Picker();
    FilePickerPlatform.instance = picker;
    container = ProviderContainer();
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    SharedPreferences.setMockInitialValues({
      downloadLocationPreferenceKey: DownloadLocation(
        customPath: root.path,
      ).encode(),
    });
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    container.dispose();
    FilePickerPlatform.instance = previous;
    root.deleteSync(recursive: true);
  });
  Future<String?> save() => container
      .read(filePreviewActionsProvider)
      .save(
        bytes: Uint8List(0),
        name: 'original.pdf',
        mimeType: 'application/pdf',
        dialogTitle: 'Save',
      );

  test(
    'non-image preview uses custom folder without opening a picker',
    () async {
      final output = await save();
      expect(output, '${root.path}/original.pdf');
      expect(File(output!).lengthSync(), 0);
      expect(picker.calls, 0);
    },
  );
  test('ask cancellation does not write', () async {
    SharedPreferences.setMockInitialValues({
      downloadLocationPreferenceKey: const DownloadLocation(
        askEveryTime: true,
      ).encode(),
    });
    expect(await save(), isNull);
    expect(picker.calls, 1);
    expect(picker.received, isNull);
    expect(root.listSync(), isEmpty);
  });
  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    test('$platform uses opaque system dialog receipt', () async {
      debugDefaultTargetPlatformOverride = platform;
      picker.receipt = 'content:receipt';
      expect(await save(), 'content:receipt');
      expect(picker.calls, 1);
      expect(picker.received, isEmpty);
      expect(root.listSync(), isEmpty);
    });
  }
}
