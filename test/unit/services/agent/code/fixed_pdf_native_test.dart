// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/fixed_pdf_parser.dart';
import 'package:unboundchat/services/agent/code/playwright_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/code_sandbox_process_owner.dart';

/// Pads a genuine unused stream and rebuilds every xref; no trailing junk.
Uint8List pdf({
  int size = 0,
  String text = 'Original PDF',
  bool compressed = false,
  int pages = 1,
  int repeats = 1,
  String catalogAction = '',
  bool unicode = false,
}) {
  // Every repeated glyph belongs inside the page's actual text viewBox.
  // PDF.js deliberately omits off-page glyphs; that is not transport loss.
  final repeated = repeats > 1;
  final fontSize = repeated ? 1 : 12;
  final lineStep = repeated ? 2 : 15;
  final width = repeated && text.length * 2 + 20 > 200
      ? text.length * 2 + 20
      : 200;
  final height = repeated && repeats * 2 + 20 > 100 ? repeats * 2 + 20 : 100;
  if (width > 14400 || height > 14400) {
    throw ArgumentError('Fixture page exceeds ordinary PDF point bounds.');
  }
  var padding = size > 0 ? size - 2048 : 0;
  while (true) {
    final phrases = List.filled(
      repeats,
      unicode
          ? '<000100020003> Tj 0 -$lineStep Td '
          : '($text) Tj 0 -$lineStep Td ',
    ).join();
    final content = latin1.encode(
      'BT /F1 $fontSize Tf 10 ${height - 10} Td ${phrases}ET',
    );
    final stream = compressed
        ? Uint8List.fromList(zlib.encode(content))
        : content;
    const firstPage = 3;
    final font = firstPage + pages;
    final contents = font + 1;
    final objects = <String>[
      '<< /Type /Catalog /Pages 2 0 R $catalogAction >>',
      '<< /Type /Pages /Kids [${List.generate(pages, (i) => '${firstPage + i} 0 R').join(' ')}] /Count $pages >>',
      for (var page = 0; page < pages; page++)
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 $width $height] /Resources << /Font << /F1 $font 0 R >> >> /Contents $contents 0 R >>',
      unicode
          ? '<< /Type /Font /Subtype /Type0 /BaseFont /UnboundFixture /Encoding /Identity-H /DescendantFonts [${contents + 2} 0 R] /ToUnicode ${contents + 3} 0 R >>'
          : '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
      '<< /Length ${stream.length} ${compressed ? '/Filter /FlateDecode' : ''} >>\nstream\n${latin1.decode(stream)}\nendstream',
      '<< /Length $padding >>\nstream\n${'x' * padding}\nendstream',
      if (unicode) ...[
        '<< /Type /Font /Subtype /CIDFontType2 /BaseFont /UnboundFixture /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor ${contents + 4} 0 R /DW 1000 /CIDToGIDMap /Identity >>',
        _unicodeMap(),
        '<< /Type /FontDescriptor /FontName /UnboundFixture /Flags 4 /FontBBox [0 0 1000 1000] /Ascent 800 /Descent -200 /CapHeight 700 /ItalicAngle 0 /StemV 80 >>',
      ],
    ];
    final body = StringBuffer('%PDF-1.4\n');
    final offsets = <int>[];
    var length = body.length;
    for (var i = 0; i < objects.length; i++) {
      offsets.add(length);
      final object = '${i + 1} 0 obj\n${objects[i]}\nendobj\n';
      body.write(object);
      length += object.length;
    }
    final xref = length;
    body.write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
    for (final offset in offsets) {
      body.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
    }
    body.write(
      'trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n',
    );
    final bytes = Uint8List.fromList(latin1.encode(body.toString()));
    if (size == 0 || bytes.length == size) return bytes;
    padding += size - bytes.length;
    if (padding < 0) throw ArgumentError('PDF target size too small.');
  }
}

String _unicodeMap() {
  const content =
      '/CIDInit /ProcSet findresource begin 12 dict begin begincmap '
      '/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def '
      '/CMapName /UnboundFixtureUnicode def /CMapType 2 def '
      '1 begincodespacerange <0000> <FFFF> endcodespacerange '
      '3 beginbfchar <0001> <4E2D> <0002> <D83DDE00> <0003> <0627> endbfchar '
      'endcmap CMapName currentdict /CMap defineresource pop end end';
  return '<< /Length ${content.length} >>\nstream\n$content\nendstream';
}

