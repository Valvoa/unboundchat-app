// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

void main() {
  for (final mime in ['text/plain', 'text/html']) {
    for (final advertised in [null, 20 * 1024 * 1024]) {
      test('large page $mime advertised=$advertised is extracted', () async {
        final transport = _BoundedTextTransport(
          mime,
          utf8.encode(
            mime == 'text/html'
                ? '<p>Readable source ${'facts ' * 60}</p><script>${'x' * 600000}</script>'
                : 'Readable source ${'x' * 600000}',
          ),
          advertised: advertised,
        );
        final page = (await WebExtractor(
          transport: transport,
        ).extract(['https://example.org/page'])).single;
        expect(page.status, WebExtractStatus.ok);
        expect(page.content, contains('Readable source'));
      });
    }
  }

  for (final width in [2, 3, 4]) {
    test(
      'byte ceiling bounds reads and safely cuts UTF-8 width=$width',
      () async {
        const ceiling = 4 * 1024 * 1024;
        final character = switch (width) {
          2 => 'é',
          3 => '€',
          _ => '😀',
        };
        final transport = _BoundedTextTransport('text/html', [
          ...List.filled(ceiling - 1, 65),
          ...utf8.encode(character),
          66,
        ], advertised: 100 * ceiling);
        var decodedChars = 0;
        final page = (await WebExtractor(
          transport: transport,
          htmlReader: (html, {baseUri}) {
            decodedChars = html.length;
            expect(html, isNot(contains('\uFFFD')));
            expect(html.endsWith('A'), isTrue);
            return 'Useful prefix';
          },
        ).extract(['https://example.org/page'])).single;
        expect(page.status, WebExtractStatus.ok);
        expect(page.content, startsWith('Useful prefix'));
        expect(page.truncated, isTrue);
        expect(decodedChars, ceiling - 1);
        expect(transport.chunksRead, 1);
        expect(transport.closed, isTrue);
      },
    );
  }

  test('ceiling keeps output and spilled prefix bounded', () async {
    const ceiling = 4 * 1024 * 1024;
    String? spilled;
    final transport = _BoundedTextTransport(
      'text/plain',
      List.filled(ceiling + 100000, 65),
    );
    final page = (await WebExtractor(
      transport: transport,
      spillWriter: (name, content, check) async {
        check();
        spilled = content;
        return '/workspace/prefix.md';
      },
    ).extract(['https://example.org/page'], charLimit: 2000)).single;
    expect(page.status, WebExtractStatus.ok);
    expect(page.truncated, isTrue);
    expect(spilled, hasLength(ceiling));
    expect(
      page.content,
      contains('Partial text saved to: /workspace/prefix.md'),
    );
    expect(page.content, isNot(contains('Full text saved')));
    expect(
      page.content,
      contains('4194304 admitted clean characters (partial page)'),
    );
    // Existing head/tail rules add a bounded explanatory footer.
    expect(page.content!.length, lessThan(3000));
    expect(transport.chunksRead, 1);
  });

  test('below ceiling spill retains the full text and exact output', () async {
    final body = 'A' * 3000;
    String? spilled;
    final page = (await WebExtractor(
      transport: _BodyTransport('text/plain', body),
      spillWriter: (name, content, check) async {
        check();
        spilled = content;
        return '/workspace/full.md';
      },
    ).extract(['https://example.org/page'], charLimit: 2000)).single;
    expect(page.status, WebExtractStatus.ok);
    expect(page.truncated, isTrue);
    expect(spilled, body);
    expect(
      page.content,
      '${'A' * 1500}\n\n[... middle omitted — see footer ...]\n\n'
      '${'A' * 500}\n\n──────── [TRUNCATED] ────────\n'
      'Showing 1500 chars (head) + 500 chars (tail) '
      'of 3000 total clean characters.\n'
      'Full text saved to: /workspace/full.md\n'
      'To read the omitted middle: read_file path="/workspace/full.md" '
      'offset=2 limit=200 (raise/lower offset to page through it).\n'
      '─────────────────────────────',
    );
  });

  test('PDF byte and advertised limits remain 8 MiB', () async {
    for (final advertised in [null, 8 * 1024 * 1024 + 1]) {
      final page = (await WebExtractor(
        transport: _BoundedTextTransport('application/pdf', [
          ...utf8.encode('%PDF-'),
          ...List.filled(8 * 1024 * 1024, 65),
        ], advertised: advertised),
      ).extract(['https://example.org/page'])).single;
      expect(page.failureCode, 'pdf_too_large');
      expect(page.pdfBytes, isNull);
    }
    final page = (await WebExtractor(
      transport: _BoundedTextTransport('application/pdf', [
        ...utf8.encode('%PDF-'),
        ...List.filled(600000, 65),
      ]),
    ).extract(['https://example.org/page'])).single;
    expect(page.status, WebExtractStatus.pdf);
    expect(page.pdfBytes, hasLength(601029));
  });

  test('code fences depend only on their own block', () {
    final markdown = htmlToMarkdown(
      '<script>${'`' * 2000}</script>${'<pre>  x</pre>' * 1000}',
    );
    expect(markdown.length, lessThan(20000));
    expect('```\n  x\n```'.allMatches(markdown), hasLength(1000));
    expect(
      htmlToMarkdown('<pre>```\n  one</pre><pre>  two</pre>'),
      '````\n```\n  one\n````\n\n```\n  two\n```',
    );
  });

  for (final html in [
    '${'<ul>' * 17}${'<li>x' * 90000}',
    '<tr><td>${'x' * 2000}</td>${'</td>' * 2000}</tr>',
  ]) {
    test(
      'HTML output limit reports parser refusal and diagnostic ${html.length}',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final page = (await WebExtractor(
          transport: _BodyTransport('text/html', html),
        ).extract(['https://example.org/page'])).single;
        expect(page.status, WebExtractStatus.error);
        expect(page.failureCode, 'response_format_invalid');
        expect(page.failureStage, 'html');
        expect(page.fault?.code, 'parse_failed');
        expect(page.fault?.origin, 'web_extractor.html');
        expect(lines.join('\n'), contains('event=tools.url_fetch.degraded'));
        expect(lines.join('\n'), contains('failureType=FormatException'));
        expect(
          lines.join('\n'),
          contains('errorCode=operation_invalid_format'),
        );
      },
    );
  }

  test(
    'HTML parser keeps the public error token and classified fault',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final page = (await WebExtractor(
        transport: _BodyTransport('text/html', '<p>PRIVATE_PARSER_BODY</p>'),
        htmlReader: (html, {baseUri}) =>
            throw StateError('PRIVATE_PARSER_BODY'),
      ).extract(['https://example.org/page'])).single;

      expect(page.status, WebExtractStatus.error);
      expect(page.failureCode, 'parser_failed');
      expect(page.failureStage, 'html');
      expect(page.fault?.code, 'parse_failed');
      expect(AgentFaultClassifier.tokenCode(page.failureCode), 'parse_failed');
      expect(page.error, isNot(contains('PRIVATE_PARSER_BODY')));
      final log = lines.join('\n');
      expect(log, contains('event=tools.url_fetch.degraded'));
      expect(log, contains('failureType=StateError'));
      expect(log, isNot(contains('PRIVATE_PARSER_BODY')));
    },
  );

  for (final mime in [
    'application/markdown; charset=utf-8',
    'application/x-markdown',
  ]) {
    test('read legitimate markdown media type $mime', () async {
      final page = (await WebExtractor(
        transport: _BodyTransport(mime, '# Readable\nContent'),
      ).extract(['https://example.org/page'])).single;
      expect(page.status, WebExtractStatus.ok);
      expect(page.content, '# Readable\nContent');
    });
  }
  for (final encoding in ['gzip', 'deflate']) {
    test('stream $encoding decoding keeps text and PDF limits', () async {
      final codec = encoding == 'gzip' ? gzip : zlib;
      for (final pdf in [false, true]) {
        final body = pdf ? '%PDF-1.7\noriginal bytes' : '# Readable\nContent';
        final page = (await WebExtractor(
          transport: _EncodedTransport(
            codec.encode(utf8.encode(body)),
            encoding,
            pdf ? 'application/pdf' : 'text/plain',
          ),
        ).extract(['https://example.org/page'])).single;
        expect(page.status, pdf ? WebExtractStatus.pdf : WebExtractStatus.ok);
        expect(pdf ? utf8.decode(page.pdfBytes!) : page.content, body);
      }
      final oversized = (await WebExtractor(
        transport: _EncodedTransport(
          codec.encode(List.filled(4 * 1024 * 1024 + 1, 65)),
          encoding,
          'text/plain',
        ),
      ).extract(['https://example.org/page'])).single;
      expect(oversized.status, WebExtractStatus.ok);
      expect(oversized.content, contains('AAAA'));
      expect(oversized.truncated, isTrue);
    });
  }
  test('already decompressed response is not decoded twice', () async {
    final page = (await WebExtractor(
      transport: _EncodedTransport(
        utf8.encode('Decoded text'),
        'gzip',
        'text/plain',
        decompressed: true,
      ),
    ).extract(['https://example.org/page'])).single;
    expect(page.content, 'Decoded text');
  });

  for (final pdf in [false, true]) {
    test('encoded wire limit preserves public size failure PDF=$pdf', () async {
      final page = (await WebExtractor(
        transport: _EncodedTransport(
          List.filled(8 * 1024 * 1024 + 1, 0),
          'gzip',
          pdf ? 'application/pdf' : 'text/plain',
          chunked: false,
        ),
      ).extract(['https://example.org/page'])).single;
      expect(page.status, WebExtractStatus.error);
      expect(page.failureCode, pdf ? 'pdf_too_large' : 'page_too_large');
      expect(page.failureStage, 'body');
      if (pdf) expect(page.error, 'pdf_too_large');
    });
  }

  test('fix S6 timeout during active spill has unknown outcome', () async {
    final page = (await WebExtractor(
      transport: _BodyTransport('text/plain', 'x' * 4000),
      spillWriter: (_, content, guard) async => throw TimeoutException('write'),
    ).extract(['https://example.org/page'], charLimit: 2000)).single;
    expect(page.outcomeUnknown, true);
    expect(page.status, WebExtractStatus.timedOut);
    expect(page.error, contains('workspace'));
  });
  for (final title in [
    'Site | Page Not Found',
    'Page Not Found - Ticketmaster',
    'доступ запрещен',
  ]) {
    test('fix S2 S5 two error signals with long page $title', () async {
      final page = (await WebExtractor(
        transport: _BodyTransport(
          'text/html',
          '<title>$title</title><h1>${title == 'доступ запрещен' ? title : 'Not Found'}</h1>'
              '<div>${'Menu link. ' * 1600}</div>',
        ),
      ).extract(['https://example.org/page'])).single;
      expect(page.failureCode, isNotNull);
      expect(page.content, contains('Menu link.'));
    });
  }

  test(
    'fix S2 S5 menu-heavy error is not mistaken for an empty JS shell',
    () async {
      final page = (await WebExtractor(
        transport: _BodyTransport(
          'text/html',
          '<title>Site | Page Not Found</title><h1>Not Found</h1>'
              '<nav>${'Menu link. ' * 1600}</nav>',
        ),
      ).extract(['https://example.org/page'])).single;
      expect(page.failureCode, 'page_not_found');
      expect(page.content, contains('# Not Found'));
    },
  );
  test('fix N1 encoded fence keeps code indentation', () {
    expect(
      htmlToMarkdown('<pre>before\n&#96;&#96;&#96;\n  after</pre>'),
      '````\nbefore\n```\n  after\n````',
    );
  });
  test('fix N1 code containing a fence keeps indentation', () {
    expect(
      htmlToMarkdown(
        '<pre>before\n```\n  after\n</pre><ul><li>one<ul><li>two</li></ul></li></ul>',
      ),
      '````\nbefore\n```\n  after\n\n````\n\n- one\n  - two',
    );
  });
  test('markup inside pre stays in its code block', () {
    expect(htmlToMarkdown('<pre>  a<br>  b</pre>'), '```\n  a\n  b\n```');
  });

  test('pre code retains leading spaces and blank lines', () {
    expect(
      htmlToMarkdown(
        '<pre><code>if (ok) {\n  work();\n\n\n    next();\n}</code></pre>',
      ),
      '```\nif (ok) {\n  work();\n\n\n    next();\n}\n```',
    );
  });
  for (final heading in [
    'Page Not Found',
    'Stranica nije pronađena',
    'Seite nicht gefunden',
    'Página no encontrada',
    'Страница не найдена',
    'Service Unavailable',
    'Access Denied',
  ]) {
    test('short HTML error page: $heading', () async {
      final page = (await WebExtractor(
        transport: _BodyTransport(
          'text/html',
          '<title>$heading</title><h1>$heading</h1><p>Try later.</p>',
        ),
      ).extract(['https://example.org/error'])).single;
      expect(page.status, WebExtractStatus.ok);
      expect(page.failureCode, isNotNull);
      expect(page.content, contains('Try later.'));
    });
  }
  for (final title in [
    '404 | Site',
    'Error 404 - Site',
    'Page not found · GitHub',
    'Page not found: Site',
    'Page not found » Site',
  ]) {
    test('error title segment is recognized: $title', () async {
      final page = (await WebExtractor(
        transport: _BodyTransport(
          'text/html',
          '<title>$title</title><p>Try later.</p>',
        ),
      ).extract(['https://example.org/page'])).single;
      expect(page.failureCode, isNotNull);
    });
  }
  test('status code colon keeps the missing-page phrase', () async {
    final page = (await WebExtractor(
      transport: _BodyTransport(
        'text/html',
        '<title>404: Not Found</title><p>Try later.</p>',
      ),
    ).extract(['https://example.org/page'])).single;
    expect(page.failureCode, 'page_not_found');
  });
  test('a long article with an error phrase as title is not flagged', () async {
    final page = (await WebExtractor(
      transport: _BodyTransport(
        'text/html',
        '<title>Page Not Found</title><p>${'Article content. ' * 100}</p>',
      ),
    ).extract(['https://example.org/article'])).single;
    expect(page.status, WebExtractStatus.ok);
  });
  test('an article mentioning not found remains readable', () async {
    final page = (await WebExtractor(
      transport: _BodyTransport(
        'text/html',
        '<title>Guide to errors</title><h1>Why &quot;page not found&quot; errors happen</h1>'
            '<p>The words not found mean a file is missing.</p>',
      ),
    ).extract(['https://example.org/article'])).single;
    expect(page.status, WebExtractStatus.ok);
  });
  test('same host redirect chain reports final URL', () async {
    final transport = _ChainTransport();
    final page = (await WebExtractor(
      transport: transport,
    ).extract(['https://example.org/start'])).single;
    expect(page.status, WebExtractStatus.ok);
    expect(page.finalUrl, 'https://example.org/end');
  });
  test(
    'cross host redirect keeps last read URL and asks for new permission',
    () async {
      final transport = _ChainTransport(crossHost: true);
      final page = (await WebExtractor(
        transport: transport,
      ).extract(['https://example.org/start'])).single;
      expect(page.status, WebExtractStatus.error);
      expect(page.failureCode, 'redirect_permission_required');
      expect(page.finalUrl, 'https://example.org/middle');
      expect(page.redirectUrlQueryOmitted, true);
      expect(page.error, contains('browser_navigate'));
      expect(transport.requests, hasLength(2));
      expect(page.error, contains('https://other.example/end'));
    },
  );

  for (final fragment in [
    '<',
    '<a',
    '<!--',
    '</script ',
    'tag whitespace',
    '< ',
    '<\t\r\n ',
    '![',
    '![x](data:image/',
  ]) {
    test(
      'converts 512 KiB of unclosed $fragment in under 10 seconds',
      () async {
        const size = 512 * 1024;
        final prefix = fragment == '</script ' ? '<script>' : '';
        final html = fragment == 'tag whitespace'
            ? '<${' ' * (size - 2)}>'
            : '$prefix${fragment * ((size - prefix.length) ~/ fragment.length)}'
                  .padRight(size);
        await _expectFast(html, label: fragment);
      },
    );
  }

  for (final fragment in ['![', '![x](data:image/']) {
    test('extracts 512 KiB of unclosed $fragment from plain text', () async {
      await _expectFast(
        (fragment * (512 * 1024 ~/ fragment.length)).padRight(512 * 1024),
        label: 'plain text $fragment',
        contentType: 'text/plain',
      );
    });
  }

  test(
    'extracts 512 KiB of unclosed link targets in under 10 seconds',
    () async {
      await _expectFast(
        '](' * (512 * 1024 ~/ 2),
        label: 'link targets',
        contentType: 'text/html',
      );
    },
  );

  test(
    'converts 512 KiB of unmatched hidden end tags in under 1 second',
    () async {
      const size = 512 * 1024;
      const count = size ~/ ('<nav>'.length + '</aside>'.length);
      await _expectFast(
        '${'<nav>' * count}${'</aside>' * count}'.padRight(size),
        label: 'hidden end tags',
        bound: const Duration(seconds: 1),
      );
    },
  );

  test('converts 512 KiB of deeply nested lists in under 10 seconds', () async {
    const count = 512 * 1024 ~/ 8;
    await _expectFast(
      '${'<ul>' * count}${'<li>' * count}',
      label: 'nested lists',
    );
  });

  // Minimal structural fragments from arxiv.org/html/1706.03762v7:
  // primary MathML and its TeX annotation describe ONE value, not two.
  test('scientific MathML alternatives do not duplicate numerical evidence', () {
    expect(
      htmlToMarkdown(
        '<p>Training took <math alttext="3.5"><semantics><mn>3.5</mn><annotation encoding="application/x-tex">3.5</annotation></semantics></math> days on <math alttext="8"><semantics><mn>8</mn><annotation encoding="application/x-tex">8</annotation></semantics></math> GPUs.</p>',
      ),
      'Training took 3.5 days on 8 GPUs.',
    );
  });
  test('MathML fallback preserves one value without alttext', () {
    expect(
      htmlToMarkdown(
        '<p><math><semantics><mn>8</mn><annotation encoding="application/x-tex">8</annotation><annotation-xml encoding="MathML-Content"><cn>8</cn></annotation-xml></semantics></math> then <math><mn>9</mn></math></p>',
      ),
      '8 then 9',
    );
  });
  test('math alttext preserves exponents and adjacent distinct numbers', () {
    expect(
      htmlToMarkdown(
        '<p><math alttext="2.3 &amp; 10^{19}"><semantics><mrow><mn>2.3</mn><mo>⋅</mo><msup><mn>10</mn><mn>19</mn></msup></mrow><annotation>duplicate</annotation></semantics></math>; 8 8; <math alttext="8"><mn>8</mn></math><math alttext="9"><mn>9</mn></math></p>',
      ),
      '2.3 & 10^{19}; 8 8; 89',
    );
  });
  test('decodes named currency, punctuation and accented HTML entities', () {
    expect(
      htmlToMarkdown(
        '<p>286,80 &euro; &pound; &copy; M&uuml;ller &mdash; next&hellip; &rarr; &unknown;</p>',
      ),
      '286,80 € £ © Müller — next… → &unknown;',
    );
  });

  test('invalid numeric entities never fail a fetched page', () async {
    for (final entity in [
      '&#99999999;',
      '&#x110000;',
      '&#55296;',
      '&#xDFFF;',
      '&#0;',
      '&#${'9' * 100};',
      '&#x${'F' * 100};',
    ]) {
      final page = (await WebExtractor(
        transport: _BodyTransport('text/html', '<p>Before $entity After</p>'),
      ).extract(['https://example.org/entities'])).single;
      expect(page.status, WebExtractStatus.ok, reason: entity);
      expect(page.content, 'Before \uFFFD After', reason: entity);
    }
  });

  test('valid numeric entities keep their exact code points', () {
    expect(
      htmlToMarkdown('&#65;&#x1F600;&#1114111;&#xD7FF;&#57344;'),
      'A\u{1F600}\u{10FFFF}\uD7FF\uE000',
    );
  });

  test('pre whitespace and inline images survive on small inputs', () {
    final random = Random(5);
    const parts = [
      ' ',
      '\n',
      '\r',
      '\t',
      'a',
      '!',
      '[',
      ']',
      '(',
      ')',
      '![',
      '](',
      'data:',
      'image/',
      'DATA:IMAGE/',
      'data:image/',
      'x',
      '\u00a0',
      '\u2028',
      '\uFEFF',
      'İ',
      '![a](',
      '](data:image/png;base64,AA',
      '  \n  ',
    ];
    for (var sample = 0; sample < 2000; sample++) {
      final body = [
        for (var i = 0, count = 1 + random.nextInt(24); i < count; i++)
          parts[random.nextInt(parts.length)],
      ].join();
      final expected = _regexImages('```\n$body\n```\n\n').trim();
      expect(htmlToMarkdown('<pre>$body</pre>'), expected, reason: body);
    }
  });

  test(
    'shell detection matches the old link-target regex on small inputs',
    () async {
      final random = Random(7);
      const parts = ['a', ']', '(', ')', '](', '](target)', '[IMAGE]', ' '];
      for (var sample = 0; sample < 500; sample++) {
        final body =
            '${'a' * (180 + random.nextInt(30))}${[for (var i = 0; i < 24; i++) parts[random.nextInt(parts.length)]].join()}';
        final html = '$body<nav>${'x' * 4096}</nav>';
        final clean = htmlToMarkdown(html);
        final text = clean
            .replaceAll(RegExp(r'\]\([^)]*\)'), ']')
            .replaceAll(RegExp(r'\[IMAGE(: [^\]]*)?\]'), '')
            .replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
        final page = (await WebExtractor(
          transport: _BodyTransport('text/html', html),
        ).extract(['https://example.org/shell'])).single;
        expect(
          page.status,
          text.length < 200 ? WebExtractStatus.empty : WebExtractStatus.ok,
          reason: body,
        );
        expect(page.content, text.length < 200 ? isNull : clean);
      }
    },
  );

  test('hidden counts track elements closed by an outer end tag', () {
    expect(
      htmlToMarkdown(
        '<aside><nav><nav>hidden</aside></nav>Visible'
        '<nav/>Still visible<nav>hidden</nav>End',
      ),
      'VisibleStill visibleEnd',
    );
  });

  test('nested lists keep their indentation', () {
    expect(
      htmlToMarkdown('<ul><li>a<ul><li>b</li></ul></li></ul>'),
      '- a\n  - b',
    );
  });

  const fixtureMarkdown = {
    'news':
        '# Morning Report\n\n'
        'A short report with [a source](https://example.org/source) & context.'
        '\n\n## Key points\n\n- First point\n- Second point\n\n'
        '[IMAGE: Weather map]',
    'reference':
        '# API Reference\n\nCall extract() for a result.\n\n'
        '```\nfinal value = 42;\nprint(value);\n```\n\n'
        '| Name | Use |\n| --- | --- |\n| url | Public page |',
    'forum':
        '# Community thread\n\n## Top answer\n\n'
        'Try [this guide](https://example.org/guide).\n\n'
        '- Read it\n- Test it\n\nResult: 2 < 3 and 5 > 4.',
    'legacy_script_comment':
        '# Prognoza za Jadran za nautičare\n\n'
        'Izvješće Službe Pomorskog meteorološkog centra Split DHMZ-a '
        'dana 30.09.2026. u 06 sati\n\n## Upozorenje\n\n'
        'U noći pod Velebitom mjestimice udari bure 35-40 čvorova.\n\n'
        'More 2-3, vidljivost oko 20 km.',
    'js_shell': '',
  };
  for (final fixture in fixtureMarkdown.entries) {
    test('preserves exact markdown for ${fixture.key} fixture', () async {
      final html = await File(
        'test/fixtures/web_extract/${fixture.key}.html',
      ).readAsString();
      expect(
        htmlToMarkdown(html, baseUri: Uri.parse('https://example.org/page')),
        fixture.value,
      );
    });
  }

  test('keeps forgiving handling of comments, declarations and lone <', () {
    const cases = {
      'A<!-- > <nav>hidden</nav> -->B': 'AB',
      'A<!-- open <p>After</p>': 'AAfter',
      'A<!doctype html>B<>C<': 'AB>C',
      'A<word<other>B': 'AB',
      'A<!--<!--': 'A!--!--',
    };
    for (final entry in cases.entries) {
      expect(htmlToMarkdown(entry.key), entry.value, reason: entry.key);
    }
  });

  for (final tag in ['script', 'style']) {
    test('$tag raw text ends only at its full end tag and delimiter', () {
      expect(
        htmlToMarkdown(
          '<p>Before</p><$tag><!-- <nav>hidden</nav>'
          '</${tag}ure><p>hidden</p></${tag.toUpperCase()} foo>'
          '<p>After</p>',
        ),
        'Before\n\nAfter',
      );
    });
  }

  test('custom elements with dashes do not hide the rest of the page', () {
    final text = htmlToMarkdown(
      '<p>Before</p><script-loader src="x"></script-loader><p>After</p>',
    );
    expect(text, contains('Before'));
    expect(text, contains('After'));
  });

  test('a closing script tag with attributes still ends the script', () {
    final text = htmlToMarkdown(
      '<p>Before</p><script>var a = 1;</script foo><p>After</p>',
    );
    expect(text, contains('After'));
    expect(text, isNot(contains('var a')));
  });

  for (final name in ['news', 'reference', 'forum']) {
    test('extracts $name fixture into readable markdown', () async {
      final html = await File(
        'test/fixtures/web_extract/$name.html',
      ).readAsString();
      final markdown = htmlToMarkdown(
        html,
        baseUri: Uri.parse('https://example.org/$name'),
      );
      expect(markdown, contains('# '));
      expect(markdown, isNot(contains('should vanish')));
      expect(markdown, isNot(contains('Copyright text')));
      if (name == 'news') {
        expect(markdown, contains('[a source](https://example.org/source)'));
        expect(markdown, contains('[IMAGE: Weather map]'));
      }
      if (name == 'reference') {
        expect(markdown, contains('| url | Public page |'));
        expect(markdown, contains('```'));
      }
      if (name == 'forum') {
        expect(markdown, contains('2 < 3'));
      }
    });
  }

  // Regression (p30 report #2): meteo.hr's DHMZ forecast pages opened a
  // legacy `<!--` inside a <script> without closing it. The tokenizer read the
  // script body as markup, the `<!...>` token swallowed `</script>`, and the
  // hidden-tag stack never emptied, so every page returned no text at all.
  test('script and style bodies are raw text, never markup', () async {
    final html = await File(
      'test/fixtures/web_extract/legacy_script_comment.html',
    ).readAsString();
    final markdown = htmlToMarkdown(
      html,
      baseUri: Uri.parse('https://meteo.hr/prognoze.php'),
    );
    expect(markdown, contains('# Prognoza za Jadran za nautičare'));
    expect(markdown, contains('dana 30.09.2026. u 06 sati'));
    expect(markdown, contains('udari bure 35-40 čvorova'));
    // After an unclosed <nav> inside <aside>, </aside> closes both.
    expect(markdown, contains('More 2-3, vidljivost oko 20 km.'));
    expect(markdown, isNot(contains('scrollFunction')));
    expect(markdown, isNot(contains('OpenPopup')));
    expect(markdown, isNot(contains('fill-opacity')));
    expect(markdown, isNot(contains('Naslovnica')));
    expect(markdown, isNot(contains('Widget')));
    expect(markdown, isNot(contains('Copyright text')));
  });

  // meteo.hr's home page carries `href=" https://..."`; resolving that raw
  // value threw a FormatException and failed the whole page.
  test('padded or malformed hrefs never fail the page', () {
    final markdown = htmlToMarkdown(
      '<p><a href=" https://example.org/a ">Padded</a> '
      '<a href="http://[broken">Broken</a> <a href="/b">Relative</a></p>',
      baseUri: Uri.parse('https://example.org/page'),
    );
    expect(markdown, contains('[Padded](https://example.org/a)'));
    expect(markdown, contains('[Broken]'));
    expect(markdown, isNot(contains('[broken')));
    expect(markdown, contains('[Relative](https://example.org/b)'));
  });

  test('an unterminated script hides only the rest of the document', () {
    final markdown = htmlToMarkdown(
      '<p>Before</p><script>var x = "<p>inside</p>";',
    );
    expect(markdown, 'Before');
  });

  test('a script-built page is flagged instead of returned as empty', () async {
    final shell = await File(
      'test/fixtures/web_extract/js_shell.html',
    ).readAsString();
    final page = (await WebExtractor(
      transport: _BodyTransport('text/html; charset=utf-8', shell),
    ).extract(['https://example.org/app'])).single;
    expect(page.status, WebExtractStatus.empty);
    expect(page.error, contains('JavaScript'));
    expect(page.error, contains('browser tool'));
  });

  test('a short but real page is not flagged', () async {
    final page = (await WebExtractor(
      transport: _BodyTransport('text/html', '<h1>Hello</h1><p>Short.</p>'),
    ).extract(['https://example.org/short'])).single;
    expect(page.status, WebExtractStatus.ok);
    expect(page.content, '# Hello\n\nShort.');
  });

  test('an empty text body is flagged', () async {
    final page = (await WebExtractor(
      transport: _BodyTransport('text/plain', '  \n'),
    ).extract(['https://example.org/blank'])).single;
    expect(page.status, WebExtractStatus.empty);
  });

  // Keyless JSON APIs (Open-Meteo forecast/marine/geocoding) answer weather
  // questions with dated data; refusing application/json pushed the model to
  // the browser or to stale search snippets.
  test('a JSON API response is returned as text', () async {
    const json =
        '{"timezone":"Europe/Zagreb","hourly":{"time":["2026-10-01T06:00"],'
        '"wind_gusts_10m":[38.0]}}';
    for (final type in [
      'application/json; charset=utf-8',
      'application/geo+json',
    ]) {
      final page =
          (await WebExtractor(transport: _BodyTransport(type, json)).extract([
            'https://api.open-meteo.com/v1/forecast?latitude=44.6',
          ])).single;
      expect(page.status, WebExtractStatus.ok, reason: type);
      expect(page.content, json, reason: type);
    }
  });

  test('other binary types stay unsupported', () async {
    final page = (await WebExtractor(
      transport: _BodyTransport('application/octet-stream', 'abc'),
    ).extract(['https://example.org/blob'])).single;
    expect(page.status, WebExtractStatus.error);
    expect(page.error, contains('Unsupported page type'));
  });

  test(
    'whole page stays whole; long page keeps head and tail with spill path',
    () async {
      const short = 'short page';
      expect(headTailWindow(short, 2000), short);
      final body = '${'head\n' * 800}MIDDLE\n${'tail\n' * 800}';
      final window = headTailWindow(body, 2000, path: 'cache/web/page.md');
      expect(window, contains('head\n'));
      expect(window, contains('tail\n'));
      expect(window, isNot(contains('MIDDLE')));
      expect(window, contains('read_file path="cache/web/page.md"'));
      expect(
        headTailWindow(body, 2000),
        contains('Full text could not be stored'),
      );
    },
  );

  test(
    'fetches five pages, reports PDF, and preserves per-page errors',
    () async {
      final transport = _FakeTransport();
      final saved = <String>[];
      final extractor = WebExtractor(
        transport: transport,
        spillWriter: (name, content, checkCurrent) async {
          checkCurrent();
          saved.add(content);
          return 'cache/web/$name';
        },
      );
      final results = await extractor.extract([
        'https://example.org/ok',
        'https://example.org/pdf',
        'file:///etc/passwd',
      ]);
      expect(results[0].status, WebExtractStatus.ok);
      expect(results[0].content, contains('# Hello'));
      expect(results[1].status, WebExtractStatus.pdf);
      expect(results[2].status, WebExtractStatus.error);
      expect(results[2].error, contains('HTTP(S)'));
      expect(transport.requests, hasLength(2));
      expect(saved, isEmpty);
      await expectLater(
        extractor.extract(List.filled(6, 'https://example.org/ok')),
        throwsArgumentError,
      );
    },
  );

  test(
    'Stop joins an admitted spill writer before returning cancellation',
    () async {
      final entered = Completer<void>(),
          release = Completer<void>(),
          cancelled = Completer<void>();
      var writes = 0, returned = false;
      final extractor = WebExtractor(
        transport: _FakeTransport(),
        spillWriter: (name, content, guard) async {
          entered.complete();
          await release.future;
          guard();
          writes++;
          return 'cache/web/$name';
        },
      );
      final running = extractor.extract([
        'https://example.org/long',
      ], cancellationSignal: cancelled.future);
      final observed = running.then((value) {
        returned = true;
        return value;
      });
      await entered.future;
      cancelled.complete();
      await Future<void>.delayed(Duration.zero);
      expect(returned, false);
      release.complete();
      expect((await observed).single.status, WebExtractStatus.cancelled);
      expect(writes, 0);
    },
  );

  test('pinned transport rejects a DNS answer pointing at loopback', () async {
    final extractor = WebExtractor(
      transport: PublicUrlFetchTransport(
        lookup: (_) async => [InternetAddress.loopbackIPv4],
      ),
    );
    final page = (await extractor.extract([
      'https://example.org/private',
    ])).single;
    expect(page.status, WebExtractStatus.error);
    expect(page.failureCode, 'host_unresolved_or_blocked');
    expect(page.error, contains('safe public address'));
  });

  test('a long page spills full text and shows a paging hint', () async {
    final saved = <String>[];
    final extractor = WebExtractor(
      transport: _FakeTransport(),
      spillWriter: (name, content, checkCurrent) async {
        checkCurrent();
        saved.add(content);
        return 'cache/web/$name';
      },
    );
    final result = (await extractor.extract([
      'https://example.org/long',
    ])).single;
    expect(result.truncated, true);
    expect(saved.single.length, greaterThan(15000));
    expect(result.content, contains('read_file path="cache/web/'));
  });

  test(
    'a redirect to a private host is rejected before a second fetch',
    () async {
      final transport = _FakeTransport();
      final result = (await WebExtractor(
        transport: transport,
      ).extract(['https://example.org/redirect'])).single;
      expect(result.status, WebExtractStatus.error);
      expect(transport.requests, hasLength(1));
    },
  );

  test('timeout is a retryable read outcome', () async {
    final result = (await WebExtractor(
      transport: _FakeTransport(),
    ).extract(['https://example.org/timeout'])).single;
    expect(result.status, WebExtractStatus.timedOut);
    expect(result.outcomeUnknown, false);
    expect(result.error, contains('Retry'));
  });

  test(
    'network failure gives recovery guidance without a browser detour',
    () async {
      final result = (await WebExtractor(
        transport: _FakeTransport(),
      ).extract(['https://example.org/offline'])).single;
      expect(result.status, WebExtractStatus.error);
      expect(result.error, contains('Network connection failed'));
      expect(result.error, contains('Retry'));
      expect(result.error, isNot(contains('browser')));
      expect(result.error, isNot(contains('private fixture detail')));
    },
  );

  test(
    'credential URL refuses the whole batch before network access',
    () async {
      final transport = _FakeTransport();
      // Assembled at runtime so the repository secret scanner does not read
      // this obviously fake value as a leaked credential.
      final fakeKey = ['sk', 'abcdefgh12345678'].join('-');
      final pages = await WebExtractor(transport: transport).extract([
        'https://example.org/ok',
        'https://example.org/private?api_key=$fakeKey',
      ]);
      expect(pages, hasLength(2));
      expect(
        pages.every((page) => page.status == WebExtractStatus.error),
        true,
      );
      expect(transport.requests, isEmpty);
      expect(
        pages.every((page) => page.failureCode == 'url_contains_secret'),
        true,
      );
    },
  );
}

