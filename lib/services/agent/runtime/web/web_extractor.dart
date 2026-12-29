// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../../../core/utils/sensitive_data_redactor.dart';
import '../../../../core/errors/exceptions.dart';
import 'web_page_failure.dart';
import '../../trace/agent_fault_classifier.dart';
import '../../trace/agent_tool_fault.dart';
import 'web_url_identity.dart';

import '../../browser/browser_host_resolution.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../../tools/public_url_fetch_transport.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';

export 'web_url_identity.dart' show sameWebUrl;

typedef WebExtractSpillWriter =
    Future<String> Function(
      String fileName,
      String content,
      void Function() checkCurrent,
    );

/// [empty] means the fetch worked but the page carries no readable text (a
/// script-built page, or a blank body). It is reported instead of an `ok`
/// with empty content so the model does not mistake it for a page it read.
enum WebExtractStatus {
  ok,
  error,
  timedOut,
  cancelled,
  needsServerFetch,
  pdf,
  empty,
}

/// One URL's extraction outcome: page markdown within the char budget, or a
/// per-URL error the model can act on.
class WebExtractPage {
  const WebExtractPage({
    required this.url,
    required this.status,
    this.content,
    this.error,
    this.fault,
    this.truncated = false,
    this.outcomeUnknown = false,
    this.pdfBytes,
    this.finalUrl,
    this.contentType,
    this.failureCode,
    this.failureStage,
    this.redirectUrl,
    this.redirectUrlQueryOmitted = false,
    this.redirected = false,
  });

  final String url;
  final WebExtractStatus status;
  final String? content;
  final String? error;

  /// Private cause retained separately from the deliberate model-facing text.
  final AgentFault? fault;
  final bool truncated;
  final bool outcomeUnknown;

  /// Internal admitted source bytes; never serialized into a model tool result.
  final Uint8List? pdfBytes;
  final String? finalUrl;
  final String? contentType;
  final String? failureCode;
  final String? failureStage;
  final String? redirectUrl;

  /// The model-visible target cannot identify the exact page without its query.
  final bool redirectUrlQueryOmitted;

  /// Whether the full final URL differs after URL spelling normalization.
  final bool redirected;
}

/// Extracts up to five public pages, retaining bounded PDF bytes for the
/// existing offline reader. No model-server fetch is made.
/// All redirects pass through the pinned public URL transport, and cross-host
/// redirects require a fresh user-approved fetch.
class WebExtractor {
  WebExtractor({
    PublicUrlFetchTransport? transport,
    this.spillWriter,
    this.htmlReader = htmlToMarkdown,
    this.totalTimeout = const Duration(seconds: 30),
  }) : _transport = transport ?? PublicUrlFetchTransport();

  // Bound decoded input and parser work independently of the 30-second
  // deadline and 3 MiB HTML output guard. PDFs retain their 8 MiB limit.
  static const _maxBytes = 4 * 1024 * 1024;
  final PublicUrlFetchTransport _transport;
  final WebExtractSpillWriter? spillWriter;
  final String Function(String html, {Uri? baseUri}) htmlReader;

  /// One wall-clock budget shared by redirects, response reads and spill work.
  final Duration totalTimeout;

  Future<List<WebExtractPage>> extract(
    List<String> urls, {
    int charLimit = 15000,
    Future<void>? cancellationSignal,
  }) async {
    if (urls.length > 5) throw ArgumentError.value(urls.length, 'urls');
    // Refuse the whole batch so a model cannot slip a credential URL among
    // otherwise safe pages and cause an unintended outbound request.
    if (urls.any(_containsCredential)) {
      return [
        for (final url in urls)
          _error(
            url,
            'URL contains a possible secret. No pages were fetched.',
            code: AppErrorCode.webUrlContainsSecret,
          ),
      ];
    }
    final limit = charLimit.clamp(2000, 500000);
    final pages = <WebExtractPage>[];
    for (final url in urls) {
      pages.add(await _extractOne(url, limit, cancellationSignal));
    }
    return pages;
  }

