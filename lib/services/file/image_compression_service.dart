// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/utils/app_directories.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Provider for ImageCompressionService
final imageCompressionServiceProvider = Provider<ImageCompressionService>((
  ref,
) {
  return ImageCompressionService(
    identity: ref.watch(localDataIdentityProvider),
  );
});

/// Result of image compression
class CompressionResult {
  final String path;
  final int originalSize;
  final int compressedSize;
  final bool wasCompressed;

  CompressionResult({
    required this.path,
    required this.originalSize,
    required this.compressedSize,
    required this.wasCompressed,
  });

  double get compressionRatio =>
      originalSize > 0 ? compressedSize / originalSize : 1.0;

  String get savingsPercent {
    final savings = ((1 - compressionRatio) * 100).toStringAsFixed(0);
    return '$savings%';
  }
}

/// Service for compressing images before sending to API
class ImageCompressionService {
  ImageCompressionService({
    this.identity = const LocalDataIdentity.guest(),
    @visibleForTesting bool? useNativeCompression,
    @visibleForTesting this.onDartWork,
  }) : _useNativeCompression =
           useNativeCompression ??
           (Platform.isAndroid || Platform.isIOS || Platform.isMacOS);

  final LocalDataIdentity identity;
  final bool _useNativeCompression;

  /// Observes pixel stages in their executing isolate, without image content.
  @visibleForTesting
  final void Function(String phase)? onDartWork;

  // Compress images larger than 5 MB
  static const int compressionThreshold = 5 * 1024 * 1024;

  // Target max size after compression (approximately 3 MB)
  static const int targetMaxSize = 3 * 1024 * 1024;

  // Max dimension for compressed images
  static const int maxDimension = 2048;

  // Quality settings for different file sizes
  static const int qualityForLargeFiles = 70; // > 10 MB
  static const int qualityForMediumFiles = 80; // 5-10 MB
  static const int qualityForSmallFiles = 85; // < 5 MB

  /// Check if an image needs compression
  bool needsCompression(int fileSize) {
    return fileSize > compressionThreshold;
  }

  /// Get appropriate quality based on file size
  int _getQualityForSize(int fileSize) {
    if (fileSize > 10 * 1024 * 1024) {
      return qualityForLargeFiles;
    } else if (fileSize > compressionThreshold) {
      return qualityForMediumFiles;
    }
    return qualityForSmallFiles;
  }

  /// Compress an image file if needed
  /// Returns the path to the compressed image (or original if no compression)
  Future<CompressionResult> compressIfNeeded(String sourcePath) async {
    final logger = AppLogger.instance;
    final file = File(sourcePath);

    if (!await file.exists()) {
      logger.event(
        LogEvents.storageImageCompressionFailed,
        fields: {'reason': LogValue.token('source_missing')},
      );
      throw ImageCompressionException('Source file does not exist');
    }

    final originalSize = await file.length();
    // Skip compression for small files
    if (!needsCompression(originalSize)) {
      logger.event(
        LogEvents.storageImageCompressionTrace,
        fields: {
          'reason': LogValue.token('below_threshold'),
          'originalBytes': LogValue.count(originalSize),
        },
      );
      return CompressionResult(
        path: sourcePath,
        originalSize: originalSize,
        compressedSize: originalSize,
        wasCompressed: false,
      );
    }

    final compressionMethod = _useNativeCompression ? 'native' : 'dart';
    logger.event(
      LogEvents.storageImageCompressionStarted,
      fields: {
        'originalBytes': LogValue.count(originalSize),
        'method': LogValue.token(compressionMethod),
      },
    );

    final stopwatch = Stopwatch()..start();

    try {
      final compressedPath = _useNativeCompression
          ? await _compressImageNative(sourcePath, originalSize)
          : await _compressImageDart(sourcePath, originalSize);

      stopwatch.stop();
      final duration = stopwatch.elapsedMilliseconds;

      final compressedFile = File(compressedPath);
      final compressedSize = await compressedFile.length();
      logger.event(
        LogEvents.storageImageCompressionOk,
        fields: {
          'originalBytes': LogValue.count(originalSize),
          'compressedBytes': LogValue.count(compressedSize),
          'savings': LogValue.ratio(1 - compressedSize / originalSize),
          'durationMs': LogValue.elapsed(Duration(milliseconds: duration)),
        },
      );

      return CompressionResult(
        path: compressedPath,
        originalSize: originalSize,
        compressedSize: compressedSize,
        wasCompressed: true,
      );
    } catch (e, stackTrace) {
      stopwatch.stop();
      final duration = stopwatch.elapsedMilliseconds;

      logger.event(
        LogEvents.storageImageCompressionFailed,
        fields: {
          'originalBytes': LogValue.count(originalSize),
          'durationMs': LogValue.elapsed(Duration(milliseconds: duration)),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );

      // Return original on failure
      return CompressionResult(
        path: sourcePath,
        originalSize: originalSize,
        compressedSize: originalSize,
        wasCompressed: false,
      );
    }
  }

  /// Compress image bytes (e.g., from clipboard)
  Future<Uint8List?> compressBytes(
    Uint8List bytes, {
    int quality = 80,
    int maxWidth = maxDimension,
    int maxHeight = maxDimension,
  }) async {
    try {
      if (_useNativeCompression) {
        return await FlutterImageCompress.compressWithList(
          bytes,
          quality: quality,
          minWidth: maxWidth,
          minHeight: maxHeight,
          format: CompressFormat.jpeg,
        );
      } else {
        return await _compressBytesDart(bytes, quality, maxWidth, maxHeight);
      }
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.storageImageCompressionDegraded,
        fields: {'input': LogValue.token('bytes')},
        error: e,
        localErrorDetail: true,
      );
      return null;
    }
  }

