// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mime/mime.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/file/image_compression_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class _TestPathProvider extends PathProviderPlatform {
  _TestPathProvider(this.root);

  final String root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

final class _ValidatingImageCompressor extends UnsupportedFlutterImageCompress {
  final FlutterImageCompressValidator _validator =
      FlutterImageCompressValidator(const MethodChannel('test_image_compress'));

  @override
  FlutterImageCompressValidator get validator => _validator;

  @override
  Future<XFile?> compressAndGetFile(
    String path,
    String targetPath, {
    int minWidth = 1920,
    int minHeight = 1080,
    int inSampleSize = 1,
    int quality = 95,
    int rotate = 0,
    bool autoCorrectionAngle = true,
    CompressFormat format = CompressFormat.jpeg,
    bool keepExif = false,
    int numberOfRetries = 5,
  }) async {
    validator.checkFileNameAndFormat(targetPath, format);
    await File(targetPath).writeAsBytes(const [0x89, 0x50, 0x4E, 0x47]);
    return XFile(targetPath);
  }
}

void Function(String) _observeOn(SendPort port) =>
    (phase) => port.send([phase, Isolate.current.hashCode]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PathProviderPlatform previousPathProvider;
  late FlutterImageCompressPlatform previousCompressor;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('image-compression-test-');
    previousPathProvider = PathProviderPlatform.instance;
    previousCompressor = FlutterImageCompressPlatform.instance;
    PathProviderPlatform.instance = _TestPathProvider(root.path);
    FlutterImageCompressPlatform.instance = _ValidatingImageCompressor();
    AppDirectories.clearCache();
  });

  tearDown(() async {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previousPathProvider;
    FlutterImageCompressPlatform.instance = previousCompressor;
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('native GIF conversion uses a PNG target and MIME type', () async {
    final source = File('${root.path}/large.gif');
    final handle = await source.open(mode: FileMode.write);
    await handle.truncate(ImageCompressionService.compressionThreshold + 1);
    await handle.close();

    final result = await ImageCompressionService(
      useNativeCompression: true,
    ).compressIfNeeded(source.path);

    expect(result.wasCompressed, isTrue);
    expect(result.path, endsWith('.png'));
    expect(lookupMimeType(result.path), 'image/png');
  });

  test('desktop file pixel stages execute in one worker isolate', () async {
    final source = File('${root.path}/large.png');
    // A small compressed PNG can still hold a large pixel grid. Padding keeps
    // this fixture cheap while exercising the real >5 MiB admission path.
    await source.writeAsBytes(
      img.encodePng(img.Image(width: 2100, height: 1400)),
    );
    final handle = await source.open(mode: FileMode.append);
    await handle.truncate(ImageCompressionService.compressionThreshold + 1);
    await handle.close();
    final original = await source.readAsBytes();
    final port = ReceivePort();
    final stages = <String, Set<int>>{};
    final listener = port.listen((dynamic event) {
      final values = event as List;
      stages.putIfAbsent(values[0] as String, () => {}).add(values[1] as int);
    });
    addTearDown(() async {
      await listener.cancel();
      port.close();
    });
    final sender = port.sendPort;
    final identity = LocalDataIdentity.authenticated(
      'compression-test-account',
    );
    final result = await ImageCompressionService(
      identity: identity,
      useNativeCompression: false,
      onDartWork: _observeOn(sender),
    ).compressIfNeeded(source.path);
    await Future<void>.delayed(Duration.zero);
    expect(result.wasCompressed, isTrue);
    expect(result.path, contains('/accounts/${identity.namespace}/'));
    final output = img.decodeJpg(await File(result.path).readAsBytes())!;
    expect(output.width, 2048);
    expect(output.height, 1365);
    expect(await source.readAsBytes(), original);
    expect(stages.keys, containsAll(['decode', 'resize', 'encode']));
    final workers = stages.values.expand((ids) => ids).toSet();
    expect(workers, hasLength(1), reason: 'All pixel stages share one worker');
    expect(workers, isNot(contains(Isolate.current.hashCode)));
  });

  test(
    'desktop clipboard resize and encode execute off the caller isolate',
    () async {
      final bytes = img.encodePng(img.Image(width: 100, height: 50));
      final port = ReceivePort();
      final events = <List>[];
      final listener = port.listen(
        (dynamic event) => events.add(event as List),
      );
      addTearDown(() async {
        await listener.cancel();
        port.close();
      });
      final sender = port.sendPort;
      final result = await ImageCompressionService(
        useNativeCompression: false,
        onDartWork: _observeOn(sender),
      ).compressBytes(bytes, maxWidth: 40, maxHeight: 40);
      await Future<void>.delayed(Duration.zero);
      final decoded = img.decodeJpg(result!)!;
      expect(decoded.width, 40);
      expect(decoded.height, 20);
      expect(events.map((e) => e[0]), ['decode', 'resize', 'encode']);
      expect(events.map((e) => e[1]).toSet(), hasLength(1));
      expect(
        events.map((e) => e[1]),
        isNot(contains(Isolate.current.hashCode)),
      );
    },
  );

  test('desktop aggressive JPEG pass stays in the same worker', () async {
    final image = img.Image(width: 2049, height: 2049);
    final random = Random(42);
    final pixels = image.data!.toUint8List();
    for (var i = 0; i < pixels.length; i++) {
      pixels[i] = random.nextInt(256);
    }
    final source = File('${root.path}/noise.bmp');
    await source.writeAsBytes(img.encodeBmp(image));
    final port = ReceivePort();
    final events = <List>[];
    final listener = port.listen((dynamic event) => events.add(event as List));
    addTearDown(() async {
      await listener.cancel();
      port.close();
    });
    final result = await ImageCompressionService(
      useNativeCompression: false,
      onDartWork: _observeOn(port.sendPort),
    ).compressIfNeeded(source.path);
    await Future<void>.delayed(Duration.zero);
    expect(result.wasCompressed, isTrue);
    expect(result.path, endsWith('_v2.jpg'));
    final decoded = img.decodeJpg(await File(result.path).readAsBytes())!;
    expect(decoded.width, 1600);
    expect(decoded.height, 1600);
    expect(events.map((e) => e[0]), [
      'decode',
      'resize',
      'encode',
      'resize',
      'encode',
    ]);
    expect(events.map((e) => e[1]).toSet(), hasLength(1));
    expect(events.map((e) => e[1]), isNot(contains(Isolate.current.hashCode)));
    final intermediate = result.path.replaceFirst('_v2.jpg', '.jpg');
    expect(await File(intermediate).exists(), isFalse);
  });

  test(
    'desktop decode failure returns original and emits failure diagnostics',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final source = File('${root.path}/invalid.png');
      await source.writeAsBytes([1, 2, 3]);
      final handle = await source.open(mode: FileMode.append);
      await handle.truncate(ImageCompressionService.compressionThreshold + 1);
      await handle.close();
      final result = await ImageCompressionService(
        useNativeCompression: false,
      ).compressIfNeeded(source.path);
      expect(result.wasCompressed, isFalse);
      expect(result.path, source.path);
      expect(
        logs.join('\n'),
        contains('event=storage.image_compression.failed'),
      );
      expect(
        logs.join('\n'),
        contains('file_image_compression_failure_unclassified'),
      );
      expect(logs.join('\n'), isNot(contains(source.path)));
    },
  );
}
