// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../agent/browser/agent_browser_session_service.dart'
    show BrowserUrlPolicy;
import 'public_url_fetch_transport.dart';

/// Stops an image load when its screen is disposed or starts loading a new URL.
class PublicImageLoadCancellation {
  final Set<void Function()> _listeners = {};
  var _isCancelled = false;

  bool get isCancelled => _isCancelled;

  void cancel() {
    if (_isCancelled) return;
    _isCancelled = true;
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
    _listeners.clear();
  }

  void _addListener(void Function() listener) {
    if (_isCancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void _removeListener(void Function() listener) {
    _listeners.remove(listener);
  }
}

/// Encoded image bytes that passed URL, response, size, MIME, and decode checks.
class PublicImageData {
  const PublicImageData({required this.bytes, required this.mimeType});

  final Uint8List bytes;
  final String mimeType;
}

/// A bounded image-load rejection that never includes the requested URL.
class PublicImageLoadException implements Exception {
  const PublicImageLoadException(this.failure);

  final PublicImageLoadFailure failure;

  @override
  String toString() => 'PublicImageLoadException(${failure.name})';
}

enum PublicImageLoadFailure {
  blockedUrl,
  blockedRedirect,
  invalidRedirect,
  redirectLimit,
  httpStatus,
  unsupportedImageMime,
  invalidContentLength,
  contentLengthMismatch,
  imageTooLarge,
  receiveTimeout,
  totalTimeout,
  cancelled,
  bodyReadFailed,
  invalidDataUrl,
  invalidImageBody,
  imageMimeMismatch,
  decodedImageTooLarge,
}

/// Loads untrusted public images without allowing local-network access.
class PublicImageLoader {
  PublicImageLoader({
    PublicUrlFetchTransport? transport,
    this.maxByteCount = 20 * 1024 * 1024,
    this.maxPixelCount = 32 * 1024 * 1024,
    this.maxRedirects = 3,
    this.totalTimeout = const Duration(seconds: 30),
    this.receiveIdleTimeout = const Duration(seconds: 15),
  }) : assert(maxByteCount >= 0),
       assert(maxPixelCount >= 0),
       assert(maxRedirects >= 0),
       _transport = transport ?? PublicUrlFetchTransport();

  final PublicUrlFetchTransport _transport;
  final int maxByteCount;
  final int maxPixelCount;
  final int maxRedirects;
  final Duration totalTimeout;
  final Duration receiveIdleTimeout;

  static const _redirectStatuses = {
    HttpStatus.movedPermanently,
    HttpStatus.found,
    HttpStatus.seeOther,
    HttpStatus.temporaryRedirect,
    HttpStatus.permanentRedirect,
  };

  Future<PublicImageData> load(
    String source, {
    Uint8List? cachedBytes,
    PublicImageLoadCancellation? cancellation,
  }) async {
    final abort = _ImageLoadAbort();
    void cancelLoad() {
      abort.abort(
        const PublicImageLoadException(PublicImageLoadFailure.cancelled),
      );
    }

    cancellation?._addListener(cancelLoad);
    if (cancellation?.isCancelled ?? false) cancelLoad();
    final deadline = Timer(
      totalTimeout,
      () => abort.abort(
        const PublicImageLoadException(PublicImageLoadFailure.totalTimeout),
      ),
    );

    try {
      abort.throwIfAborted();
      if (cachedBytes != null) {
        return await abort.race(
          _validateImageBytes(
            cachedBytes,
            declaredMimeType: null,
            abort: abort,
          ),
        );
      }
      if (source.startsWith('data:')) {
        return await abort.race(_loadDataUri(source, abort));
      }
      return await _loadNetworkImage(source, abort);
    } finally {
      deadline.cancel();
      cancellation?._removeListener(cancelLoad);
    }
  }

  Future<PublicImageData> _loadDataUri(
    String source,
    _ImageLoadAbort abort,
  ) async {
    final commaIndex = source.indexOf(',');
    if (commaIndex <= 5) {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.invalidDataUrl,
      );
    }
    final metadata = source.substring(5, commaIndex).toLowerCase();
    final metadataParts = metadata.split(';');
    if (metadataParts.length != 2 || metadataParts[1] != 'base64') {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.invalidDataUrl,
      );
    }
    final declaredMimeType = _normalizeMimeType(metadataParts.first);
    if (!_isSupportedMimeType(declaredMimeType)) {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.unsupportedImageMime,
      );
    }