Future<void> captureOwner(CodeSandboxProcessOwner owner) async {
  final root = Platform.environment['UNBOUND_TEST_CODE_OWNER_CAPTURE_DIR'];
  if (root == null) return;
  final receipt = owner.receipt!;
  final cgroup = receipt['cgroup'] as String;
  final caps = {
    for (final name in ['memory.max', 'memory.swap.max', 'pids.max'])
      name: (await File('$cgroup/$name').readAsString()).trim(),
  };
  expect(caps, {
    'memory.max': '2147483648',
    'memory.swap.max': '0',
    'pids.max': '128',
  });
  final marker = File('$root/${owner.nonce}-ready.json');
  final temporary = File('${marker.path}.writing');
  await temporary.writeAsString(
    jsonEncode({
      'proof': 'code-owner-ready',
      'receipt': receipt,
      'actualCaps': caps,
      'births': receipt['liveBirths'],
    }),
  );
  await temporary.rename(marker.path);
  final ack = File('$root/${owner.nonce}-ack.json');
  final limit = Stopwatch()..start();
  while (!await ack.exists()) {
    if (limit.elapsed > const Duration(seconds: 15)) {
      throw StateError('Native capture ACK absent.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  final text = await ack.readAsString();
  expect(text.length, lessThanOrEqualTo(8192));
  final accepted = jsonDecode(text) as Map;
  expect(accepted['unit'], receipt['unit']);
  expect(accepted['invocation'], receipt['invocation']);
  expect(accepted['dev'], receipt['dev']);
  expect(accepted['ino'], receipt['ino']);
  expect(accepted['actualCaps'], caps);
  expect(accepted['originalGuardianFdPinned'], true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  final chromium = Platform.environment['UNBOUND_TEST_CHROMIUM'];
  final available = node != null && chromium != null;
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', (message) async {
          final path = utf8.decode(
            message!.buffer.asUint8List(
              message.offsetInBytes,
              message.lengthInBytes,
            ),
          );
          return ByteData.sublistView(await File(path).readAsBytes());
        });
  });
  PlaywrightCodeSandbox backend({Duration workBudget = fixedPdfWorkBudget}) =>
      PlaywrightCodeSandbox(
        paths: PlaywrightCodePaths(
          node: node!,
          helper: '${Directory.current.path}/linux/browser/sandbox.mjs',
          chromium: chromium!,
        ),
        onOwnerReady: captureOwner,
        pdfWorkBudget: workBudget,
      );
  test('native PDF production work budget remains fixed', () {
    expect(PlaywrightCodeSandbox().pdfWorkBudget, fixedPdfWorkBudget);
  });
  test(
    'injected short PDF budget still returns timeout without partial text',
    () async {
      final result = await backend(
        workBudget: Duration.zero,
      ).readPdfText(FixedPdfRequest(bytes: pdf()));
      expect(result.category, FixedPdfCategory.timeout);
      expect(result.text, isEmpty);
      expect(result.pages, 0);
    },
    skip: !available,
  );
  test(
    'actual compressed multi-page original response has joined text layer',
    () async {
      final result = await backend().readPdfText(
        FixedPdfRequest(bytes: pdf(compressed: true, pages: 2)),
      );
      expect(result.category, FixedPdfCategory.complete);
      expect(result.pages, 2);
      expect(RegExp('Original PDF').allMatches(result.text).length, 2);
      expect(result.text, contains('\n'));
    },
    skip: !available,
  );
  test(
    'actual bundled mapping preserves CJK astral and Arabic text without fonts from network',
    () async {
      final result = await backend().readPdfText(
        FixedPdfRequest(bytes: pdf(unicode: true)),
      );
      expect(result.category, FixedPdfCategory.complete);
      expect(result.text, contains('中'));
      expect(result.text, contains('😀'));
      expect(result.text, contains('ا'));
    },
    skip: !available,
  );
  for (final size in [
    codeMaxInputBytes,
    codeMaxInputBytes + 1,
    fixedPdfInputBytes,
  ]) {
    test(
      'actual valid original PDF $size bytes keeps independent fixed budget',
      () async {
        final bytes = pdf(size: size);
        expect(bytes.length, size);
        final result = await backend().readPdfText(
          FixedPdfRequest(bytes: bytes),
        );
        expect(result.category, FixedPdfCategory.complete);
        expect(result.text, contains('Original PDF'));
        if (size > codeMaxInputBytes) {
          expect(
            () => CodeRunRequest(
              code: 'return 1',
              inputs: [
                CodeInputFile(
                  name: 'original.pdf',
                  mimeType: 'application/pdf',
                  data: bytes,
                ),
              ],
            ),
            throwsArgumentError,
          );
        }
      },
      skip: !available,
    );
  }
  test('actual valid25MiB+1 source refuses before any owner launch', () {
    final bytes = pdf(size: fixedPdfInputBytes + 1);
    expect(() => FixedPdfRequest(bytes: bytes), throwsArgumentError);
  });
  test(
    'actual text beyond50k console limit uses backpressured fixed frames',
    () async {
      final result = await backend().readPdfText(
        FixedPdfRequest(
          bytes: pdf(
            text: 'Original text repeated without public stdout',
            repeats: 2000,
            compressed: true,
          ),
        ),
      );
      expect(result.category, FixedPdfCategory.complete);
      expect(result.text.length, greaterThan(50000));
      expect(result.text, isNot(contains('[truncated]')));
    },
    skip: !available,
  );
  test(
    'actual extracted text can exceed10MiB output-file cap without mega frames',
    () async {
      // Use the product budget so per-item native round trips cannot hide
      // behind a larger test-only deadline.
      final result = await backend().readPdfText(
        FixedPdfRequest(
          bytes: pdf(text: 'a' * 2048, repeats: 5500, compressed: true),
        ),
      );
      expect(result.category, FixedPdfCategory.complete);
      expect(result.text.length, greaterThan(codeMaxOutputBytes));
      expect(result.text, isNot(contains('[truncated]')));
    },
    skip: !available,
    timeout: const Timeout(Duration(minutes: 6)),
  );
  test(
    'embedded PDF action never gains network or public tool authority',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var requests = 0;
      final pending = <Future<void>>{};
      final listener = server.listen((request) {
        requests++;
        final close = request.response.close();
        pending.add(close);
      });
      try {
        final url = 'http://127.0.0.1:${server.port}/blocked';
        final result = await backend().readPdfText(
          FixedPdfRequest(
            bytes: pdf(
              catalogAction:
                  '/OpenAction << /S /JavaScript /JS <${latin1.encode('fetch("$url"); ub.readBytes("secret");').map((value) => value.toRadixString(16).padLeft(2, '0')).join()}> >>',
            ),
          ),
        );
        expect(result.category, FixedPdfCategory.complete);
        expect(result.text, contains('Original PDF'));
        expect(requests, 0);
      } finally {
        await listener.cancel();
        await server.close(force: true);
        await Future.wait(pending);
      }
    },
    skip: !available,
  );
  test(
    'actual scanned multipage PDF returns explicit empty text layer',
    () async {
      final result = await backend().readPdfText(
        FixedPdfRequest(bytes: pdf(text: '', pages: 2)),
      );
      expect(result.category, FixedPdfCategory.empty);
      expect(result.pages, 2);
      expect(result.text, isEmpty);
    },
    skip: !available,
  );
  test(
    'actual malformed bytes return no partial text and join native retirement',
    () async {
      final result = await backend().readPdfText(
        FixedPdfRequest(bytes: Uint8List.fromList([1, 2, 3])),
      );
      expect(result.category, FixedPdfCategory.malformed);
      expect(result.text, isEmpty);
    },
    skip: !available,
  );
  test(
    'actual canceled native admission joins exact owner before result',
    () async {
      final cancel = Completer<void>();
      final sandbox = PlaywrightCodeSandbox(
        paths: PlaywrightCodePaths(
          node: node!,
          helper: '${Directory.current.path}/linux/browser/sandbox.mjs',
          chromium: chromium!,
        ),
        onOwnerReady: (owner) async {
          await captureOwner(owner);
          cancel.complete();
        },
      );
      final result = await sandbox.readPdfText(
        FixedPdfRequest(bytes: pdf(), cancellationSignal: cancel.future),
      );
      expect(result.category, FixedPdfCategory.canceled);
      expect(result.text, isEmpty);
    },
    skip: !available,
  );
}
