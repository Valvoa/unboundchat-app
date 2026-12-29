// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';

class _Picker extends FilePickerPlatform {
  _Picker(this.files);
  final List<PlatformFile> files;
  List<String>? extensions;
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
  }) async {
    extensions = allowedExtensions;
    return FilePickerResult(files);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    final parent = await Directory('build/audio-lane').create(recursive: true);
    root = await parent.createTemp('intake-');
  });
  tearDown(() => root.delete(recursive: true));

  for (final extension in [
    'wav',
    'mp3',
    'm4a',
    'aac',
    'ogg',
    'oga',
    'opus',
    'flac',
    'amr',
    '3ga',
  ]) {
    test('pasted or dropped .$extension is audio', () async {
      final file = File('${root.path}/speech.$extension');
      await file.writeAsBytes([1, 2, 3]);
      final attachment = await FilePickerService().createFromFilePath(
        file.path,
      );
      expect(attachment?.type, AttachmentType.audio);
      expect(attachment?.path, file.path);
    });
  }
  for (final mime in [
    'audio/wav',
    'audio/x-wav',
    'audio/mpeg',
    'audio/mp4',
    'audio/aac',
    'audio/ogg',
    'audio/opus',
    'audio/flac',
    'audio/amr',
    'audio/3gpp',
    'audio/webm',
    'Audio/WAV; codecs=1',
  ]) {
    test('platform MIME $mime survives intake without a suffix', () async {
      final file = File('${root.path}/shared')..writeAsBytesSync([1, 2, 3]);
      final result = await FilePickerService().createFromFilePath(
        file.path,
        mimeType: mime,
      );
      expect(result?.type, AttachmentType.audio);
      expect(result?.mimeType, mime);
    });
  }
  test('picker classifies every unambiguous audio extension', () async {
    final previous = FilePickerPlatform.instance;
    addTearDown(() => FilePickerPlatform.instance = previous);
    final files = <PlatformFile>[];
    for (final ext in [
      'wav',
      'mp3',
      'm4a',
      'aac',
      'ogg',
      'oga',
      'opus',
      'flac',
      'amr',
      '3ga',
    ]) {
      final file = File('${root.path}/speech.$ext')
        ..writeAsBytesSync([1, 2, 3]);
      files.add(PlatformFile(name: 'speech.$ext', path: file.path, size: 3));
    }
    final picker = _Picker(files);
    FilePickerPlatform.instance = picker;
    final result = await FilePickerService().pickAnyFiles();
    expect(result, hasLength(10));
    expect(result.map((file) => file.type), everyElement(AttachmentType.audio));
    final documents = await FilePickerService().pickDocuments(
      allowedExtensions: ['pdf'],
    );
    expect(
      picker.extensions,
      containsAll(['pdf', 'wav', 'mp3', '3gp', 'webm']),
    );
    expect(
      documents.map((file) => file.type),
      everyElement(AttachmentType.audio),
    );
  });
  test('audio-only WebM is audio; a video track keeps it a document', () async {
    for (final video in [false, true]) {
      // EBML Segment -> Tracks -> TrackEntry -> TrackType.
      final tracks = [
        0xae,
        0x83,
        0x83,
        0x81,
        0x02,
        if (video) ...[0xae, 0x83, 0x83, 0x81, 0x01],
      ];
      final file = File('${root.path}/track.webm')
        ..writeAsBytesSync([
          0x1a,
          0x45,
          0xdf,
          0xa3,
          0x80,
          0x18,
          0x53,
          0x80,
          0x67,
          0xff,
          0x16,
          0x54,
          0xae,
          0x6b,
          0x80 | tracks.length,
          ...tracks,
        ]);
      final result = await FilePickerService().createFromFilePath(file.path);
      expect(
        result?.type,
        video ? AttachmentType.document : AttachmentType.audio,
      );
    }
  });
  test('unknown-length WebM segment keeps tracks after metadata', () async {
    final file = File('${root.path}/browser.webm')
      ..writeAsBytesSync([
        0x18,
        0x53,
        0x80,
        0x67,
        0xff,
        0xec,
        0x41,
        0,
        ...List<int>.filled(256, 0),
        0x16,
        0x54,
        0xae,
        0x6b,
        0x85,
        0xae,
        0x83,
        0x83,
        0x81,
        2,
      ]);
    final result = await FilePickerService().createFromFilePath(file.path);
    expect(result?.type, AttachmentType.audio);
  });
  test('3GP audio track is found after a large media payload', () async {
    List<int> box(String type, List<int> payload) {
      final size = 8 + payload.length;
      return [
        size >> 24 & 255,
        size >> 16 & 255,
        size >> 8 & 255,
        size & 255,
        ...type.codeUnits,
        ...payload,
      ];
    }

    for (final video in [false, true]) {
      final handler = box('hdlr', [
        ...List<int>.filled(8, 0),
        ...'soun'.codeUnits,
      ]);
      final tracks = [
        box('trak', box('mdia', handler)),
        if (video)
          box(
            'trak',
            box(
              'mdia',
              box('hdlr', [...List<int>.filled(8, 0), ...'vide'.codeUnits]),
            ),
          ),
      ];
      final file = File('${root.path}/shared.3gp')
        ..writeAsBytesSync([
          ...box('ftyp', '3gp4'.codeUnits),
          ...box('mdat', List<int>.filled(300000, 0)),
          ...box('moov', tracks.expand((item) => item).toList()),
        ]);
      final result = await FilePickerService().createFromFilePath(file.path);
      expect(
        result?.type,
        video ? AttachmentType.document : AttachmentType.audio,
      );
      if (!video) expect(result?.mimeType, 'audio/3gpp');
    }
  });
  test(
    'audio byte reader bounds a source that grew past the picker limit',
    () async {
      final file = File('${root.path}/growing.wav');
      final handle = file.openSync(mode: FileMode.write);
      handle.truncateSync(FilePickerService.maxDocumentSize + 1024 * 1024);
      handle.closeSync();
      final bytes = await FilePickerService.readAudioBytes(file.path);
      expect(bytes.length, FilePickerService.maxDocumentSize + 1);
    },
  );
  for (final extension in ['txt', 'pdf', 'mp4', 'webm', '3gp']) {
    test('non-audio .$extension stays a document', () async {
      final file = File('${root.path}/document.$extension');
      await file.writeAsBytes([1, 2, 3]);
      final attachment = await FilePickerService().createFromFilePath(
        file.path,
      );
      expect(attachment?.type, AttachmentType.document);
    });
  }
}
