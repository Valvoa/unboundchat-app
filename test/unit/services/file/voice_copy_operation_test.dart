// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

final class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late PathProviderPlatform previous;
  const first = '11111111-1111-4111-8111-111111111111';
  const second = '22222222-2222-4222-8222-222222222222';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('voice-copy-operation-');
    previous = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    AppDirectories.clearCache();
  });
  tearDown(() async {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previous;
    await root.delete(recursive: true);
  });

  test(
    'failed operation cleanup preserves reused row ID and original files',
    () async {
      final picker = FilePickerService();
      final audio = File('${root.path}/recording.wav')
        ..writeAsBytesSync([1, 2, 3]);
      final document = File('${root.path}/notes.txt')
        ..writeAsStringSync('synthetic document');
      final attachment = PickedAttachment(
        path: document.path,
        name: 'notes.txt',
        size: document.lengthSync(),
        mimeType: 'text/plain',
        type: AttachmentType.document,
      );
      // A rolled-back row ID can be reused before its cleanup completes.
      final abandonedAudio = await picker.copyAudioToAppStorage(
        audio.path,
        42,
        copyOperationId: first,
      );
      final abandonedDocument = await picker.copyToAppStorage(
        attachment,
        42,
        copyOperationId: first,
      );
      final retainedAudio = await picker.copyAudioToAppStorage(
        audio.path,
        42,
        copyOperationId: second,
      );
      final retainedDocument = await picker.copyToAppStorage(
        attachment,
        42,
        copyOperationId: second,
      );
      final legacy = await picker.copyAudioToAppStorage(audio.path, 42);
      await picker.deleteMessageAttachments(42, copyOperationId: first);
      // Repeated delayed cleanup must remain limited to the same abandoned copy.
      await picker.deleteMessageAttachments(42, copyOperationId: first);
      expect(File(abandonedAudio).existsSync(), isFalse);
      expect(File(abandonedDocument).existsSync(), isFalse);
      expect(File(retainedAudio).readAsBytesSync(), audio.readAsBytesSync());
      expect(
        File(retainedDocument).readAsStringSync(),
        document.readAsStringSync(),
      );
      expect(File(legacy).readAsBytesSync(), audio.readAsBytesSync());
      expect(audio.readAsBytesSync(), [1, 2, 3]);
      expect(document.readAsStringSync(), 'synthetic document');
      await picker.deleteMessageAttachments(42);
      expect(File(retainedAudio).existsSync(), isFalse);
      expect(File(retainedDocument).existsSync(), isFalse);
      expect(File(legacy).existsSync(), isFalse);
      expect(audio.existsSync(), isTrue);
      expect(document.existsSync(), isTrue);
    },
  );

  test(
    'invalid operation cannot escape ownership directory during copy or cleanup',
    () async {
      final picker = FilePickerService();
      final audio = File('${root.path}/recording.wav')
        ..writeAsBytesSync([4, 5, 6]);
      final retained = await picker.copyAudioToAppStorage(
        audio.path,
        7,
        copyOperationId: second,
      );
      for (final invalid in [
        '',
        '../$second',
        first.replaceFirst('-4', '-1'),
      ]) {
        await expectLater(
          picker.copyAudioToAppStorage(audio.path, 7, copyOperationId: invalid),
          throwsArgumentError,
        );
        await expectLater(
          picker.deleteMessageAttachments(7, copyOperationId: invalid),
          throwsArgumentError,
        );
        expect(File(retained).readAsBytesSync(), [4, 5, 6]);
        expect(audio.readAsBytesSync(), [4, 5, 6]);
      }
    },
  );

  test('stale picked size rejects an emptied source', () async {
    final picker = FilePickerService();
    final source = File('${root.path}/empty.txt')
      ..writeAsBytesSync(List.filled(59, 7));
    final picked = PickedAttachment(
      path: source.path,
      name: 'empty.txt',
      size: 59,
      mimeType: 'text/plain',
      type: AttachmentType.document,
    );
    source.writeAsBytesSync([]);

    await expectLater(
      picker.copyToAppStorage(picked, 43),
      throwsA(isA<AttachmentIntegrityException>()),
    );
    final directory = await AppDirectories.getAttachmentsDirectory(
      identity: picker.identity,
    );
    expect(
      await directory
          .list(recursive: true)
          .where((entry) => entry is File)
          .toList(),
      isEmpty,
    );
  });

  test('stale picked size rejects a nonempty mismatched copy', () async {
    final picker = FilePickerService();
    final source = File('${root.path}/short.txt')
      ..writeAsBytesSync(List.filled(59, 7));
    final picked = PickedAttachment(
      path: source.path,
      name: 'short.txt',
      size: 59,
      mimeType: 'text/plain',
      type: AttachmentType.document,
    );
    source.writeAsBytesSync(List.filled(58, 7));

    await expectLater(
      picker.copyToAppStorage(picked, 44),
      throwsA(isA<AttachmentIntegrityException>()),
    );
    final directory = await AppDirectories.getAttachmentsDirectory(
      identity: picker.identity,
    );
    expect(
      await directory
          .list(recursive: true)
          .where((entry) => entry is File)
          .toList(),
      isEmpty,
    );
  });

  test('an unmeasured picked size still copies a nonempty file', () async {
    final picker = FilePickerService();
    final source = File('${root.path}/voice_message.m4a')
      ..writeAsBytesSync(List.filled(12, 3));
    final picked = PickedAttachment(
      path: source.path,
      name: 'voice_message.m4a',
      size: 0,
      mimeType: 'audio/mp4',
      type: AttachmentType.audio,
    );

    final copied = await picker.copyToAppStorage(picked, 45);
    expect(File(copied).readAsBytesSync(), List.filled(12, 3));
  });
}
