// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../../../core/errors/exceptions.dart';

import '../../../../api/openrouter_service.dart'
    show OpenRouterException, ApiErrorCode;

/// One bounded audio request; the owner can stop the actual provider call.
class AudioTranscriptionInput {
  const AudioTranscriptionInput({
    required this.bytes,
    required this.format,
    required this.cancelToken,
    required this.checkCurrent,
    this.language,
  });
  final Uint8List bytes;
  final String format;
  final String? language;
  final CancelToken cancelToken;
  final void Function() checkCurrent;
}

/// Transcript text and only the metadata actually returned by the helper.
class AudioTranscript {
  const AudioTranscript(this.text, {this.language, this.duration});
  final String text;
  final String? language;
  final Duration? duration;
}

/// Boundary to the configured provider, also used by controlled tool tests.
abstract interface class AudioTranscriber {
  Future<AudioTranscript> transcribe(AudioTranscriptionInput input);
}

/// Normalize transport deadlines before bounded assigns the log outcome.
Future<T> normalizeAudioTimeout<T>(Future<T> Function() request) async {
  try {
    return await request();
  } on OpenRouterException catch (error) {
    if (error.code == ApiErrorCode.timeout ||
        error.statusCode == 408 ||
        error.statusCode == 504) {
      throw TimeoutException('audio_provider_timeout');
    }
    rethrow;
  } on LoggableError catch (error) {
    // Direct clients expose the same stable timeout code after translation.
    if (error.errorCode == AppErrorCode.providerTimeout) {
      throw TimeoutException('audio_provider_timeout');
    }
    rethrow;
  } on DioException catch (error) {
    // Parent deadlines stop the actual transport by cancelling its token.
    // Keep that timeout UNKNOWN when the stream reports the resulting stop.
    final deadlineCancellation =
        error.type == DioExceptionType.cancel && error.error == 'audio_timeout';
    if (deadlineCancellation ||
        {
          DioExceptionType.connectionTimeout,
          DioExceptionType.sendTimeout,
          DioExceptionType.receiveTimeout,
        }.contains(error.type)) {
      throw TimeoutException('audio_provider_timeout');
    }
    rethrow;
  }
}

/// Every successfully completed piece contained no speech.
class AudioNoSpeechException implements Exception {
  const AudioNoSpeechException();
}