  Future<WebExtractPage> _extractOne(
    String url,
    int limit,
    Future<void>? cancellationSignal,
  ) async {
    final initial = _safeUri(url);
    if (initial == null) {
      return _error(url, 'URL is not a public HTTP(S) page.');
    }
    var current = initial;
    PublicUrlFetchResponse? response;
    PublicUrlFetchResponse? responseToClose;
    StreamIterator<List<int>>? bodyIterator;
    final stopped = Completer<void>();
    final finished = Completer<void>();
    final elapsed = Stopwatch()..start();
    Object? abortError;
    var spillStarted = false;
    var stage = 'request';
    WebExtractPage? uncertainSpill;
    WebExtractPage failure(
      String message, {
      String code = AppErrorCode.webExtractFailed,
      String? redirectUrl,
      bool redirectUrlQueryOmitted = false,
    }) => _error(
      url,
      message,
      code: code,
      stage: stage,
      finalUrl: current.toString(),
      redirected: !sameWebUrl(initial.toString(), current.toString()),
      redirectUrl: redirectUrl,
      redirectUrlQueryOmitted: redirectUrlQueryOmitted,
    );
    void stop(Object error) {
      if (abortError != null) return;
      abortError = error;
      stopped.complete();
    }

    final deadline = Timer(totalTimeout, () {
      stop(TimeoutException('Whole-page extraction deadline exceeded'));
    });
    if (cancellationSignal != null) {
      unawaited(
        Future.any([cancellationSignal, finished.future]).then<void>(
          (_) {
            if (!finished.isCompleted) stop(const PublicUrlFetchCancelled());
          },
          onError: (Object error, StackTrace stack) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentRuntimeObservationTimedOut
                  : LogEvents.agentRuntimeObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'web_extractor',
                operation: 'extract_one',
                category: 'agent',
              ),
            );

            if (!finished.isCompleted) stop(const PublicUrlFetchCancelled());
          },
        ),
      );
    }
    void checkActive() {
      if (abortError != null) throw abortError!;
      if (elapsed.elapsed >= totalTimeout) {
        stop(TimeoutException('Whole-page extraction deadline exceeded'));
        throw abortError!;
      }
    }

    Future<T> active<T>(Future<T> work) => Future.any([
      work.then((value) {
        checkActive();
        return value;
      }),
      stopped.future.then<T>((_) => throw abortError!),
    ]);
    try {
      await active(Future<void>.value());
      for (var redirects = 0; ; redirects++) {
        checkActive();
        final fetch = _transport.get(
          current,
          cancellationSignal: stopped.future,
        );
        response = await active<PublicUrlFetchResponse>(
          fetch.then<PublicUrlFetchResponse>((value) async {
            if (abortError != null) {
              unawaited(
                value.close().then<void>(
                  (_) {},
                  onError: (Object error, StackTrace stack) {
                    AppLogger.instance.event(
                      LogEvents.toolsUrlFetchDegraded,
                      fields: {'failureType': LogValue.errorType(error)},
                    );
                  },
                ),
              );
              throw abortError!;
            }
            // Own the response before active() checks the elapsed budget.
            // An overdue timer can still be waiting behind microtasks; if
            // that check throws, finally must close these unread bytes.
            responseToClose = value;
            return value;
          }),
        );
        stage = 'response';
        final status = response.statusCode;
        if (status != 301 &&
            status != 302 &&
            status != 303 &&
            status != 307 &&
            status != 308) {
          break;
        }
        stage = 'redirect';
        final location = response.header(HttpHeaders.locationHeader);
        await active(response.close());
        response = null;
        if (location == null) {
          return failure(
            'Redirect has no destination. Use another source.',
            code: AppErrorCode.webRedirectInvalid,
          );
        }
        if (redirects >= 3) {
          return failure(
            'Redirect limit reached. Find an alternate primary source.',
            code: AppErrorCode.webRedirectLimit,
          );
        }
        final next = _safeUri(current.resolve(location).toString());
        if (next == null || _containsCredential(next.toString())) {
          return failure(
            'Redirect target is unsafe. Find an alternate primary source.',
            code: AppErrorCode.webRedirectInvalid,
          );
        }
        if (next.host != current.host) {
          return failure(
            next.hasQuery
                ? 'Redirect needs an approved browser read of '
                      '${resultUrl(next.toString())}; target query was omitted. '
                      'Use browser_navigate on the original URL to follow '
                      'redirects to the exact page.'
                : 'Redirect needs a separate approved read of ${resultUrl(next.toString())}.',
            code: AppErrorCode.webRedirectPermissionRequired,
            redirectUrl: resultUrl(next.toString()),
            redirectUrlQueryOmitted: next.hasQuery,
          );
        }
        current = next;
        stage = 'request';
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return failure(
          'HTTP ${response.statusCode}. ${httpReadRecovery(response.statusCode)}',
          code: httpReadFailure(response.statusCode),
        );
      }
      stage = 'headers';
      final contentType = response
          .header(HttpHeaders.contentTypeHeader)
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      final declaredPdf = contentType == 'application/pdf';
      final generic = contentType == 'application/octet-stream';
      if (contentType == null ||
          (!declaredPdf && !generic && !_isTextual(contentType))) {
        return failure(
          'Unsupported page type. Use the browser or an alternate text source.',
          code: AppErrorCode.webUnsupportedContentType,
        );
      }
      final encoding = response
          .header(HttpHeaders.contentEncodingHeader)
          ?.trim()
          .toLowerCase();
      final compressed =
          response.isBodyDecompressed ||
          encoding == 'gzip' ||
          encoding == 'deflate';
      if (!response.isBodyDecompressed &&
          encoding != null &&
          !{'identity', 'gzip', 'deflate'}.contains(encoding)) {
        return failure(
          'Unsupported response compression. Use the browser.',
          code: AppErrorCode.webUnsupportedContentType,
        );
      }
      final advertised = compressed
          ? null
          : int.tryParse(
              response.header(HttpHeaders.contentLengthHeader) ?? '',
            );
      if ((declaredPdf || generic) &&
          advertised != null &&
          advertised > 8 * 1024 * 1024) {
        return failure('pdf_too_large', code: AppErrorCode.webPdfTooLarge);
      }
      stage = 'body';
      final bytes = BytesBuilder(copy: false);
      final prefix = <int>[];
      var count = 0;
      var bodyTruncated = false;
      var isPdf = false;
      var classified = false;
      var wireBytes = 0;
      Stream<List<int>> body = response.body;
      // HttpClient normally decodes gzip. Injected transports and deflate may
      // retain the encoded body; decode as a stream so expansion hits the same
      // text/PDF limits before any complete body is retained.
      if (!response.isBodyDecompressed &&
          (encoding == 'gzip' || encoding == 'deflate')) {
        // Unencoded bodies already use the classified text/PDF limit below.
        body = body.map((chunk) {
          wireBytes += chunk.length;
          if (wireBytes > 8 * 1024 * 1024) {
            throw _WebBodyTooLarge(isPdf || declaredPdf);
          }
          return chunk;
        });
        if (encoding == 'gzip') body = body.transform(gzip.decoder);
        if (encoding == 'deflate') body = body.transform(zlib.decoder);
      }
      final iterator = StreamIterator(body);
      bodyIterator = iterator;
      while (await active(
        iterator.moveNext().timeout(_transport.receiveTimeout),
      )) {
        final chunk = iterator.current;
        if (!classified) {
          prefix.addAll(chunk.take(5 - prefix.length));
          if (prefix.length == 5) {
            isPdf =
                prefix[0] == 37 &&
                prefix[1] == 80 &&
                prefix[2] == 68 &&
                prefix[3] == 70 &&
                prefix[4] == 45;
            classified = true;
            if ((declaredPdf || generic) && !isPdf) {
              return failure(
                declaredPdf
                    ? 'pdf_invalid_content'
                    : 'Unsupported page type. Use the browser tool.',
                code: declaredPdf
                    ? AppErrorCode.webPdfInvalidContent
                    : AppErrorCode.webUnsupportedContentType,
              );
            }
            if (isPdf && advertised != null && advertised > 8 * 1024 * 1024) {
              return failure(
                'pdf_too_large',
                code: AppErrorCode.webPdfTooLarge,
              );
            }
          }
        }
        final ceiling = isPdf ? 8 * 1024 * 1024 : _maxBytes;
        final remaining = ceiling - count;
        if (chunk.length > remaining) {
          if (isPdf) {
            return failure('pdf_too_large', code: AppErrorCode.webPdfTooLarge);
          }
          // Copy only the admitted prefix: a view could retain a huge chunk.
          final admitted = Uint8List(remaining)..setRange(0, remaining, chunk);
          bytes.add(admitted);
          bodyTruncated = true;
          break;
        }
        count += chunk.length;
        bytes.add(chunk);
      }
      checkActive();
      if ((declaredPdf || generic) && !isPdf) {
        return failure(
          declaredPdf
              ? 'pdf_invalid_content'
              : 'Unsupported page type. Use the browser tool.',
          code: declaredPdf
              ? AppErrorCode.webPdfInvalidContent
              : AppErrorCode.webUnsupportedContentType,
        );
      }
      final sourceBytes = bytes.takeBytes();
      if (isPdf) {
        return WebExtractPage(
          url: resultUrl(url),
          finalUrl: resultUrl(current.toString()),
          redirected: !sameWebUrl(initial.toString(), current.toString()),
          status: WebExtractStatus.pdf,
          pdfBytes: sourceBytes,
          contentType: contentType,
        );
      }
      stage = 'decode';
      // Drop only an unfinished final UTF-8 sequence at the byte ceiling.
      var decodeEnd = sourceBytes.length;
      if (bodyTruncated && decodeEnd > 0) {
        var start = decodeEnd - 1;
        while (start > 0 && (sourceBytes[start] & 0xc0) == 0x80) {
          start--;
        }
        final lead = sourceBytes[start];
        final width = lead >= 0xf0
            ? 4
            : (lead >= 0xe0 ? 3 : (lead >= 0xc0 ? 2 : 1));
        if (decodeEnd - start < width) decodeEnd = start;
      }
      final raw = const Utf8Decoder(
        allowMalformed: true,
      ).convert(sourceBytes, 0, decodeEnd);
      if (raw.contains('\u0000')) {
        return failure(
          'Binary page. Use the browser or an alternate text source.',
          code: AppErrorCode.webBinaryContent,
        );
      }
      final isHtml =
          contentType == 'text/html' || contentType == 'application/xhtml+xml';
      stage = 'html';
      final clean = isHtml
          ? htmlReader(raw, baseUri: current)
          : _replaceInlineImages(raw).trim();
      checkActive();
      final pageFailure = isHtml
          ? htmlPageFailure(raw, readableText: clean)
          : null;
      if (pageFailure == null &&
          _looksEmpty(
            clean,
            rawLength: isHtml && !bodyTruncated ? raw.length : 0,
          )) {
        return WebExtractPage(
          url: resultUrl(url),
          finalUrl: resultUrl(current.toString()),
          redirected: !sameWebUrl(initial.toString(), current.toString()),
          status: WebExtractStatus.empty,
          failureCode: AppErrorCode.webEmptyContent,
          failureStage: stage,
          error:
              'The page has no readable text in its HTML; it is probably '
              'built by JavaScript. Use the browser tool, or a data API for '
              'the same facts.',
        );
      }
      if (clean.length <= limit) {
        return WebExtractPage(
          url: resultUrl(url),
          finalUrl: resultUrl(current.toString()),
          redirected: !sameWebUrl(initial.toString(), current.toString()),
          status: WebExtractStatus.ok,
          failureCode: pageFailure,
          failureStage: pageFailure == null ? null : 'html',
          content: clean,
          truncated: bodyTruncated,
        );
      }
      String? path;
      if (spillWriter != null) {
        var fingerprint = 2166136261;
        for (final unit in current.toString().codeUnits) {
          fingerprint = ((fingerprint ^ unit) * 16777619) & 0xffffffff;
        }
        final name =
            '${current.host.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_')}'
            '-${fingerprint.toRadixString(16)}.md';
        checkActive();
        stage = 'cache_publication';
        spillStarted = true;
        // The writer carries the deadline into actual publication and joins
        // its admitted native/SQL work. Racing it would orphan that ownership.
        path = await spillWriter!(name, clean, checkActive);
        checkActive();
      }
      return WebExtractPage(
        url: resultUrl(url),
        finalUrl: resultUrl(current.toString()),
        redirected: !sameWebUrl(initial.toString(), current.toString()),
        status: WebExtractStatus.ok,
        failureCode: pageFailure,
        failureStage: pageFailure == null ? null : 'html',
        content: headTailWindow(
          clean,
          limit,
          path: path,
          sourceTruncated: bodyTruncated,
        ),
        truncated: true,
      );
      // log-hygiene: ignore _error returns unavailable page storage to the web_extract caller.
    } on WorkspaceGuardedWriteUnavailable {
      return failure(
        'Safe page storage is unavailable. Narrow the page request.',
        code: AppErrorCode.webExtractCacheUnavailable,
      );
      // log-hygiene: ignore The kernel reports the bounded response refusal.
    } on _WebBodyTooLarge catch (error) {
      return failure(
        error.isPdf
            ? 'pdf_too_large'
            : 'Response exceeds the fetch byte limit.',
        code: error.isPdf
            ? AppErrorCode.webPdfTooLarge
            : AppErrorCode.webPageTooLarge,
      );
      // log-hygiene: ignore WebExtractPage returns outcomeUnknown and explicit storage uncertainty to the caller.
    } on WorkspaceGuardedPublicationUncertain {
      return uncertainSpill = WebExtractPage(
        url: resultUrl(url),
        finalUrl: resultUrl(current.toString()),
        redirected: !sameWebUrl(initial.toString(), current.toString()),
        status: WebExtractStatus.error,
        outcomeUnknown: true,
        failureCode: AppErrorCode.outcomeUnknown,
        failureStage: stage,
        error:
            'Page storage may have completed after cancellation. Inspect the workspace before retrying.',
      );
      // log-hygiene: ignore typed cancelled outcome reports the user Stop to the runtime tool.
    } on PublicUrlFetchCancelled {
      return WebExtractPage(
        url: resultUrl(url),
        finalUrl: resultUrl(current.toString()),
        redirected: !sameWebUrl(initial.toString(), current.toString()),
        status: WebExtractStatus.cancelled,
        failureCode: AgentFaultCode.cancelled,
        failureStage: stage,
        error: 'Fetch cancelled.',
      );
    } on TimeoutException catch (error) {
      AppLogger.instance.event(
        LogEvents.toolsUrlFetchTimedOut,
        fields: {'failureType': LogValue.errorType(error)},
      );
      return WebExtractPage(
        url: resultUrl(url),
        finalUrl: resultUrl(current.toString()),
        redirected: !sameWebUrl(initial.toString(), current.toString()),
        status: WebExtractStatus.timedOut,
        outcomeUnknown: spillStarted,
        failureCode: AppErrorCode.webDeadlineExceeded,
        failureStage: stage,
        error: spillStarted
            ? 'Page storage settlement is unknown. Inspect the workspace before retrying.'
            : 'Fetch timed out. Retry this source or use another source.',
      );
    } on PublicUrlFetchTransportException catch (error) {
      AppLogger.instance.event(
        LogEvents.toolsUrlFetchDegraded,
        fields: {'failureType': LogValue.errorType(error)},
      );
      return failure(
        switch (error.code) {
          'invalid_public_url' => 'Use a valid public HTTP(S) URL.',
          'no_public_address' =>
            'No public address is available. Retry later or use another source.',
          'connection_target_mismatch' =>
            'The connection target failed the safety check. Use another source.',
          'proxy_not_allowed' =>
            'This fetch cannot use a proxy. Use the browser or another source.',
          'request_too_large' =>
            'The request is too large. Narrow the request.',
          _ =>
            'The public fetch transport could not read this source. Retry or use the browser.',
        },
        code: switch (error.code) {
          'invalid_public_url' => AppErrorCode.webInvalidUrl,
          'request_too_large' => AppErrorCode.webPageTooLarge,
          _ => error.errorCode,
        },
      );
    } on BrowserHostResolutionException catch (error) {
      AppLogger.instance.event(
        LogEvents.toolsUrlFetchDegraded,
        fields: {'failureType': LogValue.errorType(error)},
      );
      return failure(
        'The host could not be resolved to a safe public address. '
        'Retry later or find an alternate primary source.',
        code: AppErrorCode.webHostUnresolvedOrBlocked,
      );
    } on TlsException catch (error) {
      AppLogger.instance.event(
        LogEvents.toolsUrlFetchDegraded,
        fields: {'failureType': LogValue.errorType(error)},
      );
      return failure(
        'Secure connection failed. Retry later or use an alternate primary source.',
        code: AgentFaultCode.tlsFailed,
      );
    } on SocketException catch (error) {
      AppLogger.instance.event(
        LogEvents.toolsUrlFetchDegraded,
        fields: {'failureType': LogValue.errorType(error)},
      );
      return failure(
        'Network connection failed. Retry this source after connectivity or '
        'the server recovers.',
        code: AppErrorCode.webNetworkFailed,
      );
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.toolsUrlFetchDegraded,
        fields: {
          'failureType': LogValue.errorType(error),
          'phase': LogValue.token(stage),
          'errorCode': LogValue.errorCode(AppErrorCode.operationInvalidFormat),
        },
      );
      final failed = WebExtractPage(
        fault: AgentFault(
          'parse_failed',
          AgentFaultStage.execute,
          'web_extractor.$stage',
          error.message,
        ),
        url: resultUrl(url),
        finalUrl: resultUrl(current.toString()),
        redirected: !sameWebUrl(initial.toString(), current.toString()),
        status: WebExtractStatus.error,
        outcomeUnknown: spillStarted,
        failureCode: AppErrorCode.webResponseFormatInvalid,
        failureStage: stage,
        error: spillStarted
            ? 'Page storage settlement is unknown. Inspect the workspace before retrying.'
            : 'The page response could not be read. Use the browser or an alternate primary source.',
      );
      if (spillStarted) uncertainSpill = failed;
      return failed;
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.toolsUrlFetchDegraded,
        fields: {'failureType': LogValue.errorType(error)},
      );
      final failed = WebExtractPage(
        fault: _extractionFault(error, stage),
        url: resultUrl(url),
        finalUrl: resultUrl(current.toString()),
        redirected: !sameWebUrl(initial.toString(), current.toString()),
        status: WebExtractStatus.error,
        outcomeUnknown: spillStarted,
        // Stored tool results retain the public token; fault uses the taxonomy.
        failureCode: stage == 'html'
            ? AppErrorCode.webParserFailed
            : AppErrorCode.webExtractFailed,
        failureStage: stage,
        error: spillStarted
            ? 'Page storage settlement is unknown. Inspect the workspace before retrying.'
            : 'Fetch failed. Use the browser tool.',
      );
      if (spillStarted) uncertainSpill = failed;
      return failed;
    } finally {
      // Native close is synchronous. Adversarial asynchronous cleanup is
      // observed and bounded by the same operation deadline, never detached
      // without an error observer or allowed to turn a late result into success.
      try {
        final cleanup = Future.wait<void>([
          if (responseToClose != null) responseToClose!.close(),
          if (bodyIterator != null) bodyIterator.cancel(),
        ]);
        await active(cleanup);
        // log-hygiene: ignore The extractor returns the cleanup deadline outcome to its caller.
      } on TimeoutException {
        if (uncertainSpill != null) return uncertainSpill;
        return WebExtractPage(
          url: resultUrl(url),
          finalUrl: resultUrl(current.toString()),
          redirected: !sameWebUrl(initial.toString(), current.toString()),
          status: WebExtractStatus.timedOut,
          outcomeUnknown: spillStarted,
          failureCode: AppErrorCode.webDeadlineExceeded,
          failureStage: stage,
          error: spillStarted
              ? 'Page storage settlement is unknown. Inspect the workspace before retrying.'
              : 'Fetch timed out. Retry this source or use another source.',
        );
        // log-hygiene: ignore The extractor returns cleanup cancellation to its caller.
      } on PublicUrlFetchCancelled {
        if (uncertainSpill != null) return uncertainSpill;
        return WebExtractPage(
          url: resultUrl(url),
          finalUrl: resultUrl(current.toString()),
          redirected: !sameWebUrl(initial.toString(), current.toString()),
          status: WebExtractStatus.cancelled,
          failureCode: AgentFaultCode.cancelled,
          failureStage: stage,
          error: 'Fetch cancelled.',
        );
      } on Object catch (error) {
        AppLogger.instance.event(
          LogEvents.toolsUrlFetchDegraded,
          fields: {'failureType': LogValue.errorType(error)},
        );
        return uncertainSpill ??
            failure(
              'Fetch cleanup failed. Retry the read.',
              code: AppErrorCode.webCleanupFailed,
            );
      } finally {
        deadline.cancel();
        if (!finished.isCompleted) finished.complete();
      }
    }
  }

  static AgentFault _extractionFault(Object error, String stage) {
    return AgentFaultClassifier.exception(
      error,
      origin: 'web_extractor.$stage',
      fallbackCode: stage == 'html' ? 'parse_failed' : 'web_extract_failed',
    );
  }

  /// Text types plus JSON and XML documents (`application/json`,
  /// `application/geo+json`, `application/rss+xml`, ...): keyless data APIs
  /// such as Open-Meteo answer with JSON, and it is readable as-is.
  static bool _isTextual(String contentType) {
    if (contentType.startsWith('text/')) return true;
    if (!contentType.startsWith('application/')) return false;
    final subtype = contentType.substring('application/'.length);
    return subtype == 'markdown' ||
        subtype == 'x-markdown' ||
        subtype == 'json' ||
        subtype == 'xml' ||
        subtype.endsWith('+json') ||
        subtype.endsWith('+xml');
  }

  /// A blank body, or an HTML document of at least [_shellMinBytes] whose
  /// readable text (link targets and image placeholders aside) is under
  /// [_shellMaxTextChars] letters and digits: the shape of a page whose
  /// content is built by JavaScript. Small pages with little text are real.
  static bool _looksEmpty(String clean, {required int rawLength}) {
    if (clean.trim().isEmpty) return true;
    if (rawLength < _shellMinBytes) return false;
    final text = _stripLinkTargets(clean)
        .replaceAll(RegExp(r'\[IMAGE(: [^\]]*)?\]'), '')
        .replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
    return text.length < _shellMaxTextChars;
  }

  static const _shellMinBytes = 4096;
  static const _shellMaxTextChars = 200;

  static WebExtractPage _error(
    String url,
    String message, {
    String code = AppErrorCode.webInvalidUrl,
    String stage = 'request',
    String? finalUrl,
    String? redirectUrl,
    bool redirectUrlQueryOmitted = false,
    bool redirected = false,
  }) => WebExtractPage(
    url: resultUrl(url),
    status: WebExtractStatus.error,
    finalUrl: resultUrl(finalUrl ?? url),
    failureCode: code,
    failureStage: stage,
    redirectUrl: redirectUrl,
    redirectUrlQueryOmitted: redirectUrlQueryOmitted,
    redirected: redirected,
    error: message,
  );

  /// Model-visible identity never includes query, fragment or userinfo.
  /// Paths remain intact, including token-like path segments or parameters,
  /// matching safeBrowserUrl; this is not a general path-secret scrubber.
  static String resultUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        !{'http', 'https'}.contains(uri.scheme.toLowerCase())) {
      return '[invalid url]';
    }
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
    ).toString();
  }

  static bool _containsCredential(String url) {
    final redacted = SensitiveDataRedactor.redact(url);
    return redacted.contains('[REDACTED]') ||
        redacted.contains('[VENDOR_KEY_REDACTED]') ||
        redacted.contains('[JWT_REDACTED]');
  }

  static Uri? _safeUri(String raw) {
    if (raw.length > 2048 || raw.codeUnits.any((c) => c < 32 || c == 127)) {
      return null;
    }
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    final host = uri.host.toLowerCase();
    if (host == 'localhost' || host.endsWith('.localhost') || host == '0') {
      return null;
    }
    return uri.removeFragment();
  }
}

