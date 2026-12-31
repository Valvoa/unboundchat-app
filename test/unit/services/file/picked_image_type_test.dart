// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/native_file_delegate.dart';

class _UnreadableHeader extends NativeFileDelegate {
  _UnreadableHeader(super.native);

  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      Stream.error(FileSystemException('cannot read header', path));
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File photo;
  List<String>? selection;
  late Map options;
  late FilePickerService picker;
  final png = img.encodePng(img.Image(width: 4, height: 3, numChannels: 4));
  final opaque = img.encodePng(img.Image(width: 5, height: 2));
  final jpeg = img.encodeJpg(img.decodePng(opaque)!, quality: 85);

  setUp(() async {
    selection = null;
    root = await Directory.systemTemp.createTemp('picked-image-');
    photo = File('${root.path}/photo.png');
    const channel = MethodChannel('plugins.flutter.io/image_picker');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final paths = PathProviderPlatform.instance;
    messenger.setMockMethodCallHandler(channel, (call) async {
      options = call.arguments as Map;
      return call.method == 'pickMultiImage'
          ? selection ?? [photo.path]
          : photo.path;
    });
    PathProviderPlatform.instance = _Paths(root.path);
    AppDirectories.clearCache();
    addTearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      PathProviderPlatform.instance = paths;
      AppDirectories.clearCache();
      await root.delete(recursive: true);
    });
    picker = FilePickerService();
  });

  test('Android preserves separate picks from the same resized path', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    photo = File('${root.path}/scaled_photo.png');
    await photo.writeAsBytes(jpeg);
    final first = (await picker.pickImage(ImageSource.gallery))!;
    await photo.writeAsBytes(png);
    expect(await File(first.path).readAsBytes(), jpeg);
    selection = [photo.path, photo.path];
    final second = (await picker.pickMultipleImages()).single;
    await photo.writeAsBytes(opaque);
    expect(first.path, isNot(second.path));
    expect(first.name, 'scaled_photo.jpg');
    expect(second.name, 'scaled_photo.png');
    expect(await File(first.path).readAsBytes(), jpeg);
    expect(await File(second.path).readAsBytes(), png);
  });

  test(
    'Android keeps camera and gallery photos when the draft copy fails',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await File('${root.path}/local_data').create();
      photo = await File('${root.path}/scaled_photo.png').writeAsBytes(png);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final rejected = <AttachmentRejection>[];
      final camera = await picker.pickImage(ImageSource.camera);
      final gallery = await picker.pickMultipleImages(rejections: rejected);
      expect(
        [camera?.path, ...gallery.map((item) => item.path)],
        [photo.path, photo.path],
      );
      expect(camera!.onDiscard, isNull);
      expect(gallery.single.onDiscard, isNull);
      expect(rejected, isEmpty);
      expect(await photo.readAsBytes(), png);
      expect(
        logs.where((line) => line.contains('reason=photo_copy')),
        hasLength(2),
      );
      expect(logs.join(), isNot(contains(root.path)));
    },
  );

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.windows,
  ]) {
    test('ordinary chat limits bitmap sources on $platform', () async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final bitmap = Uint8List(25 * 1024 * 1024 + 1)
        ..setAll(0, img.encodeBmp(img.Image(width: 2, height: 2)));
      await photo.writeAsBytes(bitmap);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final attachments = [
        await picker.createFromFilePath(photo.path),
        await picker.createFromBytes(bytes: bitmap, mimeType: 'image/png'),
      ];
      if (platform == TargetPlatform.windows) {
        for (final attachment in attachments) {
          expect(attachment?.mimeType, 'image/png');
        }
      } else {
        expect(attachments, everyElement(isNull));
        expect(
          logs.where((line) => line.contains('reason=size_limit')),
          hasLength(2),
        );
      }
    });
  }

  for (final source in [...ImageSource.values, null]) {
    test(
      '${source ?? "multi"} requests native limits and labels the returned JPEG',
      () async {
        // Android may return JPEG bytes under the original PNG filename.
        await photo.writeAsBytes(jpeg);
        final result = source == null
            ? (await picker.pickMultipleImages()).single
            : (await picker.pickImage(source))!;
        expect(options['maxWidth'], 2048);
        expect(options['maxHeight'], 2048);
        expect(options['imageQuality'], 85);
        expect(result.mimeType, 'image/jpeg');
        expect(result.name, 'photo.jpg');
        expect(await File(result.path).readAsBytes(), jpeg);
      },
    );
  }

  test(
    'bitmap pixel limit admits a 600 dpi scan and rejects one pixel over',
    () {
      bool acceptsHeader(int width, int height) {
        // Only the BMP file header and 24-bit BITMAPINFOHEADER are needed.
        final header = Uint8List(54);
        final stride = ((width * 3 + 3) ~/ 4) * 4;
        ByteData.sublistView(header)
          ..setUint16(0, 0x4d42, Endian.little)
          ..setUint32(2, header.length + stride * height, Endian.little)
          ..setUint32(10, header.length, Endian.little)
          ..setUint32(14, 40, Endian.little)
          ..setInt32(18, width, Endian.little)
          ..setInt32(22, height, Endian.little)
          ..setUint16(26, 1, Endian.little)
          ..setUint16(28, 24, Endian.little);
        final info = img.BmpDecoder().startDecode(header)!;
        return FilePickerService.bitmapDimensionsAllowed(
          info.width,
          info.height,
        );
      }

      expect(acceptsHeader(5100, 6600), isTrue);
      expect(acceptsHeader(34952533, 1), isTrue);
      expect(acceptsHeader(34952534, 1), isFalse);
    },
  );

  test(
    'multi-photo selection keeps pictures beside an oversized bitmap',
    () async {
      final bitmap = img.encodeBmp(img.Image(width: 2, height: 2));
      final header = ByteData.sublistView(bitmap);
      header.setInt32(18, 8000, Endian.little);
      header.setInt32(22, 4500, Endian.little);
      final bad = await File('${root.path}/bad.bmp').writeAsBytes(bitmap);
      await photo.writeAsBytes(opaque);
      selection = [bad.path, photo.path];
      final rejected = <AttachmentRejection>[];
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await picker.pickMultipleImages(rejections: rejected);
      expect(result.single.path, photo.path);
      expect(await File(result.single.path).readAsBytes(), opaque);
      expect(rejected.single.name, 'bad.bmp');
      expect(rejected.single.reason, AttachmentRejectionReason.unsupportedType);
      expect(logs.join(), contains('reason=bitmap_conversion'));
      expect(logs.join(), isNot(contains(root.path)));
    },
  );

  test('small WebP keeps its original bytes', () async {
    // One opaque RGB pixel encoded with WebPEncodeLosslessRGB.
    final webp = base64Decode(
      'UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAdQvMrUt/+BiOh/AAA=',
    );
    await photo.writeAsBytes(webp);
    final result = (await picker.pickMultipleImages()).single;
    expect(result.mimeType, 'image/webp');
    expect(await File(result.path).readAsBytes(), webp);
  });

  test('small GIF keeps its original bytes', () async {
    final gif = img.encodeGif(img.Image(width: 3, height: 2));
    await photo.writeAsBytes(gif);
    final result = (await picker.pickMultipleImages()).single;
    expect(result.mimeType, 'image/gif');
    expect(await File(result.path).readAsBytes(), gif);
  });

  test('generic mif1 brand preserves an AVIF name', () {
    final header = [
      0,
      0,
      0,
      20,
      ...'ftypmif1'.codeUnits,
      0,
      0,
      0,
      0,
      ...'avif'.codeUnits,
    ];
    final image = FilePickerService.imageMetadata(
      header,
      'photo.avif',
      'image/avif',
    );
    expect(image.mimeType, 'image/avif');
    expect(image.name, 'photo.avif');
  });

  test('mif1 without a specific codec keeps the AVIF extension', () {
    final image = FilePickerService.imageMetadata(
      [0, 0, 0, 16, ...'ftypmif1'.codeUnits, 0, 0, 0, 0],
      'photo.avif',
      'image/avif',
    );
    expect(image, (name: 'photo.avif', mimeType: 'image/avif'));
  });

  for (final name in ['photo.jfif', 'photo']) {
    test('recognizes JPEG bytes in $name before classification', () async {
      final file = await File('${root.path}/$name').writeAsBytes(jpeg);
      final result = (await picker.createFromFilePath(file.path))!;
      expect(result.isImage, isTrue);
      expect(result.mimeType, 'image/jpeg');
      expect(result.name, 'photo.jpg');
    });
  }

  test('AVIF major brand overrides a PNG filename', () async {
    await photo.writeAsBytes([
      0,
      0,
      0,
      16,
      ...'ftypavif'.codeUnits,
      0,
      0,
      0,
      0,
    ]);
    final result = (await picker.createFromFilePath(photo.path))!;
    expect(result.name, 'photo.avif');
    expect(result.mimeType, 'image/avif');
  });

  test('RLE8 literal pixels are refused before conversion', () async {
    // BITMAPINFOHEADER with a black and white palette, four literal pixels,
    // end of row and end of bitmap.
    const pixels = [0, 4, 1, 0, 1, 0, 0, 0, 0, 1];
    const offset = 14 + 40 + 8;
    final bytes = Uint8List(offset + pixels.length);
    ByteData.sublistView(bytes)
      ..setUint16(0, 0x4d42, Endian.little)
      ..setUint32(2, bytes.length, Endian.little)
      ..setUint32(10, offset, Endian.little)
      ..setUint32(14, 40, Endian.little)
      ..setUint32(18, 4, Endian.little)
      ..setUint32(22, 1, Endian.little)
      ..setUint16(26, 1, Endian.little)
      ..setUint16(28, 8, Endian.little)
      ..setUint32(30, 1, Endian.little)
      ..setUint32(34, pixels.length, Endian.little)
      ..setUint32(46, 2, Endian.little)
      ..setUint32(58, 0x00ffffff, Endian.little);
    bytes.setAll(offset, pixels);
    await photo.writeAsBytes(bytes);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final rejected = <AttachmentRejection>[];
    expect(
      await picker.createFromFilePath(photo.path, rejections: rejected),
      isNull,
    );
    expect(rejected.single.reason, AttachmentRejectionReason.unsupportedType);
    expect(logs.join(), contains('reason=bitmap_conversion'));
    expect(await photo.readAsBytes(), bytes);
  });

  test('uncompressed and bit-field BMPs preserve pixel colors', () async {
    for (final compression in [0, 3]) {
      final bitmap = img.encodeBmp(
        img.Image(width: 2, height: 1, numChannels: compression == 0 ? 3 : 4)
          ..setPixelRgba(0, 0, 25, 120, 240, 255),
      );
      // The encoder defaults to BI_BITFIELDS even for 24-bit BGR.
      if (compression == 0) {
        ByteData.sublistView(bitmap).setUint32(30, 0, Endian.little);
      }
      expect(
        ByteData.sublistView(bitmap).getUint32(30, Endian.little),
        compression,
      );
      final png = await FilePickerService.bitmapToPng(bitmap);
      final pixel = img.decodePng(png)!.getPixel(0, 0);
      expect([pixel.r, pixel.g, pixel.b], [25, 120, 240]);
    }
  });

  test(
    'file and clipboard BMP become genuine PNG without changing source',
    () async {
      final bitmap = img.encodeBmp(
        img.Image(width: 3, height: 2)..setPixelRgb(1, 1, 25, 120, 240),
      );
      await photo.writeAsBytes(bitmap);
      for (final result in [
        await picker.createFromBytes(bytes: bitmap, mimeType: 'image/png'),
        await picker.createFromFilePath(photo.path),
      ]) {
        expect(result!.mimeType, 'image/png');
        expect(result.name, endsWith('.png'));
        final bytes = await File(result.path).readAsBytes();
        expect(result.size, bytes.length);
        expect(img.decodePng(bytes)?.getPixel(1, 1).b, 240);
      }
      expect(await photo.readAsBytes(), bitmap);
    },
  );

  test(
    'a BMP extension without bitmap bytes is refused before decoding',
    () async {
      final invalid = await File(
        '${root.path}/invalid.bmp',
      ).writeAsBytes([1, 2, 3]);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final rejections = <AttachmentRejection>[];
      expect(
        await picker.createFromFilePath(invalid.path, rejections: rejections),
        isNull,
      );
      expect(
        rejections.single.reason,
        AttachmentRejectionReason.unsupportedType,
      );
      expect(
        logs.join(),
        contains(
          'event=storage.file_validation.blocked reason=unsupported_type',
        ),
      );
    },
  );

  test('file and drop use JPEG bytes despite a PNG name', () async {
    await photo.writeAsBytes(jpeg);
    final result = (await picker.createFromFilePath(photo.path))!;
    expect(result.mimeType, 'image/jpeg');
    expect(result.name, 'photo.jpg');
    expect(await File(result.path).readAsBytes(), jpeg);
  });

  test('paste corrects both clipboard type and suggested extension', () async {
    final result = (await picker.createFromBytes(
      bytes: png,
      mimeType: 'image/jpeg',
      suggestedName: 'paste.jpg',
    ))!;
    expect(result.mimeType, 'image/png');
    expect(result.name, 'paste.png');
    expect(await File(result.path).readAsBytes(), png);
  });

  test(
    'unknown bytes keep both the supplied type and the original name',
    () async {
      await photo.writeAsBytes([1, 2, 3]);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = (await picker.createFromFilePath(
        photo.path,
        mimeType: 'image/webp',
      ))!;
      expect(result.mimeType, 'image/webp');
      expect(result.name, 'photo.png');
      final event = logs.singleWhere(
        (line) => line.contains('event=storage.file_picker.degraded'),
      );
      expect(event, contains('mode=image_header'));
      expect(event, contains('fallback=original_metadata'));
      expect(event, contains('reason=unknown_image_header'));
      expect(event, isNot(contains(photo.path)));
      expect(event, isNot(contains(result.name)));
    },
  );

  test(
    'unreadable header keeps the attachment and reports the fallback',
    () async {
      await photo.writeAsBytes(jpeg);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = (await IOOverrides.runZoned(
        () => picker.createFromFilePath(photo.path, mimeType: 'image/webp'),
        createFile: (path) => _UnreadableHeader(photo),
      ))!;
      expect(result.path, photo.path);
      expect(result.name, 'photo.png');
      final event = logs.singleWhere(
        (line) => line.contains('event=storage.file_picker.degraded'),
      );
      expect(event, contains('mode=image_header'));
      expect(event, contains('fallback=original_metadata'));
      expect(event, contains('reason=unreadable_image_header'));
      expect(event, isNot(contains(photo.path)));
      expect(event, isNot(contains(result.name)));
      expect(result.mimeType, 'image/webp');
      expect(result.size, jpeg.length);
    },
  );
}
