// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../../features/chat/domain/conversation_icon_catalog.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'icon_model.dart';

/// Source labels are fixed tokens, never a title or a predicted topic.
enum IconSource { hermes, nativeFallback }

/// One lazy asynchronous asset load per app lifetime, with no topic telemetry.
/// Callers start this outside any UI or database transaction wait.
final class ConversationIconClassifier {
  ConversationIconClassifier({
    Future<Uint8List> Function()? loadAsset,
    this.loadWithin = const Duration(seconds: 5),
  }) : _loadAsset = loadAsset ?? _bundledAsset;

  static final shared = ConversationIconClassifier();
  final Future<Uint8List> Function() _loadAsset;
  final Duration loadWithin;
  Future<ConversationIconModel?>? _model;
  ConversationIconModel? _loaded;
  bool _loadFinished = false;
  String? _modelVersion;
  bool _loadTimedOut = false;

  /// The exact validated asset identity, independent of its format version.
  Future<String?> get modelVersion async {
    await _ensureModel();
    if (_loadTimedOut) throw TimeoutException('Icon model loading timed out');
    return _modelVersion;
  }

  Future<ConversationIconModel?> _ensureModel() async {
    if (_loadFinished) return _loaded;
    _loaded = await (_model ??= _load());
    _loadFinished = true;
    return _loaded;
  }

  static Future<Uint8List> _bundledAsset() async {
    final bytes = await rootBundle.load('assets/models/conversation_icons.bin');
    return bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
  }

  Future<ConversationIconModel?> _load() async {
    final stopwatch = Stopwatch()..start();
    var size = 0;
    AppLogger.instance.event(
      LogEvents.modelIconClassifierLoadStarted,
      fields: {
        'size': LogValue.count(0),
        'classes': LogValue.count(0),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
      },
    );
    try {
      final model = await bounded(
        () async {
          final bytes = await _loadAsset();
          size = bytes.length;
          final model = await _decodeInWorker(bytes);
          return (model: model, version: sha256.convert(bytes).toString());
        }(),
        within: loadWithin,
        onTimeout: LogEvents.modelIconClassifierLoadTimedOut,
        fields: {'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed)},
      );
      // Include Unicode table initialization in loading, not the first title.
      model.model.predict('warmup');
      _modelVersion = model.version;
      AppLogger.instance.event(
        LogEvents.modelIconClassifierLoadOk,
        fields: {
          'size': LogValue.count(size),
          'classes': LogValue.count(ConversationIconCatalog.entries.length),
          'buckets': LogValue.count(model.model.buckets),
          'dim': LogValue.count(model.model.dim),
          'temperature': LogValue.ratio(model.model.temperature),
          'formatVersion': LogValue.count(ConversationIconModel.formatVersion),
          'alwaysChoose': LogValue.flag(true),
          'hierarchical': LogValue.flag(model.model.hierarchical),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return model.model;
    } catch (error) {
      _loadTimedOut = error is TimeoutException;
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.modelIconClassifierLoadTimedOut
            : LogEvents.modelIconClassifierLoadFailed,
        fields: {
          'size': LogValue.count(size),
          'classes': LogValue.count(0),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          if (error is IconModelFormatException)
            'reason': LogValue.name(error.reason),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      return null;
    }
  }

  Future<String> choose(String title, {required IconSource source}) async {
    final sourceToken = source == IconSource.hermes
        ? 'hermes'
        : 'native_fallback';
    final stopwatch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.modelIconClassifierChooseStarted,
      fields: {'source': LogValue.token(sourceToken)},
    );
    // A completed load belongs to the app, not to the zone of its first caller.
    // Cache the value too, so later callers do not await an old zone's future.
    final model = await _ensureModel();
    final prediction = model?.predict(title);
    if (prediction == null) {
      AppLogger.instance.event(
        LogEvents.modelIconClassifierFallbackDegraded,
        fields: {
          'source': LogValue.token(sourceToken),
          'errorRuntimeType': LogValue.errorType(StateError('unavailable')),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          'confidenceBucket': LogValue.token('low'),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
    }
    AppLogger.instance.event(
      LogEvents.modelIconClassifierChooseOk,
      fields: {
        'source': LogValue.token(sourceToken),
        'confidenceBucket': LogValue.token(
          prediction?.confidenceBucket ?? 'low',
        ),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
      },
    );
    return prediction?.encoded ??
        ConversationIconCatalog.byKey('chats')!.encoded;
  }
}

final conversationIconClassifierProvider = Provider<ConversationIconClassifier>(
  (_) => ConversationIconClassifier.shared,
);

// Separate closure scope: never send a loader, Ref, logger sink or UI to a worker.
Future<ConversationIconModel> _decodeInWorker(Uint8List bytes) =>
    Isolate.run(() => ConversationIconModel.fromBytes(bytes));
