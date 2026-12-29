// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:xml/xml.dart';

import '../../../tools/public_url_fetch_transport.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import 'web_extractor.dart';
import 'mcp_search_provider.dart';

/// Keyless search through an explicitly selected, public search endpoint.
class NativeWebSearch {
  NativeWebSearch({
    PublicUrlFetchTransport? transport,
    Map<String, NativeSearchProvider>? providers,
    this.totalTimeout = const Duration(seconds: 30),
  }) : _transport = transport ?? PublicUrlFetchTransport(),
       _providers = Map.unmodifiable({
         'exa_mcp': McpSearchProvider('exa_mcp'),
         'parallel_mcp': McpSearchProvider('parallel_mcp'),
         ...?providers,
       });

  final PublicUrlFetchTransport _transport;
  final Map<String, NativeSearchProvider> _providers;
  final Duration totalTimeout;

  /// Default qualified anonymous search provider.
  static const defaultBackend = 'exa_mcp';

  static const supportedBackends = {
    'duckduckgo_lite',
    'bing_rss',
    'exa_mcp',
    'parallel_mcp',
  };

  /// Resolves only the fixed endpoint of an explicitly selected backend.
  static Uri requestUri(String query, String backend) => switch (backend) {
    'duckduckgo_lite' => Uri.https('lite.duckduckgo.com', '/lite/', {
      'q': query,
    }),
    'bing_rss' => Uri.https('www.bing.com', '/search', {
      'format': 'rss',
      'q': query,
    }),
    'exa_mcp' => Uri.https('mcp.exa.ai', '/mcp'),
    'parallel_mcp' => Uri.https('search.parallel.ai', '/mcp'),
    _ => throw const FormatException('Unsupported search backend'),
  };

