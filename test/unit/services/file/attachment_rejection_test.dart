// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

class _Picker extends FilePickerPlatform {
  _Picker(this.files);
  final List<PlatformFile> files;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
  }) async => FilePickerResult(files);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    final parent = await Directory(
      'build/attachment-rejection',
    ).create(recursive: true);
    root = await parent.createTemp('rejection-');
  });
  tearDown(() => root.delete(recursive: true));

  Future<File> sized(String name, int bytes) async {
    final file = File('${root.path}/$name');
    final raf = file.openSync(mode: FileMode.write);
    raf.truncateSync(bytes); // Sparse: no real bytes are written.
    raf.closeSync();
    return file;
  }

  test(
    'project and workspace uploads preserve the referenced filename',
    () async {
      final file = await File(
        '${root.path}/reference.png',
      ).writeAsBytes([255, 216, 255, 224]);
      final previous = FilePickerPlatform.instance;
      addTearDown(() => FilePickerPlatform.instance = previous);
      FilePickerPlatform.instance = _Picker([
        PlatformFile(path: file.path, name: 'reference.png', size: 4),
      ]);
      final picked = await FilePickerService().pickProjectFiles();
      expect(picked.single.name, 'reference.png');
    },
  );

  test('an xlsx file is refused for its type', () async {
    final file = await sized('report.xlsx', 3);
    final rejections = <AttachmentRejection>[];
    final attachment = await FilePickerService().createFromFilePath(
      file.path,
      rejections: rejections,
    );
    expect(attachment, isNull);
    expect(rejections, hasLength(1));
    expect(rejections.single.name, 'report.xlsx');
    expect(rejections.single.reason, AttachmentRejectionReason.unsupportedType);
    expect(rejections.single.maxBytes, isNull);
  });

  test('a pdf one byte over the document limit is refused for size', () async {
    final file = await sized('big.pdf', FilePickerService.maxDocumentSize + 1);
    final rejections = <AttachmentRejection>[];
    final attachment = await FilePickerService().createFromFilePath(
      file.path,
      rejections: rejections,
    );
    expect(attachment, isNull);
    expect(rejections, hasLength(1));
    expect(rejections.single.name, 'big.pdf');
    expect(rejections.single.reason, AttachmentRejectionReason.tooLarge);
    expect(rejections.single.maxBytes, FilePickerService.maxDocumentSize);
  });

  test('a 30 MiB pdf is refused at the 25 MiB workspace limit', () async {
    final file = await sized('thirty.pdf', 30 * 1024 * 1024);
    final rejections = <AttachmentRejection>[];
    final attachment = await FilePickerService().createFromFilePath(
      file.path,
      rejections: rejections,
    );
    expect(attachment, isNull);
    expect(rejections, hasLength(1));
    expect(rejections.single.reason, AttachmentRejectionReason.tooLarge);
    expect(rejections.single.maxBytes, 26214400);
  });

  test('a 20 MiB pdf is accepted with no rejection', () async {
    final file = await sized('twenty.pdf', 20 * 1024 * 1024);
    final rejections = <AttachmentRejection>[];
    final attachment = await FilePickerService().createFromFilePath(
      file.path,
      rejections: rejections,
    );
    expect(attachment?.name, 'twenty.pdf');
    expect(rejections, isEmpty);
  });

  test('a small text file is accepted with no rejection', () async {
    final file = await sized('notes.txt', 5);
    final rejections = <AttachmentRejection>[];
    final attachment = await FilePickerService().createFromFilePath(
      file.path,
      rejections: rejections,
    );
    expect(attachment?.name, 'notes.txt');
    expect(rejections, isEmpty);
  });

  test('a missing file is not reported as a rejection', () async {
    final rejections = <AttachmentRejection>[];
    final attachment = await FilePickerService().createFromFilePath(
      '${root.path}/gone.pdf',
      rejections: rejections,
    );
    expect(attachment, isNull);
    expect(rejections, isEmpty);
  });

  test('pickAnyFiles reports type and size refusals; rejectedFiles keeps '
      'type refusals only', () async {
    final xlsx = await sized('report.xlsx', 3);
    final big = await sized('big.pdf', FilePickerService.maxDocumentSize + 1);
    final ok = await sized('notes.txt', 5);
    final previous = FilePickerPlatform.instance;
    addTearDown(() => FilePickerPlatform.instance = previous);
    FilePickerPlatform.instance = _Picker([
      for (final file in [xlsx, big, ok])
        PlatformFile(
          path: file.path,
          name: file.uri.pathSegments.last,
          size: file.lengthSync(),
        ),
    ]);
    final rejectedFiles = <String>[];
    final rejections = <AttachmentRejection>[];
    final attachments = await FilePickerService().pickAnyFiles(
      rejectedFiles: rejectedFiles,
      rejections: rejections,
    );
    expect(attachments.map((a) => a.name), ['notes.txt']);
    expect(rejectedFiles, [xlsx.path]);
    expect(rejections.map((r) => (r.name, r.reason)), [
      ('report.xlsx', AttachmentRejectionReason.unsupportedType),
      ('big.pdf', AttachmentRejectionReason.tooLarge),
    ]);
  });
}
