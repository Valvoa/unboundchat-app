// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show HttpHeaders;
import 'dart:typed_data';

import '../../../../core/async/bounded.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/sensitive_data_redactor.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/tools/public_url_fetch_transport.dart';

/// Why a skill download was refused. The hub maps each to one sentence.
enum SkillUrlFetchFailure {
  /// Not an `https://` address on a public host, or it carries credentials.
  invalidAddress,

  /// The address looks like it contains a key or token; nothing was fetched.
  containsSecret,

  /// More than three redirects, or a redirect to another host.
  redirect,

  /// The server answered with a non-success status.
  httpStatus,

  /// The download is bigger than a skill package may be.
  tooLarge,

  /// Network failure or timeout.
  network,
}

/// A refused or failed skill download. Carries no URL, so it is safe to log.
class SkillUrlFetchException implements Exception {
  /// Creates the exception.
  const SkillUrlFetchException(this.failure);

  /// What went wrong.
  final SkillUrlFetchFailure failure;

  @override
  String toString() => 'SkillUrlFetchException(${failure.name})';
}

/// Downloads a skill package the user asked for by address.
///
/// It follows the `web_extract` rules (contract §8.2: "a URL fetch goes
/// through web_extract rules"): the request goes through the pinned public-URL
/// transport, so private and local hosts are unreachable; an address holding
/// a key or token is refused before any request; redirects stay on the same
/// host and stop after three. Skill packages are code the agent will follow,
/// so plain `http://` is refused too. Nothing reaches a model.
class SkillUrlFetcher {
  /// Creates a fetcher. [transport] is replaceable in tests.
  SkillUrlFetcher({
    PublicUrlFetchTransport? transport,
    this.maxBytes = 20971520,
    this.timeout = const Duration(seconds: 45),
  }) : _transport = transport ?? PublicUrlFetchTransport();

  static int _nextOperationId = 0;

  final PublicUrlFetchTransport _transport;

  /// Largest download accepted (the skill ZIP limit, 20 MiB).
  final int maxBytes;

  /// Wall-clock limit for the whole download, redirects included.
  final Duration timeout;