/// Hermes' 75% head / 25% tail window, snapped to line breaks.
String headTailWindow(
  String content,
  int charLimit, {
  String? path,
  bool sourceTruncated = false,
}) {
  final limit = charLimit.clamp(2000, 500000);
  if (content.length <= limit) return content;
  final headBudget = (limit * .75).floor();
  final tailBudget = limit - headBudget;
  var head = content.substring(0, headBudget);
  var tail = content.substring(content.length - tailBudget);
  final headBreak = head.lastIndexOf('\n');
  if (headBreak > headBudget * .5) head = head.substring(0, headBreak);
  final tailBreak = tail.indexOf('\n');
  if (tailBreak >= 0 && tailBreak < tailBudget * .5) {
    tail = tail.substring(tailBreak + 1);
  }
  final footer = path == null
      ? 'Full text could not be stored; re-run web_extract on a more '
            'specific URL or use browser_navigate for the complete page.'
      : '${sourceTruncated ? 'Partial' : 'Full'} text saved to: $path\n'
            'To read the omitted middle: read_file path="$path" '
            'offset=${'\n'.allMatches(head).length + 2} limit=200 '
            '(raise/lower offset to page through it).';
  return '$head\n\n[... middle omitted — see footer ...]\n\n$tail\n\n'
      '──────── [TRUNCATED] ────────\n'
      'Showing ${head.length} chars (head) + ${tail.length} chars (tail) '
      'of ${content.length} '
      '${sourceTruncated ? 'admitted clean characters (partial page)' : 'total clean characters'}.\n$footer\n'
      '─────────────────────────────';
}