    final encodedLimit = ((maxByteCount + 2) ~/ 3) * 4;
    final rawBody = source.substring(commaIndex + 1);
    if (rawBody.length > encodedLimit + 4096) {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.imageTooLarge,
      );
    }

    final normalized = StringBuffer();
    var encodedCharacterCount = 0;
    for (final codeUnit in rawBody.codeUnits) {
      abort.throwIfAborted();
      if (_isAsciiWhitespace(codeUnit)) continue;
      if (!_isBase64Character(codeUnit)) {
        throw const PublicImageLoadException(
          PublicImageLoadFailure.invalidDataUrl,
        );
      }
      encodedCharacterCount += 1;
      if (encodedCharacterCount > encodedLimit) {
        throw const PublicImageLoadException(
          PublicImageLoadFailure.imageTooLarge,
        );
      }
      normalized.writeCharCode(codeUnit);
    }
    if (encodedCharacterCount == 0 || encodedCharacterCount % 4 != 0) {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.invalidDataUrl,
      );
    }

    final encoded = normalized.toString();
    final padding = encoded.endsWith('==')
        ? 2
        : encoded.endsWith('=')
        ? 1
        : 0;
    final decodedLength = encoded.length ~/ 4 * 3 - padding;
    if (decodedLength > maxByteCount) {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.imageTooLarge,
      );
    }

    Uint8List bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.invalidDataUrl,
      );
    }
    return _validateImageBytes(
      bytes,
      declaredMimeType: declaredMimeType,
      abort: abort,
    );
  }

  Future<PublicImageData> _loadNetworkImage(
    String source,
    _ImageLoadAbort abort,
  ) async {
    var currentUri = _validateNetworkUrl(source, redirect: false);
    var redirectCount = 0;

    while (true) {
      PublicUrlFetchResponse? response;
      try {
        response = await _openResponse(currentUri, abort);
        if (_redirectStatuses.contains(response.statusCode)) {
          final location = response.header(HttpHeaders.locationHeader);
          if (location == null || location.trim().isEmpty) {
            throw const PublicImageLoadException(
              PublicImageLoadFailure.invalidRedirect,
            );
          }
          if (redirectCount >= maxRedirects) {
            throw const PublicImageLoadException(
              PublicImageLoadFailure.redirectLimit,
            );
          }
          final redirected = currentUri.resolve(location.trim());
          currentUri = _validateNetworkUrl(
            redirected.toString(),
            redirect: true,
          );
          redirectCount += 1;
          continue;
        }

        if (response.statusCode < 200 || response.statusCode >= 300) {
          throw const PublicImageLoadException(
            PublicImageLoadFailure.httpStatus,
          );
        }

        final declaredMimeType = _normalizeMimeType(
          response.header(HttpHeaders.contentTypeHeader),
        );
        if (!_isSupportedMimeType(declaredMimeType)) {
          throw const PublicImageLoadException(
            PublicImageLoadFailure.unsupportedImageMime,
          );
        }

        final contentLengthHeader = response.header(
          HttpHeaders.contentLengthHeader,
        );
        int? advertisedLength;
        if (contentLengthHeader != null) {
          advertisedLength = int.tryParse(contentLengthHeader.trim());
          if (advertisedLength == null || advertisedLength < 0) {
            throw const PublicImageLoadException(
              PublicImageLoadFailure.invalidContentLength,
            );
          }
          if (advertisedLength > maxByteCount) {
            throw const PublicImageLoadException(
              PublicImageLoadFailure.imageTooLarge,
            );
          }
        }

        final bytes = await _readBody(response.body, abort);
        if (!response.isBodyDecompressed &&
            advertisedLength != null &&
            advertisedLength != bytes.length) {
          throw const PublicImageLoadException(
            PublicImageLoadFailure.contentLengthMismatch,
          );
        }
        return await abort.race(
          _validateImageBytes(
            bytes,
            declaredMimeType: declaredMimeType,
            abort: abort,
          ),
        );
      } finally {
        await response?.close();
      }
    }
  }

  Uri _validateNetworkUrl(String source, {required bool redirect}) {
    final validation = BrowserUrlPolicy.validate(source);
    final uri = validation.navigationUri;
    if (uri == null) {
      throw PublicImageLoadException(
        redirect
            ? PublicImageLoadFailure.blockedRedirect
            : PublicImageLoadFailure.blockedUrl,
      );
    }
    return uri;
  }

  Future<PublicUrlFetchResponse> _openResponse(
    Uri uri,
    _ImageLoadAbort abort,
  ) async {
    abort.throwIfAborted();
    // The transport owns DNS/socket/request cancellation and joins its actual
    // effect. Await it directly so a deadline cannot orphan a late response.
    PublicUrlFetchResponse response;
    try {
      response = await _transport.get(uri, cancellationSignal: abort.signal);
    } on PublicUrlFetchCancelled {
      abort.throwIfAborted();
      rethrow;
    }
    if (abort.isAborted) {
      await response.close();
      abort.throwIfAborted();
    }
    return response;
  }

  Future<Uint8List> _readBody(
    Stream<List<int>> body,
    _ImageLoadAbort abort,
  ) async {
    final bytes = BytesBuilder(copy: false);
    final result = Completer<Uint8List>();
    Timer? idleTimer;
    StreamSubscription<List<int>>? subscription;

    void completeError(Object error, [StackTrace? stackTrace]) {
      if (result.isCompleted) return;
      idleTimer?.cancel();
      if (stackTrace == null) {
        result.completeError(error);
      } else {
        result.completeError(error, stackTrace);
      }
    }

    void startIdleTimer() {
      idleTimer?.cancel();
      idleTimer = Timer(
        receiveIdleTimeout,
        () => completeError(
          const PublicImageLoadException(PublicImageLoadFailure.receiveTimeout),
        ),
      );
    }

    void abortRead() {
      completeError(abort.error);
    }

    abort.addListener(abortRead);
    startIdleTimer();
    try {
      subscription = body.listen(
        (chunk) {
          if (result.isCompleted) return;
          startIdleTimer();
          if (chunk.length > maxByteCount - bytes.length) {
            completeError(
              const PublicImageLoadException(
                PublicImageLoadFailure.imageTooLarge,
              ),
            );
            return;
          }
          bytes.add(chunk);
        },
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentImageReadTimedOut
                : LogEvents.agentImageReadDegraded,
            fields: asyncFailureFields(
              error,
              source: 'public_image_loader',
              operation: 'read_body',
              category: 'agent',
            ),
          );

          completeError(
            const PublicImageLoadException(
              PublicImageLoadFailure.bodyReadFailed,
            ),
            stackTrace,
          );
        },
        onDone: () {
          if (result.isCompleted) return;
          idleTimer?.cancel();
          result.complete(bytes.takeBytes());
        },
      );
      if (abort.isAborted) abortRead();
      return await result.future;
    } finally {
      idleTimer?.cancel();
      abort.removeListener(abortRead);
      await subscription?.cancel();
    }
  }

  Future<PublicImageData> _validateImageBytes(
    Uint8List bytes, {
    required String? declaredMimeType,
    required _ImageLoadAbort abort,
  }) async {
    if (bytes.length > maxByteCount) {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.imageTooLarge,
      );
    }
    if (bytes.isEmpty) {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.invalidImageBody,
      );
    }
    final detectedMimeType = _detectMimeType(bytes);
    if (detectedMimeType == null) {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.invalidImageBody,
      );
    }
    if (declaredMimeType != null && declaredMimeType != detectedMimeType) {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.imageMimeMismatch,
      );
    }

    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.FrameInfo? firstFrame;
    try {
      abort.throwIfAborted();
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final width = descriptor.width;
      final height = descriptor.height;
      if (width <= 0 || height <= 0 || width > maxPixelCount ~/ height) {
        throw const PublicImageLoadException(
          PublicImageLoadFailure.decodedImageTooLarge,
        );
      }

      abort.throwIfAborted();
      final targetWidth = width > 64 ? 64 : width;
      codec = await descriptor.instantiateCodec(targetWidth: targetWidth);
      firstFrame = await codec.getNextFrame();
      abort.throwIfAborted();
    } on PublicImageLoadException {
      rethrow;
    } on Object {
      throw const PublicImageLoadException(
        PublicImageLoadFailure.invalidImageBody,
      );
    } finally {
      firstFrame?.image.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }

    return PublicImageData(bytes: bytes, mimeType: detectedMimeType);
  }

  static String? _normalizeMimeType(String? rawMimeType) {
    if (rawMimeType == null) return null;
    final normalized = rawMimeType.split(';').first.trim().toLowerCase();
    return normalized == 'image/jpg' ? 'image/jpeg' : normalized;
  }

  static bool _isSupportedMimeType(String? mimeType) {
    return mimeType == 'image/png' ||
        mimeType == 'image/jpeg' ||
        mimeType == 'image/gif' ||
        mimeType == 'image/webp';
  }

  static String? _detectMimeType(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4e &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0d &&
        bytes[5] == 0x0a &&
        bytes[6] == 0x1a &&
        bytes[7] == 0x0a) {
      return 'image/png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xff &&
        bytes[1] == 0xd8 &&
        bytes[2] == 0xff) {
      return 'image/jpeg';
    }
    if (bytes.length >= 6) {
      final signature = ascii.decode(bytes.sublist(0, 6), allowInvalid: true);
      if (signature == 'GIF87a' || signature == 'GIF89a') {
        return 'image/gif';
      }
    }
    if (bytes.length >= 12 &&
        ascii.decode(bytes.sublist(0, 4), allowInvalid: true) == 'RIFF' &&
        ascii.decode(bytes.sublist(8, 12), allowInvalid: true) == 'WEBP') {
      return 'image/webp';
    }
    return null;
  }

  static bool _isAsciiWhitespace(int codeUnit) {
    return codeUnit == 0x20 ||
        codeUnit == 0x09 ||
        codeUnit == 0x0a ||
        codeUnit == 0x0d;
  }

  static bool _isBase64Character(int codeUnit) {
    return (codeUnit >= 0x41 && codeUnit <= 0x5a) ||
        (codeUnit >= 0x61 && codeUnit <= 0x7a) ||
        (codeUnit >= 0x30 && codeUnit <= 0x39) ||
        codeUnit == 0x2b ||
        codeUnit == 0x2f ||
        codeUnit == 0x3d;
  }
}