  /// Fits a wire-only JPEG without touching the persisted attachment. The
  /// engine decodes at bounded resolution and applies EXIF orientation; fresh
  /// pixels strip metadata. Candidate JPEG encodes run in one worker isolate.
  /// If none fits, returns the smallest step so the request owner can reclaim
  /// budget from other images before deciding that the request cannot fit.
  Future<Uint8List> compressBytesForBudget(
    Uint8List bytes, {
    required int maxBytes,
  }) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final longest = descriptor.width > descriptor.height
          ? descriptor.width
          : descriptor.height;
      final scale = longest > maxDimension ? maxDimension / longest : 1.0;
      codec = await descriptor.instantiateCodec(
        targetWidth: (descriptor.width * scale).round().clamp(1, maxDimension),
        targetHeight: (descriptor.height * scale).round().clamp(
          1,
          maxDimension,
        ),
      );
      image = (await codec.getNextFrame()).image;
      final pixels = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      if (pixels == null) {
        throw ImageCompressionException('Image pixels unavailable');
      }
      return await compute(_compressBudgetPixels, (
        bytes: pixels.buffer.asUint8List(
          pixels.offsetInBytes,
          pixels.lengthInBytes,
        ),
        width: image.width,
        height: image.height,
        maxBytes: maxBytes,
      ), debugLabel: 'image_compression_budget');
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  /// Native compression using flutter_image_compress (Android/iOS/macOS)
  Future<String> _compressImageNative(
    String sourcePath,
    int originalSize,
  ) async {
    final cacheDir = await AppDirectories.getCacheDirectory(identity: identity);
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final extension = p.extension(sourcePath).toLowerCase();
    final format = extension == '.gif'
        ? CompressFormat.png
        : CompressFormat.jpeg;
    final targetExtension = format == CompressFormat.png ? 'png' : 'jpg';
    final targetPath =
        '${cacheDir.path}/compressed_$timestamp.$targetExtension';
    final quality = _getQualityForSize(originalSize);

    final result = await FlutterImageCompress.compressAndGetFile(
      sourcePath,
      targetPath,
      quality: quality,
      minWidth: maxDimension,
      minHeight: maxDimension,
      format: format,
      keepExif: false,
    );

    if (result == null) {
      throw ImageCompressionException('Native compression returned null');
    }

    // If still too large, try more aggressive compression
    final compressedSize = await result.length();
    if (compressedSize > targetMaxSize && quality > 50) {
      AppLogger.instance.event(
        LogEvents.storageImageCompressionTrace,
        fields: {'phase': LogValue.token('aggressive_pass')},
      );
      final moreCompressedPath =
          '${cacheDir.path}/compressed_${timestamp}_v2.jpg';

      final secondResult = await FlutterImageCompress.compressAndGetFile(
        result.path,
        moreCompressedPath,
        quality: 50,
        minWidth: 1600,
        minHeight: 1600,
        format: CompressFormat.jpeg,
        keepExif: false,
      );

      if (secondResult != null) {
        try {
          await File(result.path).delete();
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.storageImageCompressionCleanupDegraded,
            fields: {'phase': LogValue.token('native_intermediate')},
            error: error,
            stackTrace: stackTrace,
          );
          // Best-effort cleanup of intermediate file.
        }
        return secondResult.path;
      }
    }