bool _jsSpace(int c) =>
    c == 0x20 ||
    (c >= 0x09 && c <= 0x0d) ||
    c == 0xa0 ||
    c == 0x1680 ||
    (c >= 0x2000 && c <= 0x200a) ||
    c == 0x2028 ||
    c == 0x2029 ||
    c == 0x202f ||
    c == 0x205f ||
    c == 0x3000 ||
    c == 0xfeff;

final _bareDataImage = RegExp(r'data:image/[^\s)]+', caseSensitive: false);

/// `![alt](data:image/...)` -> `[IMAGE: alt]`, then bare data URIs, with the
/// next `]` and `)` remembered so unmatched openers cannot rescan the suffix.
String _replaceInlineImages(String value) {
  final out = StringBuffer();
  var copied = 0;
  var bracket = -1; // next ']' at or after the last query, or length
  var paren = -1; // next ')' at or after the last query, or length
  var failedBracket = -1; // a ']' already shown not to open a data image
  var i = value.indexOf('![');
  while (i >= 0) {
    if (bracket < i + 2) {
      final found = value.indexOf(']', i + 2);
      bracket = found < 0 ? value.length : found;
    }
    if (bracket == value.length) break;
    if (bracket != failedBracket) {
      var j = bracket + 1;
      if (j < value.length && value.codeUnitAt(j) == 0x28) {
        j++;
        while (j < value.length && _jsSpace(value.codeUnitAt(j))) {
          j++;
        }
        if (j + 11 <= value.length &&
            value.substring(j, j + 11).toLowerCase() == 'data:image/') {
          if (paren < j + 11) {
            final found = value.indexOf(')', j + 11);
            paren = found < 0 ? value.length : found;
          }
          if (paren == value.length) break;
          final alt = value.substring(i + 2, bracket);
          out
            ..write(value.substring(copied, i))
            ..write(alt.isEmpty ? '[IMAGE]' : '[IMAGE: $alt]');
          copied = paren + 1;
          i = value.indexOf('![', copied);
          continue;
        }
      }
      failedBracket = bracket;
    }
    i = value.indexOf('![', i + 1);
  }
  out.write(value.substring(copied));
  return out.toString().replaceAll(_bareDataImage, '[IMAGE]');
}

