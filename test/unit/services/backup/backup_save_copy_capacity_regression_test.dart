// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_storage_capacity.dart';
import 'package:unboundchat/services/backup/cloud_providers/local_file_provider.dart';

import '../../../helpers/native_file_delegate.dart';

class _SavePicker extends FilePickerPlatform {
  _SavePicker(this.path);
  final String path;
  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async => path;
}

class _CapacityPreflightSource extends NativeFileDelegate {
  _CapacityPreflightSource(super.native);
  var reads = 0;
  @override
  Future<int> length() async {
    if (++reads == 2) {
      // The copy's admission step produces the same typed error as Windows,
      // without depending on the host disk actually running out of space.
      await BackupStorageCapacity.require(
        parent,
        1,
        availableBytes: (_) async => 0,
      );
    }
    return super.length();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'Save as preserves typed capacity failure and removes its partial',
    () async {
      final root = await (Directory(
        'build/test-tmp',
      )..createSync(recursive: true)).createTemp('save-capacity-');
      addTearDown(() => root.delete(recursive: true));
      final originalPicker = FilePickerPlatform.instance;
      addTearDown(() => FilePickerPlatform.instance = originalPicker);
      final source = File('${root.path}/source')..writeAsBytesSync([1, 2, 3]);
      final target = File('${root.path}/saved')..writeAsBytesSync([9]);
      FilePickerPlatform.instance = _SavePicker(target.path);
      await expectLater(
        LocalFileProvider(
          pickerGrantsExactPath: false,
        ).saveBackupFileToSelectedLocation(
          source: _CapacityPreflightSource(source),
          suggestedFileName: 'saved',
        ),
        throwsA(
          isA<BackupException>().having(
            (error) => error.type,
            'type',
            BackupErrorType.insufficientStorage,
          ),
        ),
      );
      expect(await target.readAsBytes(), [9]);
      expect(await source.readAsBytes(), [1, 2, 3]);
      expect(
        root.listSync().map((entry) => entry.path),
        unorderedEquals([source.path, target.path]),
      );
    },
  );
}