  Future<Map<String, Object?>> search(
    String query, {
    int limit = 5,
    String backend = defaultBackend,
    String? fallbackBackend,
    Future<void>? cancellationSignal,
  }) async {
    if (query.trim().isEmpty ||
        query.length > 2000 ||
        limit < 1 ||
        limit > 10 ||
        !supportedBackends.contains(backend) ||
        (fallbackBackend != null &&
            (fallbackBackend == backend ||
                !{'exa_mcp', 'parallel_mcp'}.contains(backend) ||
                !{'exa_mcp', 'parallel_mcp'}.contains(fallbackBackend)))) {
      return {
        'backend': backend,
        'status': 'invalid_arguments',
        'error':
            'Provide a nonempty query (at most 2000 characters), limit 1–10, and a supported backend.',
      };
    }
    final requestedBackend = backend;
    var receivedBytes = 0;
    final attempts = <Map<String, Object?>>[];
    final stopped = Completer<void>();
    final finished = Completer<void>();
    final clock = Stopwatch()..start();
    Object? abortError;
    PublicUrlFetchResponse? response;
    void stop(Object error) {
      if (finished.isCompleted || abortError != null) return;
      abortError = error;
      stopped.complete();
      final responseToClose = response;
      if (responseToClose != null) {
        _observeCleanup(responseToClose.close, 'response_close');
      }
    }

    void checkpoint() {
      if (abortError != null) throw abortError!;
      if (clock.elapsed >= totalTimeout) {
        stop(TimeoutException('Search deadline exceeded'));
        throw abortError!;
      }
    }

    final timer = Timer(
      totalTimeout,
      () => stop(TimeoutException('Search deadline exceeded')),
    );
    if (cancellationSignal != null) {
      unawaited(
        Future.any([cancellationSignal, finished.future]).then((_) {
          if (!finished.isCompleted) stop(const PublicUrlFetchCancelled());
        }),
      );
    }
    Future<T> active<T>(Future<T> work) =>
        Future.any([
          work,
          stopped.future.then<T>((_) => throw abortError!),
        ]).then((value) {
          checkpoint();
          return value;
        });
    Future<Map<String, Object?>> readResponse() async {
      await active(Future<void>.delayed(Duration.zero));
      checkpoint();
      final fetched = await active(
        (backend == 'exa_mcp' || backend == 'parallel_mcp'
                ? _providers[backend]!.request(
                    _transport,
                    query,
                    limit,
                    stopped.future,
                  )
                : _transport.get(
                    requestUri(query, backend),
                    cancellationSignal: stopped.future,
                  ))
            .then((value) {
              response = value;
              if (abortError != null) {
                _observeCleanup(value.close, 'late_response_close');
                throw abortError!;
              }
              checkpoint();
              return value;
            }),
      );
      response = fetched;
      if (fetched.statusCode == 202 ||
          fetched.statusCode == 403 ||
          fetched.statusCode == 429) {
        return {
          'backend': backend,
          'status': 'blocked',
          'error':
              'Search endpoint challenged or rate limited the request; no search evidence was obtained.',
        };
      }
      if (fetched.statusCode != 200) {
        return {
          'backend': backend,
          'status': 'http_error',
          'error': 'Search endpoint returned HTTP ${fetched.statusCode}.',
        };
      }
      final contentType = fetched
          .header('content-type')
          ?.split(';')
          .first
          .trim()
          .toLowerCase();
      checkpoint();
      if (({'exa_mcp', 'parallel_mcp'}.contains(backend) &&
              !{
                'application/json',
                'text/event-stream',
              }.contains(contentType)) ||
          contentType == null ||
          !{
            'text/html',
            'application/xhtml+xml',
            'application/rss+xml',
            'application/xml',
            'text/xml',
            if (backend == 'exa_mcp' || backend == 'parallel_mcp')
              'application/json',
            if (backend == 'exa_mcp' || backend == 'parallel_mcp')
              'text/event-stream',
          }.contains(contentType)) {
        return {
          'backend': backend,
          'status': 'unsupported_response',
          'error':
              'Search endpoint returned an unsupported response type; no search evidence was obtained.',
        };
      }
      final bytes = BytesBuilder(copy: false);
      final iterator = StreamIterator(fetched.body);
      try {
        while (await active(
          iterator.moveNext().timeout(_transport.receiveTimeout),
        )) {
          receivedBytes += iterator.current.length;
          if (receivedBytes > 512 * 1024) {
            return {
              'backend': backend,
              'status': 'oversized',
              'error': 'Search response exceeded the byte budget.',
            };
          }
          bytes.add(iterator.current);
        }
      } finally {
        _observeCleanup(iterator.cancel, 'stream_cancel');
      }
      final result = parse(
        utf8.decode(bytes.takeBytes()),
        backend: backend,
        limit: limit,
        provider: _providers[backend],
      );
      checkpoint();
      return result;
    }

    try {
      while (true) {
        Map<String, Object?> result;
        try {
          result = await readResponse();
          // log-hygiene: ignore reported in sanitized attempt outcome
        } on McpSearchError catch (error) {
          result = {
            'backend': backend,
            'status': error.status,
            'error':
                'Anonymous search provider rejected the request; no search evidence was obtained.',
          };
          // log-hygiene: ignore reported in sanitized attempt outcome
        } on FormatException {
          result = {
            'backend': backend,
            'status': 'unrecognized_response',
            'error':
                'Search response was malformed; no search evidence was obtained.',
          };
        } on PublicUrlFetchCancelled {
          rethrow;
          // log-hygiene: ignore reported in sanitized attempt outcome
        } on TimeoutException {
          checkpoint();
          result = {
            'backend': backend,
            'status': 'timed_out',
            'error':
                'Search provider timed out; no search evidence was obtained.',
          };
          // log-hygiene: ignore reported in sanitized attempt outcome
        } on Exception {
          result = {
            'backend': backend,
            'status': 'fetch_error',
            'error':
                'Search endpoint could not be read; no search evidence was obtained.',
          };
        }
        await active(response?.close() ?? Future<void>.value());
        checkpoint();
        response = null;
        attempts.add({'backend': backend, 'status': result['status']});
        if (fallbackBackend == null ||
            attempts.length >= 2 ||
            !{
              'blocked',
              'provider_error',
              'unrecognized_response',
              'unsupported_response',
              'http_error',
              'fetch_error',
              'timed_out',
              'empty',
            }.contains(result['status'])) {
          return {
            ...result,
            'requested_backend': requestedBackend,
            'attempts': attempts,
            if (attempts.length > 1) 'fallback_from': requestedBackend,
          };
        }
        backend = fallbackBackend;
      }
      // log-hygiene: ignore reported in typed web_search tool result as unrecognized_response
    } on FormatException {
      return {
        'backend': backend,
        'status': 'unrecognized_response',
        'error':
            'Search response was malformed; no search evidence was obtained.',
      };
      // log-hygiene: ignore reported in typed web_search tool result as cancelled
    } on PublicUrlFetchCancelled {
      return {
        'backend': backend,
        'status': 'cancelled',
        'requested_backend': requestedBackend,
        'attempts': [
          ...attempts,
          {'backend': backend, 'status': 'cancelled'},
        ],
        'cancelled': true,
        'error': 'Search cancelled.',
      };
      // log-hygiene: ignore reported in typed web_search tool result as timed_out
    } on TimeoutException {
      return {
        'backend': backend,
        'status': 'timed_out',
        'requested_backend': requestedBackend,
        'attempts': [
          ...attempts,
          {'backend': backend, 'status': 'timed_out'},
        ],
        'error': 'Search deadline exceeded; no search evidence was obtained.',
      };
      // log-hygiene: ignore reported in typed web_search tool result as fetch_error
    } on Exception {
      return {
        'backend': backend,
        'status': 'fetch_error',
        'requested_backend': requestedBackend,
        'attempts': [
          ...attempts,
          {'backend': backend, 'status': 'fetch_error'},
        ],
        'error':
            'Search endpoint could not be read; no search evidence was obtained.',
      };
    } finally {
      timer.cancel();
      if (!finished.isCompleted) finished.complete();
      final responseToClose = response;
      if (responseToClose != null) {
        _observeCleanup(responseToClose.close, 'response_close');
      }
    }
  }

