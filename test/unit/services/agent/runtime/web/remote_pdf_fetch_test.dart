// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

class _Transport extends PublicUrlFetchTransport {
  _Transport(this.mime, this.chunks, {this.length, this.closeResponse});
  final String mime;
  final List<List<int>> chunks;
  final int? length;
  final FutureOr<void> Function()? closeResponse;
  int calls = 0;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    calls++;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: 200,
      body: Stream.fromIterable(chunks),
      headerReader: (name) => name == HttpHeaders.contentTypeHeader
          ? mime
          : name == HttpHeaders.contentLengthHeader
          ? length?.toString()
          : null,
      close: closeResponse ?? () {},
    );
  }
}

void main() {
  test(
    'anonymous PDF is a bounded native source rather than a model-server request',
    () async {
      final page = (await WebExtractor(
        transport: _Transport('application/pdf', [
          utf8.encode('%PDF-1.7\nsource'),
        ]),
      ).extract(['https://example.org/source.pdf'])).single;
      expect(page.status.name, 'pdf');
      expect(page.error, isNull);
    },
  );
  test('HTML mislabeled PDF is a typed invalid source', () async {
    final page = (await WebExtractor(
      transport: _Transport('application/pdf', [
        utf8.encode('<html>challenge</html>'),
      ]),
    ).extract(['https://example.org/source.pdf'])).single;
    expect(page.status, WebExtractStatus.error);
    expect(page.error, 'pdf_invalid_content');
  });
  test('PDF streamed size is limited independently of declared size', () async {
    final page = (await WebExtractor(
      transport: _Transport('application/pdf', [
        utf8.encode('%PDF-1.7\n'),
        List.filled(8 * 1024 * 1024, 0),
      ], length: 20),
    ).extract(['https://example.org/source.pdf'])).single;
    expect(page.status, WebExtractStatus.error);
    expect(page.error, 'pdf_too_large');
  });
  test('stalled response cleanup cannot stall deadline result', () async {
    final close = Completer<void>();
    final page =
        (await WebExtractor(
                  transport: _Transport('text/plain', [
                    utf8.encode('source'),
                  ], closeResponse: () => close.future),
                  totalTimeout: const Duration(milliseconds: 30),
                )
                .extract(['https://example.org/source'])
                .timeout(const Duration(milliseconds: 200)))
            .single;
    expect(page.status, WebExtractStatus.timedOut);
    close.complete();
  });
  test('declared PDF over cap is rejected before the body is read', () async {
    final page = (await WebExtractor(
      transport: _Transport('application/pdf', [
        utf8.encode('%PDF-1.7'),
      ], length: 8 * 1024 * 1024 + 1),
    ).extract(['https://example.org/source.pdf'])).single;
    expect(page.error, 'pdf_too_large');
  });
  test(
    'exact PDF cap and fragmented magic retain complete original bytes',
    () async {
      final chunks = [
        for (final byte in '%PDF-'.codeUnits) [byte],
        List.filled(8 * 1024 * 1024 - 5, 32),
      ];
      final page = (await WebExtractor(
        transport: _Transport(
          'application/octet-stream',
          chunks,
          length: 8 * 1024 * 1024,
        ),
      ).extract(['https://example.org/source'])).single;
      expect(page.status, WebExtractStatus.pdf);
      expect(page.pdfBytes!.length, 8 * 1024 * 1024);
      expect(page.pdfBytes!.take(5), '%PDF-'.codeUnits);
    },
  );
  test(
    'PDF magic under textual MIME uses PDF cap while ordinary text uses 4 MiB',
    () async {
      final pdf = (await WebExtractor(
        transport: _Transport('text/plain', [
          utf8.encode('%PDF-1.7'),
          List.filled(512 * 1024, 32),
        ]),
      ).extract(['https://example.org/source'])).single;
      expect(pdf.status, WebExtractStatus.pdf);
      const ceiling = 4 * 1024 * 1024;
      for (final size in [512 * 1024 + 1, ceiling, ceiling + 1]) {
        String? saved;
        final text = (await WebExtractor(
          transport: _Transport('text/plain', [List.filled(size, 65)]),
          spillWriter: (_, content, check) async {
            check();
            saved = content;
            return '/workspace/source.md';
          },
        ).extract(['https://example.org/source'])).single;
        expect(text.status, WebExtractStatus.ok);
        expect(text.error, isNull);
        expect(text.failureCode, isNull);
        expect(text.truncated, isTrue);
        expect(saved, 'A' * (size > ceiling ? ceiling : size));
        expect(text.content, startsWith('AAAA'));
        expect(
          text.content,
          contains(
            size > ceiling
                ? 'Partial text saved to: /workspace/source.md'
                : 'Full text saved to: /workspace/source.md',
          ),
        );
      }
    },
  );
  test(
    'same-host redirect preserves final PDF URL and cross-host needs fresh authority',
    () async {
      final same = _RedirectTransport('/final.pdf');
      final page = (await WebExtractor(
        transport: same,
      ).extract(['https://example.org/start'])).single;
      expect(page.status, WebExtractStatus.pdf);
      expect(page.url, 'https://example.org/start');
      expect(page.finalUrl, 'https://example.org/final.pdf');
      expect(same.calls, 2);
      final cross = _RedirectTransport('https://other.example/source.pdf');
      final denied = (await WebExtractor(
        transport: cross,
      ).extract(['https://example.org/start'])).single;
      expect(denied.status, WebExtractStatus.error);
      expect(denied.error, contains('separate'));
      expect(cross.calls, 1);
    },
  );
  test('cleanup errors are observed and produce a sanitized failure', () async {
    final page = (await WebExtractor(
      transport: _Transport(
        'text/plain',
        [utf8.encode('source')],
        closeResponse: () =>
            Future<void>.error(StateError('private synthetic contents')),
      ),
    ).extract(['https://example.org/source'])).single;
    expect(page.status, WebExtractStatus.error);
    expect(page.error, 'Fetch cleanup failed. Retry the read.');
    expect(page.failureCode, 'cleanup_failed');
    expect(page.content, isNull);
    expect(page.error, isNot(contains('private')));
  });
}

class _RedirectTransport extends PublicUrlFetchTransport {
  _RedirectTransport(this.location);
  final String location;
  int calls = 0;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    calls++;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: calls == 1 ? 302 : 200,
      body: Stream.value(utf8.encode('%PDF-1.7')),
      headerReader: (name) => name == HttpHeaders.locationHeader
          ? location
          : name == HttpHeaders.contentTypeHeader
          ? 'application/pdf'
          : null,
      close: () {},
    );
  }
}