  /// Parses [raw] into a downloadable address, or throws
  /// [SkillUrlFetchException] with [SkillUrlFetchFailure.invalidAddress] or
  /// [SkillUrlFetchFailure.containsSecret].
  static Uri parse(String raw) {
    final text = raw.trim();
    if (text.isEmpty ||
        text.length > 2048 ||
        text.codeUnits.any((c) => c < 32 || c == 127)) {
      throw const SkillUrlFetchException(SkillUrlFetchFailure.invalidAddress);
    }
    final redacted = SensitiveDataRedactor.redact(text);
    if (redacted.contains('[REDACTED]') ||
        redacted.contains('[VENDOR_KEY_REDACTED]') ||
        redacted.contains('[JWT_REDACTED]')) {
      throw const SkillUrlFetchException(SkillUrlFetchFailure.containsSecret);
    }
    final uri = Uri.tryParse(text);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw const SkillUrlFetchException(SkillUrlFetchFailure.invalidAddress);
    }
    final host = uri.host.toLowerCase();
    if (host == 'localhost' || host.endsWith('.localhost') || host == '0') {
      throw const SkillUrlFetchException(SkillUrlFetchFailure.invalidAddress);
    }
    return uri;
  }

  /// Downloads [url] and returns its bytes.
  Future<Uint8List> fetch(Uri url) async {
    final cancellation = Completer<void>();
    final operationId = ++_nextOperationId;
    final elapsed = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.toolsUrlFetchStarted,
      fields: {
        'operationId': LogValue.count(operationId),
        'entityKind': LogValue.token('skill_download'),
      },
    );
    try {
      final bytes = await bounded(
        _fetch(url, cancellation, operationId),
        within: timeout,
        onTimeout: LogEvents.toolsUrlFetchTimedOut,
        onFailure: LogEvents.agentRuntimeHubSkillImportFailed,
        fields: {
          'operationId': LogValue.count(operationId),
          'entityKind': LogValue.token('skill_download'),
        },
      );
      AppLogger.instance.event(
        LogEvents.toolsUrlFetchOk,
        fields: {
          'operationId': LogValue.count(operationId),
          'entityKind': LogValue.token('skill_download'),
          'byteCount': LogValue.count(bytes.length),
          'elapsedMs': LogValue.elapsed(elapsed.elapsed),
        },
      );
      return bytes;
    } on TimeoutException {
      // bounded owns the typed timeout diagnostic; retain the hub's existing
      // public failure mapping while retiring the actual transport/body owner.
      throw const SkillUrlFetchException(SkillUrlFetchFailure.network);
    } finally {
      cancellation.complete();
    }
  }

  Future<Uint8List> _fetch(
    Uri url,
    Completer<void> cancellation,
    int operationId,
  ) async {
    var current = parse(url.toString());
    for (var redirects = 0; ; redirects++) {
      if (cancellation.isCompleted) {
        throw const SkillUrlFetchException(SkillUrlFetchFailure.network);
      }
      final PublicUrlFetchResponse response;
      try {
        response = await _transport.get(
          current,
          cancellationSignal: cancellation.future,
        );
      } on SkillUrlFetchException {
        rethrow;
      } on TimeoutException {
        rethrow;
      } catch (error) {
        throw const SkillUrlFetchException(SkillUrlFetchFailure.network);
      }
      StreamIterator<List<int>>? body;
      try {
        // A transport may settle after the caller deadline. That exact late
        // response is still ours to close, but must never start reading bytes.
        if (cancellation.isCompleted) {
          throw const SkillUrlFetchException(SkillUrlFetchFailure.network);
        }
        final status = response.statusCode;
        if (const {301, 302, 303, 307, 308}.contains(status)) {
          final location = response.header(HttpHeaders.locationHeader);
          if (redirects >= 3 || location == null) {
            throw const SkillUrlFetchException(SkillUrlFetchFailure.redirect);
          }
          final next = parse(current.resolve(location).toString());
          if (next.host.toLowerCase() != current.host.toLowerCase()) {
            throw const SkillUrlFetchException(SkillUrlFetchFailure.redirect);
          }
          current = next;
          continue;
        }
        if (status < 200 || status >= 300) {
          throw const SkillUrlFetchException(SkillUrlFetchFailure.httpStatus);
        }
        final advertised = int.tryParse(
          response.header(HttpHeaders.contentLengthHeader) ?? '',
        );
        if (!response.isBodyDecompressed &&
            advertised != null &&
            advertised > maxBytes) {
          throw const SkillUrlFetchException(SkillUrlFetchFailure.tooLarge);
        }
        final iterator = StreamIterator(response.body);
        body = iterator;
        Future<Uint8List> readBody() async {
          final bytes = BytesBuilder(copy: false);
          try {
            while (await iterator.moveNext()) {
              final chunk = iterator.current;
              if (bytes.length + chunk.length > maxBytes) {
                throw const SkillUrlFetchException(
                  SkillUrlFetchFailure.tooLarge,
                );
              }
              bytes.add(chunk);
            }
          } on SkillUrlFetchException {
            rethrow;
          } on TimeoutException {
            rethrow;
          } catch (error) {
            // bounded reports the mapped failure without the stream's payload.
            throw const SkillUrlFetchException(SkillUrlFetchFailure.network);
          }
          return bytes.takeBytes();
        }

        return await Future.any([
          readBody(),
          cancellation.future.then<Uint8List>(
            (_) => throw const SkillUrlFetchException(
              SkillUrlFetchFailure.network,
            ),
          ),
        ]);
      } finally {
        // Closing the pinned response interrupts the socket, while explicit
        // cancellation also retires stalled/custom body streams. Start both
        // before joining either so one cannot prevent the other from closing.
        try {
          await Future.wait<void>([
            response.close(),
            if (body != null) body.cancel(),
          ]);
        } catch (error) {
          // The caller's deadline has already been reported. Its completed
          // bounded wait cannot report a later failure to retire these owners.
          if (cancellation.isCompleted) {
            AppLogger.instance.event(
              LogEvents.agentRuntimeHubSkillImportFailed,
              fields: {
                ...failureReasonFields(
                  error,
                  fallbackCode: AppErrorCode.boundedOperationFailed,
                ),
                'operationId': LogValue.count(operationId),
                'entityKind': LogValue.token('skill_download'),
                'phase': LogValue.token('response_cleanup'),
              },
            );
          }
          rethrow;
        }
      }
    }
  }
}