  /// Parses endpoint output without treating challenge pages as empty evidence.
  static Map<String, Object?> parse(
    String body, {
    required String backend,
    int limit = 5,
    NativeSearchProvider? provider,
  }) {
    if (backend != 'exa_mcp' &&
        backend != 'parallel_mcp' &&
        RegExp(
          r'<form[^>]*anomaly\.js|<form[^>]*challenge-form|class=["\x27][^"\x27]*anomaly-modal|<form[^>]*action=["\x27][^"\x27]*(?:login|sign.?in)|<input[^>]*(?:name|type)=["\x27]password',
          caseSensitive: false,
        ).hasMatch(body)) {
      return {
        'backend': backend,
        'status': 'blocked',
        'error':
            'Search endpoint returned a challenge; no search evidence was obtained.',
      };
    }
    final results = <Map<String, Object?>>[];
    var truncated = false;
    final seen = <String>{};
    void add(String title, String url, String description) {
      if (url.length > 2048) {
        truncated = true;
        return;
      }
      final uri = Uri.tryParse(url);
      if (uri == null ||
          !{'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          !seen.add(url)) {
        return;
      }
      String bound(String text, int count) =>
          String.fromCharCodes(text.runes.take(count));
      final boundedTitle = bound(title, 300);
      final boundedDescription = bound(description, 800);
      if (boundedTitle != title || boundedDescription != description) {
        truncated = true;
      }
      final item = <String, Object?>{
        'title': boundedTitle,
        'url': url,
        'description': boundedDescription,
        if (boundedTitle != title || boundedDescription != description)
          'truncated': true,
      };
      if (results.length >= limit ||
          utf8.encode(jsonEncode([...results, item])).length > 24000) {
        truncated = true;
        return;
      }
      results.add(item);
    }

    if (backend == 'exa_mcp' || backend == 'parallel_mcp') {
      final rows = (provider ?? McpSearchProvider(backend)).parse(body);
      for (final row in rows) {
        add(row['title']!, row['url']!, row['description']!);
      }
      if (rows.isNotEmpty && results.isEmpty) {
        throw const FormatException('Search metadata contains no usable URL');
      }
    } else if (backend == 'bing_rss') {
      final document = XmlDocument.parse(body);
      if (document.rootElement.name.local != 'rss' ||
          document.rootElement.getElement('channel') == null) {
        throw const FormatException('Expected search RSS');
      }
      for (final item in document.findAllElements('item')) {
        add(
          item.getElement('title')?.innerText ?? '',
          item.getElement('link')?.innerText ?? '',
          item.getElement('description')?.innerText ?? '',
        );
      }
    } else {
      final anchors = RegExp(
        r'<a\b([^>]*\bclass\s*=\s*["\x27][^"\x27]*\bresult-link\b[^"\x27]*["\x27][^>]*)>([\s\S]*?)</a>',
        caseSensitive: false,
      );
      final matches = anchors.allMatches(body).toList();
      for (var index = 0; index < matches.length; index++) {
        final anchor = matches[index];
        final href = RegExp(
          r'\bhref\s*=\s*["\x27]([^"\x27]*)["\x27]',
          caseSensitive: false,
        ).firstMatch(anchor[1]!);
        if (href == null) continue;
        var url = htmlToMarkdown(href[1]!);
        if (url.startsWith('//')) url = 'https:$url';
        final parsed = Uri.tryParse(url);
        if (parsed?.host == 'duckduckgo.com' && parsed!.path == '/l/') {
          url = parsed.queryParameters['uddg'] ?? '';
        }
        final following = body.substring(
          anchor.end,
          index + 1 < matches.length ? matches[index + 1].start : body.length,
        );
        final snippet = RegExp(
          r'<td\b[^>]*class\s*=\s*["\x27]result-snippet["\x27][^>]*>([\s\S]*?)</td>',
          caseSensitive: false,
        ).firstMatch(following);
        add(
          htmlToMarkdown(anchor[2]!).trim(),
          url,
          snippet == null ? '' : htmlToMarkdown(snippet[1]!).trim(),
        );
      }
      if (results.isEmpty &&
          !RegExp(
            r'No more results|No results found|no-results',
            caseSensitive: false,
          ).hasMatch(body)) {
        return {
          'backend': backend,
          'status': 'unrecognized_response',
          'error':
              'Search response format was not recognized; absence of results is not established.',
        };
      }
    }
    return {
      'backend': backend,
      'status': results.isEmpty ? 'empty' : 'ok',
      'results': results.take(limit).toList(),
      'evidence_scope': 'search_result_metadata_only',
      if (truncated) 'truncated': true,
    };
  }
}

// Cleanup may finish after a typed Stop/deadline outcome. Observe failures
// without extending that deadline or exposing vendor-controlled diagnostics.
void _observeCleanup(Future<void> Function() cleanup, String phase) {
  unawaited(
    Future<void>.sync(cleanup).then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          LogEvents.toolsUrlFetchDegraded,
          fields: {
            'failureType': LogValue.errorType(error),
            'cleanupPhase': LogValue.token(phase),
          },
        );
      },
    ),
  );
}