/// `\]\([^)]*\)` -> `]` with the next `)` remembered.
String _stripLinkTargets(String value) {
  final out = StringBuffer();
  var copied = 0;
  var paren = -1;
  var i = value.indexOf('](');
  while (i >= 0) {
    if (paren < i + 2) {
      final found = value.indexOf(')', i + 2);
      paren = found < 0 ? value.length : found;
    }
    if (paren == value.length) break;
    out.write(value.substring(copied, i + 1));
    copied = paren + 1;
    i = value.indexOf('](', copied);
  }
  out.write(value.substring(copied));
  return out.toString();
}

/// A bounded, forgiving HTML reader for article-shaped pages.
String htmlToMarkdown(String html, {Uri? baseUri}) {
  // Each block pays only for its own backticks, never discarded page content.
  // The generated representation has an independent bound before cleanup/spill.
  const maxOutputChars = 3 * 1024 * 1024;
  final out = StringBuffer();
  final code = StringBuffer();
  final cell = StringBuffer();
  var tableChars = 0;
  var linkChars = 0;
  void checkSize([int extra = 0]) {
    if (out.length +
            code.length +
            cell.length +
            tableChars +
            linkChars +
            extra >
        maxOutputChars) {
      throw const FormatException('HTML output limit exceeded');
    }
  }

  void finishCode() {
    final body = code.toString();
    var fenceLength = 3;
    for (final run in _backtickRuns.allMatches(body)) {
      if (run.end - run.start >= fenceLength) {
        fenceLength = run.end - run.start + 1;
      }
    }
    checkSize(2 * fenceLength + 4);
    final fence = '`' * fenceLength;
    out.write('$fence\n$body\n$fence\n\n');
    code.clear();
  }

  final hidden = <String>[];
  final hiddenOpen = <String, int>{};
  final links = <String?>[];
  var inCode = false;
  var listDepth = 0;
  var tableCells = <String>[];
  var headerRow = false;
  var inCell = false;
  void emit(Object? value) {
    if (inCode) {
      code.write(value);
    } else {
      out.write(value);
    }
  }

  void gap() {
    if (inCode || out.isNotEmpty) emit('\n\n');
  }

  final tokens = _HtmlTokens(html);
  while (true) {
    checkSize();
    final token = tokens.next();
    if (token == null) break;
    if (!token.startsWith('<')) {
      if (hidden.isNotEmpty) continue;
      final text = decodeHtmlEntities(token);
      if (inCell) {
        cell.write(text.replaceAll(RegExp(r'\s+'), ' '));
      } else if (inCode) {
        code.write(text);
      } else {
        emit(text.replaceAll(RegExp(r'\s+'), ' '));
      }
      continue;
    }
    // Match the always-valid prefix separately: two whitespace runs followed
    // by a required name otherwise backtrack quadratically on a blank tag.
    final prefix = _htmlTagPrefix.matchAsPrefix(token)!;
    final tagMatch = _htmlTagName.matchAsPrefix(token, prefix.end);
    if (tagMatch == null) continue;
    final closing = prefix[1] == '/';
    final tag = tagMatch[0]!.toLowerCase();
    final rawTextEnd = closing ? null : _rawTextStarts[tag];
    if (rawTextEnd != null) {
      // HTML raw-text elements: the body is never markup, so a `<!--`, a
      // quoted "<nav>" or `a < b` inside a script cannot open anything. Skip
      // to the matching end tag, or to the end of an unterminated document.
      tokens.skipRawText(rawTextEnd);
      continue;
    }
    // MathML semantics carries a primary representation plus annotations,
    // not consecutive values. Prefer author-provided alttext (it preserves
    // exponents/subscripts); otherwise keep primary MathML text and discard
    // its annotation alternatives. Never deduplicate arbitrary numeric text.
    final mathText = tag == 'math' && !closing
        ? _attribute(token, 'alttext')
        : null;
    if (mathText != null && mathText.isNotEmpty && hidden.isEmpty) {
      if (inCell) {
        cell.write(mathText);
      } else {
        emit(mathText);
      }
    }
    final hidesMath =
        tag == 'math' &&
        ((mathText != null && mathText.isNotEmpty) ||
            (closing && (hiddenOpen[tag] ?? 0) > 0));
    if (hidesMath ||
        const {
          'head',
          'header',
          'nav',
          'footer',
          'aside',
          'noscript',
          'svg',
          'annotation',
          'annotation-xml',
        }.contains(tag)) {
      if (!closing) {
        if (!token.endsWith('/>')) {
          hidden.add(tag);
          hiddenOpen[tag] = (hiddenOpen[tag] ?? 0) + 1;
        }
      } else {
        // An end tag also closes elements left open inside it, as browsers
        // do: `<aside><nav>…</aside>` must not hide the rest of the page.
        // Only scan when a match exists: every scanned element is removed,
        // so unmatched end tags cannot repeatedly walk the whole stack.
        if ((hiddenOpen[tag] ?? 0) == 0) continue;
        final open = hidden.lastIndexOf(tag);
        for (final closed in hidden.sublist(open)) {
          hiddenOpen[closed] = hiddenOpen[closed]! - 1;
        }
        hidden.removeRange(open, hidden.length);
      }
      continue;
    }
    if (hidden.isNotEmpty) continue;
    if (tag == 'img' && !closing) {
      final alt = _attribute(token, 'alt') ?? '';
      emit(alt.isEmpty ? '[IMAGE]' : '[IMAGE: $alt]');
    } else if (tag == 'a') {
      if (!closing) {
        final href = _resolveHref(_attribute(token, 'href'), baseUri);
        linkChars += href?.length ?? 0;
        checkSize();
        links.add(href);
        emit('[');
      } else if (links.isNotEmpty) {
        final href = links.removeLast();
        linkChars -= href?.length ?? 0;
        emit(href == null ? ']' : ']($href)');
      }
    } else if (RegExp(r'^h[1-6]$').hasMatch(tag)) {
      if (closing) {
        gap();
      } else {
        gap();
        emit('${'#' * int.parse(tag[1])} ');
      }
    } else if (tag == 'p' ||
        tag == 'div' ||
        tag == 'article' ||
        tag == 'section') {
      if (closing) gap();
    } else if (tag == 'br') {
      emit('\n');
    } else if (tag == 'ul' || tag == 'ol') {
      if (closing) {
        if (listDepth > 0) listDepth--;
        if (listDepth == 0) gap();
      } else {
        if (listDepth == 0) gap();
        listDepth++;
      }
    } else if (tag == 'li' && !closing) {
      // Cap malformed deep nesting so a bounded page cannot expand quadratically.
      emit('\n${'  ' * (listDepth - 1).clamp(0, 16)}- ');
    } else if (tag == 'pre') {
      if (closing && inCode) {
        finishCode();
        inCode = false;
      } else if (!closing && !inCode) {
        gap();
        inCode = true;
      }
    } else if (tag == 'tr') {
      if (!closing) {
        tableCells = [];
        tableChars = 0;
        headerRow = false;
      } else {
        checkSize(tableCells.length * 4 + 4);
        emit('| ${tableCells.join(' | ')} |\n');
        if (headerRow) {
          emit('| ${List.filled(tableCells.length, '---').join(' | ')} |\n');
        }
        tableCells = [];
        tableChars = 0;
      }
    } else if (tag == 'td' || tag == 'th') {
      if (!closing) {
        if (tag == 'th') headerRow = true;
        inCell = true;
        cell.clear();
      } else {
        final value = cell.toString().trim().replaceAll('|', r'\|');
        tableChars += value.length + 3;
        checkSize();
        tableCells.add(value);
        inCell = false;
      }
    }
  }
  if (inCode) finishCode();
  checkSize();
  final lines = _replaceInlineImages(out.toString()).split('\n');
  String? activeFence;
  var blanks = 0;
  final clean = <String>[];
  for (final line in lines) {
    if ((activeFence == null && RegExp(r'^`{3,}$').hasMatch(line)) ||
        line == activeFence) {
      activeFence = activeFence == null ? line : null;
      blanks = 0;
      clean.add(line);
    } else if (activeFence != null) {
      clean.add(line);
    } else {
      final trimmed = _listLine.hasMatch(line) ? line.trimRight() : line.trim();
      blanks = trimmed.isEmpty ? blanks + 1 : 0;
      if (blanks <= 1) clean.add(trimmed);
    }
  }
  return clean.join('\n').trim();
}

/// Browsers strip surrounding whitespace from `href` before resolving it; an
/// unparseable value keeps the link text and drops the target instead of
/// failing the whole page.
String? _resolveHref(String? raw, Uri? baseUri) {
  final value = raw?.trim();
  if (value == null || value.isEmpty) return null;
  final uri = Uri.tryParse(value);
  if (uri == null) return null;
  return baseUri?.resolveUri(uri).toString() ?? value;
}

final _backtickRuns = RegExp(r'`{3,}');
final _listLine = RegExp(r'^ {0,32}- ');

final _htmlTagPrefix = RegExp(r'^<\s*(/?)\s*');
final _htmlTagName = RegExp(r'[a-zA-Z][a-zA-Z0-9:-]*');

// These only inspect the fixed prefix and delimiter, never the remaining body.
final Map<String, RegExp> _rawTextStarts = {
  for (final tag in const ['script', 'style'])
    tag: RegExp('</$tag(?=[\\s/>])', caseSensitive: false),
};

class _HtmlTokens {
  _HtmlTokens(this.html);

  final String html;
  int _position = 0;
  int _tagEnd = -1;
  int _commentEnd = -1;

  // Both the cursor and cached terminators move forward. Remember a missing
  // terminator too, so repeated unclosed openers cannot rescan the suffix.
  int _findTagEnd(int start) {
    if (_tagEnd < start) {
      final found = html.indexOf('>', start);
      _tagEnd = found < 0 ? html.length : found;
    }
    return _tagEnd;
  }

  String? next() {
    while (_position < html.length) {
      final start = _position;
      if (html.codeUnitAt(start) != 60) {
        final found = html.indexOf('<', start);
        _position = found < 0 ? html.length : found;
        return html.substring(start, _position);
      }
      if (html.startsWith('<!--', start)) {
        if (_commentEnd < start + 4) {
          final found = html.indexOf('-->', start + 4);
          _commentEnd = found < 0 ? html.length : found;
        }
        if (_commentEnd < html.length) {
          _position = _commentEnd + 3;
          continue;
        }
      }
      final end = _findTagEnd(start + 1);
      if (end == html.length || end == start + 1) {
        // Preserve the forgiving reader's lone `<` and `<>` handling.
        _position++;
        continue;
      }
      _position = end + 1;
      if (html.startsWith('<!', start)) continue;
      return html.substring(start, _position);
    }
    return null;
  }

  void skipRawText(RegExp endTagStart) {
    while (_position < html.length) {
      final start = html.indexOf('<', _position);
      if (start < 0) break;
      if (endTagStart.matchAsPrefix(html, start) != null) {
        final end = _findTagEnd(start + 2);
        _position = end < html.length ? end + 1 : html.length;
        return;
      }
      _position = start + 1;
    }
    _position = html.length;
  }
}

String? _attribute(String tag, String name) {
  final match = RegExp(
    '$name\\s*=\\s*["\']([^"\']*)["\']',
    caseSensitive: false,
  ).firstMatch(tag);
  return match == null ? null : decodeHtmlEntities(match[1]!);
}

class _WebBodyTooLarge implements Exception {
  const _WebBodyTooLarge(this.isPdf);

  final bool isPdf;
}