    return result.path;
  }

  /// Pure Dart compression using image package (Windows/Linux)
  Future<String> _compressImageDart(String sourcePath, int originalSize) async {
    final cacheDir = await AppDirectories.getCacheDirectory(identity: identity);
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final targetPath = '${cacheDir.path}/compressed_$timestamp.jpg';

    final quality = _getQualityForSize(originalSize);

    AppLogger.instance.event(
      LogEvents.storageImageCompressionTrace,
      fields: {'method': LogValue.token('dart_worker')},
    );

    final bytes = await File(sourcePath).readAsBytes();
    final result = await compute(_compressDartPixels, (
      bytes: bytes,
      quality: quality,
      maxWidth: maxDimension,
      maxHeight: maxDimension,
      aggressive: true,
      observer: onDartWork,
    ), debugLabel: 'image_compression');
    if (result == null) {
      throw ImageCompressionException('Failed to decode image');
    }
    if (result.sourceWidth != result.width ||
        result.sourceHeight != result.height) {
      AppLogger.instance.event(
        LogEvents.storageImageCompressionTrace,
        fields: {
          'phase': LogValue.token('resize'),
          'sourceWidth': LogValue.count(result.sourceWidth),
          'sourceHeight': LogValue.count(result.sourceHeight),
          'targetWidth': LogValue.count(result.width),
          'targetHeight': LogValue.count(result.height),
        },
      );
    }
    final compressedBytes = result.bytes;

    // Write to file
    await File(targetPath).writeAsBytes(compressedBytes);

    if (result.moreBytes case final moreCompressedBytes?) {
      AppLogger.instance.event(
        LogEvents.storageImageCompressionTrace,
        fields: {'phase': LogValue.token('aggressive_pass')},
      );
      final moreCompressedPath =
          '${cacheDir.path}/compressed_${timestamp}_v2.jpg';

      await File(moreCompressedPath).writeAsBytes(moreCompressedBytes);

      try {
        await File(targetPath).delete();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.storageImageCompressionCleanupDegraded,
          fields: {'phase': LogValue.token('dart_intermediate')},
          error: error,
          stackTrace: stackTrace,
        );
        // Best-effort cleanup of intermediate file.
      }

      return moreCompressedPath;
    }

    return targetPath;
  }

  /// Compress bytes using Dart image package
  Future<Uint8List?> _compressBytesDart(
    Uint8List bytes,
    int quality,
    int maxWidth,
    int maxHeight,
  ) async {
    final result = await compute(_compressDartPixels, (
      bytes: bytes,
      quality: quality,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      aggressive: false,
      observer: onDartWork,
    ), debugLabel: 'image_compression_bytes');
    return result?.bytes;
  }
}

typedef _DartPixelRequest = ({
  Uint8List bytes,
  int quality,
  int maxWidth,
  int maxHeight,
  bool aggressive,
  void Function(String)? observer,
});

typedef _DartPixelResult = ({
  Uint8List bytes,
  Uint8List? moreBytes,
  int sourceWidth,
  int sourceHeight,
  int width,
  int height,
});

// Only encoded buffers and scalar diagnostics cross back to the UI isolate.
// Decoded pixels, both resizes and both JPEG passes stay in this worker.
_DartPixelResult? _compressDartPixels(_DartPixelRequest input) {
  input.observer?.call('decode');
  final image = img.decodeImage(input.bytes);
  if (image == null) return null;
  img.Image resize(img.Image source, int maxWidth, int maxHeight) {
    if (source.width <= maxWidth && source.height <= maxHeight) return source;
    input.observer?.call('resize');
    final aspectRatio = source.width / source.height;
    return source.width > source.height
        ? img.copyResize(
            source,
            width: maxWidth,
            height: (maxWidth / aspectRatio).round(),
          )
        : img.copyResize(
            source,
            width: (maxHeight * aspectRatio).round(),
            height: maxHeight,
          );
  }

  final resized = resize(image, input.maxWidth, input.maxHeight);
  input.observer?.call('encode');
  final bytes = img.encodeJpg(resized, quality: input.quality);
  Uint8List? moreBytes;
  if (input.aggressive &&
      bytes.length > ImageCompressionService.targetMaxSize &&
      input.quality > 50) {
    final smaller = resize(resized, 1600, 1600);
    input.observer?.call('encode');
    moreBytes = img.encodeJpg(smaller, quality: 50);
  }
  return (
    bytes: bytes,
    moreBytes: moreBytes,
    sourceWidth: image.width,
    sourceHeight: image.height,
    width: resized.width,
    height: resized.height,
  );
}

Uint8List _compressBudgetPixels(
  ({Uint8List bytes, int width, int height, int maxBytes}) input,
) {
  final oriented = img.Image.fromBytes(
    width: input.width,
    height: input.height,
    bytes: input.bytes.buffer,
    bytesOffset: input.bytes.offsetInBytes,
    numChannels: 4,
  );
  late Uint8List smallest;
  for (final edge in const [2048, 1600, 1280, 1024, 768]) {
    final scale =
        edge /
        (oriented.width > oriented.height ? oriented.width : oriented.height);
    final resized = scale >= 1
        ? oriented
        : img.copyResize(
            oriented,
            width: (oriented.width * scale).round().clamp(1, edge),
            height: (oriented.height * scale).round().clamp(1, edge),
          );
    for (final quality in const [85, 70, 55]) {
      final bytes = img.encodeJpg(
        resized,
        quality: quality,
        chroma: img.JpegChroma.yuv420,
      );
      if (bytes.length <= input.maxBytes) return bytes;
      smallest = bytes;
    }
  }
  return smallest;
}

/// Exception thrown when image compression fails
class ImageCompressionException with LoggableError implements Exception {
  final String message;

  ImageCompressionException(this.message);

  @override
  String get errorCode => AppErrorCode.fileImageCompressionFailureUnclassified;

  @override
  String toString() => 'ImageCompressionException: $message';
}