Future<void> _expectFast(
  String body, {
  required String label,
  String? contentType,
  Duration bound = const Duration(seconds: 10),
}) async {
  final port = ReceivePort();
  final worker = await Isolate.spawn(_measureConversion, (
    port.sendPort,
    body,
    contentType,
  ));
  try {
    final elapsed = await port.first.timeout(
      bound,
      onTimeout: () => bound.inMicroseconds,
    );
    // Keep timings visible when this regression is checked on another box.
    // ignore: avoid_print
    print('512 KiB $label: $elapsed us');
    expect(elapsed, lessThan(bound.inMicroseconds), reason: '512 KiB: $label');
  } finally {
    // A stalled converter must not keep burning CPU after a failed test.
    worker.kill(priority: Isolate.immediate);
    port.close();
  }
}

Future<void> _measureConversion((SendPort, String, String?) request) async {
  final watch = Stopwatch()..start();
  if (request.$3 == null) {
    htmlToMarkdown(request.$2);
  } else {
    await WebExtractor(
      transport: _BodyTransport(request.$3!, request.$2),
    ).extract(['https://example.org/timing']);
  }
  request.$1.send(watch.elapsedMicroseconds);
}

// A small differential check keeps the proven scanners pinned to the old
// output rules. These regexes only see tiny inputs, never hostile pages.
String _regexImages(String value) => value
    .replaceAllMapped(
      RegExp(r'!\[([^\]]*)\]\(\s*data:image/[^)]*\)', caseSensitive: false),
      (match) => match[1]!.isEmpty ? '[IMAGE]' : '[IMAGE: ${match[1]}]',
    )
    .replaceAll(RegExp(r'data:image/[^\s)]+', caseSensitive: false), '[IMAGE]');

