// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/agent/runtime/web/web_page_failure.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

void main() {
  const fixtures = {
    'encoded_named': 'page_not_found',
    'encoded_numeric': 'page_error',
    'header_before_error': 'page_not_found',
    'forbidden_article': null,
    'not_found_article': null,
    'inflated_error': 'page_not_found',
  };
  for (final entry in fixtures.entries) {
    test('soft error fixture ${entry.key}', () async {
      final html = File(
        'test/fixtures/web_pages/${entry.key}.html',
      ).readAsStringSync();
      final page = (await WebExtractor(
        transport: _FixtureTransport(html),
      ).extract(['https://example.org/page'])).single;
      expect(page.status, WebExtractStatus.ok);
      expect(page.failureCode, entry.value);
      expect(page.content, isNotEmpty);
    });
  }
  for (final status in [404, 500]) {
    test('HTTP $status wins over HTML heuristics', () async {
      final html = File(
        'test/fixtures/web_pages/http_error.html',
      ).readAsStringSync();
      final page = (await WebExtractor(
        transport: _FixtureTransport(html, status: status),
      ).extract(['https://example.org/page'])).single;
      expect(page.status, WebExtractStatus.error);
      expect(
        page.failureCode,
        status == 404 ? 'http_not_found' : 'http_server_error',
      );
      expect(page.content, isNull);
    });
  }
  for (final title in ['Forbidden', 'Page Not Found']) {
    test('repeated article prose with matching labels: $title', () {
      expect(
        webPageFailure(
          text:
              'This article discusses how people write about cultural history. ' *
              40,
          title: title,
          headings: [title],
        ),
        isNull,
      );
    });
  }
  test('long matching browser title and heading are not proof of an error', () {
    expect(
      webPageFailure(
        text: htmlToMarkdown(
          File(
            'test/fixtures/web_pages/forbidden_article.html',
          ).readAsStringSync(),
        ),
        title: 'Forbidden',
        headings: ['Forbidden'],
      ),
      isNull,
    );
  });
  test('long missing-page article labels do not overrule the article', () {
    final article = File(
      'test/fixtures/web_pages/forbidden_article.html',
    ).readAsStringSync();
    final renamedArticle = article.replaceAll('Forbidden', 'Page Not Found');
    expect(
      htmlPageFailure(
        renamedArticle,
        readableText: htmlToMarkdown(renamedArticle),
      ),
      isNull,
    );
  });
  test('a truncated browser read cannot prove a short error page', () {
    expect(
      webPageFailure(
        text: 'Forbidden',
        title: 'Forbidden',
        headings: ['Forbidden'],
        truncated: true,
      ),
      isNull,
    );
  });
  test('later browser heading identifies a short error template', () {
    expect(
      webPageFailure(
        text: 'Example Library\nPage not found\nTry a search.',
        headings: ['Example Library', 'Page not found'],
      ),
      'page_not_found',
    );
  });
}

class _FixtureTransport extends PublicUrlFetchTransport {
  _FixtureTransport(this.html, {this.status = 200});
  final String html;
  final int status;

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => PublicUrlFetchResponse(
    uri: uri,
    statusCode: status,
    body: Stream.value(utf8.encode(html)),
    headerReader: (name) => name == 'content-type' ? 'text/html' : null,
    close: () {},
  );
}