class _ImageLoadAbort {
  final _signal = Completer<void>();
  Future<void> get signal => _signal.future;
  final Set<void Function()> _listeners = {};
  PublicImageLoadException? _error;

  bool get isAborted => _error != null;
  PublicImageLoadException get error =>
      _error ??
      const PublicImageLoadException(PublicImageLoadFailure.cancelled);

  void abort(PublicImageLoadException error) {
    if (_error != null) return;
    _error = error;
    _signal.complete();
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
    _listeners.clear();
  }

  void throwIfAborted() {
    if (_error != null) throw _error!;
  }

  void addListener(void Function() listener) {
    if (_error != null) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  Future<T> race<T>(Future<T> operation) {
    // Observe late completion even when cancellation won before this call.
    final result = Completer<T>();

    void abortOperation() {
      if (!result.isCompleted) result.completeError(error);
    }

    addListener(abortOperation);
    unawaited(
      operation.then(
        (value) {
          removeListener(abortOperation);
          if (!result.isCompleted) result.complete(value);
        },
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentImageReadTimedOut
                : LogEvents.agentImageReadDegraded,
            fields: asyncFailureFields(
              error,
              source: 'public_image_loader',
              operation: 'race',
              category: 'agent',
            ),
          );

          removeListener(abortOperation);
          if (!result.isCompleted) result.completeError(error, stackTrace);
        },
      ),
    );
    return result.future;
  }
}