class _FakeTransport extends PublicUrlFetchTransport {
  final requests = <Uri>[];

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requests.add(uri);
    if (uri.path == '/timeout') throw TimeoutException('fixture timeout');
    if (uri.path == '/offline') {
      throw const SocketException('private fixture detail');
    }
    final pdf = uri.path == '/pdf';
    final redirect = uri.path == '/redirect';
    final body = uri.path == '/long'
        ? List.filled(2000, 'A long article paragraph.').join('\n')
        : '<h1>Hello</h1>';
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: redirect ? 302 : 200,
      body: Stream.value(utf8.encode(pdf ? '%PDF-1.7' : body)),
      headerReader: (name) {
        if (name.toLowerCase() == 'location' && redirect) {
          return 'http://127.0.0.1/private';
        }
        if (name.toLowerCase() == 'content-type') {
          return pdf ? 'application/pdf' : 'text/html';
        }
        return null;
      },
      close: () {},
    );
  }
}

class _BodyTransport extends PublicUrlFetchTransport {
  _BodyTransport(this.contentType, this.body);

  final String contentType;
  final String body;

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => PublicUrlFetchResponse(
    uri: uri,
    statusCode: 200,
    body: Stream.value(utf8.encode(body)),
    headerReader: (name) =>
        name.toLowerCase() == 'content-type' ? contentType : null,
    close: () {},
  );
}

class _ChainTransport extends PublicUrlFetchTransport {
  _ChainTransport({this.crossHost = false});
  final bool crossHost;
  final requests = <Uri>[];
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requests.add(uri);
    final location = uri.path == '/start'
        ? '/middle'
        : uri.path == '/middle'
        ? (crossHost ? 'https://other.example/end?day=2' : '/end?day=2')
        : null;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: location == null ? 200 : 302,
      body: Stream.value(utf8.encode('Read this.')),
      headerReader: (name) => name == HttpHeaders.locationHeader
          ? location
          : name == HttpHeaders.contentTypeHeader
          ? 'text/plain'
          : null,
      close: () {},
    );
  }
}

class _EncodedTransport extends PublicUrlFetchTransport {
  _EncodedTransport(
    this.bytes,
    this.encoding,
    this.mime, {
    this.decompressed = false,
    this.chunked = true,
  });
  final List<int> bytes;
  final String encoding, mime;
  final bool decompressed, chunked;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => PublicUrlFetchResponse(
    uri: uri,
    statusCode: 200,
    // Exercise decoding across real chunk boundaries.
    body: chunked
        ? Stream.fromIterable([
            bytes.sublist(0, bytes.length ~/ 2),
            bytes.sublist(bytes.length ~/ 2),
          ])
        : Stream.value(bytes),
    isBodyDecompressed: decompressed,
    headerReader: (name) => name == HttpHeaders.contentTypeHeader
        ? mime
        : name == HttpHeaders.contentEncodingHeader
        ? encoding
        : null,
    close: () {},
  );
}

class _BoundedTextTransport extends PublicUrlFetchTransport {
  _BoundedTextTransport(this.mime, this.bytes, {this.advertised});
  final String mime;
  final List<int> bytes;
  final int? advertised;
  int chunksRead = 0;
  bool closed = false;

  Stream<List<int>> _body() async* {
    chunksRead++;
    yield bytes;
    chunksRead++;
    yield List.filled(1024, 67);
  }

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => PublicUrlFetchResponse(
    uri: uri,
    statusCode: 200,
    body: _body(),
    headerReader: (name) => name == HttpHeaders.contentTypeHeader
        ? mime
        : name == HttpHeaders.contentLengthHeader
        ? advertised?.toString()
        : null,
    close: () {
      closed = true;
    },
  );
}
