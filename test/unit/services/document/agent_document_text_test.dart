// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';
import '../../../helpers/service_failure_logs.dart';

Future<Uint8List> deck({
  int slides = 1,
  String title = 'Original title',
  String body = 'Original body',
}) async {
  final generated = await const AgentDocumentService().buildPptx(
    fileName: 'original',
    slides: [
      for (var i = 0; i < slides; i++)
        AgentDocumentSlideSpec(title: '$title $i', body: '$body $i'),
    ],
  );
  return generated.bytes;
}

Uint8List replacePart(Uint8List bytes, String name, String text) {
  final original = ZipDecoder().decodeBytes(bytes);
  final archive = Archive();
  for (final file in original.files) {
    archive.addFile(
      file.name == name ? ArchiveFile.bytes(name, utf8.encode(text)) : file,
    );
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

String partText(Uint8List bytes, String name) =>
    utf8.decode(ZipDecoder().decodeBytes(bytes).findFile(name)!.content);

void main() {
  test(
    'failed cancel signals are logged and retain worker ownership',
    () async {
      final failureLogs = captureServiceFailureLogs();
      final admitted = Completer<void>(), release = Completer<void>();
      final cancelled = Completer<void>();
      final worker = AgentDocumentService(
        officeWorkRunner: <R>(R Function() work) async {
          admitted.complete();
          await release.future;
          return work();
        },
      );
      final pending = worker.readOfficeText(
        bytes: await deck(),
        format: AgentDocumentFormat.pptx,
        cancellationSignal: cancelled.future,
      );
      await admitted.future;
      cancelled.completeError(StateError('private-failure-content'));
      await Future<void>.delayed(Duration.zero);
      release.complete();
      expect((await pending).category, AgentOfficeTextCategory.canceled);
      expectServiceFailureLog(
        failureLogs,
        event: 'agent.document_worker.degraded',
        source: 'agent_document_text',
      );
    },
  );

  const service = AgentDocumentService();

  test(
    'ordinary native Office result joins actual exit before returning',
    () async {
      var exits = 0;
      final worker = AgentDocumentService(onOfficeWorkerExited: () => exits++);
      final original = await service.buildXlsx(
        fileName: 'original',
        rows: const [
          ['Name'],
          ['Original'],
        ],
      );
      final result = await worker.readWorkbookTables(
        bytes: original.bytes,
        fileName: original.fileName,
      );
      expect(result.supported, isTrue);
      expect(result.sheets.single.rows.single, ['Original']);
      expect(
        exits,
        1,
        reason: 'The result cannot close the port before actual onExit.',
      );
    },
  );

  test(
    'full native PPTX text preserves all80 slides beyond120 outline sections',
    () async {
      final original = await deck(slides: 80);
      final outline = await service.outline(
        bytes: original,
        fileName: 'original.pptx',
      );
      expect(outline.sections, hasLength(120));
      var exits = 0;
      final result = await AgentDocumentService(
        onOfficeWorkerExited: () => exits++,
      ).readOfficeText(bytes: original, format: AgentDocumentFormat.pptx);
      expect(result.category, AgentOfficeTextCategory.complete);
      expect(
        result.text,
        startsWith('Slide 1\nOriginal title 0\nOriginal body 0\n'),
      );
      expect(
        result.text,
        endsWith('Slide 80\nOriginal title 79\nOriginal body 79\n'),
      );
      expect(
        RegExp(r'^Slide \d+$', multiLine: true).allMatches(result.text),
        hasLength(80),
      );
      expect(exits, 1);
    },
  );

  test(
    'restored actual bytes preserve presentation relationship order',
    () async {
      final original = await deck(slides: 2);
      final presentation = partText(original, 'ppt/presentation.xml');
      final reordered = replacePart(
        original,
        'ppt/presentation.xml',
        presentation
            .replaceAll('r:id="rId1"', 'r:id="TEMP"')
            .replaceAll('r:id="rId2"', 'r:id="rId1"')
            .replaceAll('r:id="TEMP"', 'r:id="rId2"'),
      );
      final result = await service.readOfficeText(
        bytes: reordered,
        format: AgentDocumentFormat.pptx,
      );
      expect(result.category, AgentOfficeTextCategory.complete);
      expect(
        result.text,
        startsWith('Slide 1\nOriginal title 1\nOriginal body 1\n'),
      );
      expect(
        result.text,
        endsWith('Slide 2\nOriginal title 0\nOriginal body 0\n'),
      );
    },
  );

  test(
    'actual UTF8 CJK astral Arabic newlines retain original text meaning',
    () async {
      final result = await service.readOfficeText(
        bytes: await deck(title: '中😀ا', body: 'first\nsecond'),
        format: AgentDocumentFormat.pptx,
      );
      expect(result.category, AgentOfficeTextCategory.complete);
      expect(result.text, 'Slide 1\n中😀ا 0\nfirst\nsecond 0\n');
      expect(utf8.encode(result.text).length, greaterThan(result.text.length));
    },
  );

  for (final format in AgentDocumentFormat.values.where(
    (value) => value != AgentDocumentFormat.pptx,
  )) {
    test(
      'explicit format ${format.name} never infers cache or alternate parser authority',
      () async {
        var runs = 0;
        final worker = AgentDocumentService(
          officeWorkRunner: <R>(R Function() work) async {
            runs++;
            return work();
          },
        );
        final result = await worker.readOfficeText(
          bytes: await deck(),
          format: format,
        );
        expect(result.category, AgentOfficeTextCategory.unsupported);
        expect(result.text, isEmpty);
        expect(runs, 0);
      },
    );
  }

  test('25MiB+1 refuses before original worker admission', () async {
    var runs = 0;
    final worker = AgentDocumentService(
      officeWorkRunner: <R>(R Function() work) async {
        runs++;
        return work();
      },
    );
    final result = await worker.readOfficeText(
      bytes: Uint8List(agentOfficeTextInputBytes + 1),
      format: AgentDocumentFormat.pptx,
    );
    expect(result.category, AgentOfficeTextCategory.tooLarge);
    expect(result.text, isEmpty);
    expect(runs, 0);
  });

  test(
    'exact25MiB is accepted for parse and remains malformed without content',
    () async {
      var runs = 0;
      final worker = AgentDocumentService(
        officeWorkRunner: <R>(R Function() work) async {
          runs++;
          return work();
        },
      );
      final result = await worker.readOfficeText(
        bytes: Uint8List(agentOfficeTextInputBytes),
        format: AgentDocumentFormat.pptx,
      );
      expect(result.category, AgentOfficeTextCategory.malformed);
      expect(result.text, isEmpty);
      expect(runs, 1);
    },
  );

  for (final entry in <String, Uint8List>{
    'empty': Uint8List(0),
    'notZIP': Uint8List.fromList([1, 2, 3]),
  }.entries) {
    test(
      'actual ${entry.key} never becomes empty-success or preview',
      () async {
        var exits = 0;
        final result = await AgentDocumentService(
          onOfficeWorkerExited: () => exits++,
        ).readOfficeText(bytes: entry.value, format: AgentDocumentFormat.pptx);
        expect(result.category, AgentOfficeTextCategory.malformed);
        expect(result.text, isEmpty);
        expect(exits, 1);
      },
    );
  }

  test('malformed slide XML joins native exit without partial text', () async {
    final original = await deck(slides: 2);
    final corrupt = replacePart(original, 'ppt/slides/slide2.xml', '<broken>');
    var exits = 0;
    final result = await AgentDocumentService(
      onOfficeWorkerExited: () => exits++,
    ).readOfficeText(bytes: corrupt, format: AgentDocumentFormat.pptx);
    expect(result.category, AgentOfficeTextCategory.malformed);
    expect(result.text, isEmpty);
    expect(exits, 1);
  });

  test('foreign presentation relationship cannot add fallback text', () async {
    final original = await deck();
    final relationships = partText(original, 'ppt/_rels/presentation.xml.rels');
    final corrupt = replacePart(
      original,
      'ppt/_rels/presentation.xml.rels',
      relationships.replaceAll('slides/slide1.xml', '../foreign.xml'),
    );
    final result = await service.readOfficeText(
      bytes: corrupt,
      format: AgentDocumentFormat.pptx,
    );
    expect(result.category, AgentOfficeTextCategory.malformed);
    expect(result.text, isEmpty);
  });

  test(
    'real compressed expansion beyond inherited budget refuses before decoding',
    () async {
      final original = await deck(body: 'expanded' * 2000);
      final result = await const AgentDocumentService(
        officeExpansionLimitBytes: 4096,
      ).readOfficeText(bytes: original, format: AgentDocumentFormat.pptx);
      expect(result.category, AgentOfficeTextCategory.tooLarge);
      expect(result.text, isEmpty);
    },
  );

  test(
    'captured immutable bytes cannot be changed while original work is held',
    () async {
      final admitted = Completer<void>();
      final release = Completer<void>();
      final original = await deck();
      final worker = AgentDocumentService(
        officeWorkRunner: <R>(R Function() work) async {
          admitted.complete();
          await release.future;
          return work();
        },
      );
      final pending = worker.readOfficeText(
        bytes: original,
        format: AgentDocumentFormat.pptx,
      );
      await admitted.future;
      original.fillRange(0, original.length, 0);
      release.complete();
      final result = await pending;
      expect(result.category, AgentOfficeTextCategory.complete);
      expect(result.text, contains('Original body'));
    },
  );

  test('denied initial owner never enters an Office worker', () async {
    var runs = 0;
    final worker = AgentDocumentService(
      officeWorkRunner: <R>(R Function() work) async {
        runs++;
        return work();
      },
    );
    final result = await worker.readOfficeText(
      bytes: await deck(),
      format: AgentDocumentFormat.pptx,
      checkCurrent: () => throw StateError('owner denied'),
    );
    expect(result.category, AgentOfficeTextCategory.canceled);
    expect(result.text, isEmpty);
    expect(runs, 0);
  });

  test(
    'foreign generation then return cannot publish original held work',
    () async {
      final admitted = Completer<void>();
      final release = Completer<void>();
      final denied = Completer<void>();
      var current = true;
      var completed = false;
      final worker = AgentDocumentService(
        officeWorkRunner: <R>(R Function() work) async {
          admitted.complete();
          await release.future;
          return work();
        },
      );
      final pending = worker
          .readOfficeText(
            bytes: await deck(),
            format: AgentDocumentFormat.pptx,
            checkCurrent: () {
              if (!current) {
                if (!denied.isCompleted) {
                  denied.complete();
                }
                throw StateError('foreign generation');
              }
            },
          )
          .then((value) {
            completed = true;
            return value;
          });
      await admitted.future;
      current = false;
      await denied.future;
      current = true;
      expect(
        completed,
        isFalse,
        reason: 'Logical cancellation cannot settle held actual work.',
      );
      release.complete();
      final result = await pending;
      expect(result.category, AgentOfficeTextCategory.canceled);
      expect(result.text, isEmpty);
    },
  );

  test(
    'cancellation retains held original work until it actually settles',
    () async {
      final admitted = Completer<void>();
      final release = Completer<void>();
      final cancel = Completer<void>();
      var completed = false;
      final worker = AgentDocumentService(
        officeWorkRunner: <R>(R Function() work) async {
          admitted.complete();
          await release.future;
          return work();
        },
      );
      final pending = worker
          .readOfficeText(
            bytes: await deck(),
            format: AgentDocumentFormat.pptx,
            cancellationSignal: cancel.future,
          )
          .then((value) {
            completed = true;
            return value;
          });
      await admitted.future;
      cancel.complete();
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      release.complete();
      final result = await pending;
      expect(result.category, AgentOfficeTextCategory.canceled);
      expect(result.text, isEmpty);
    },
  );

  test(
    'actual canceled worker exits before result and never finishes delayed work',
    () async {
      final probe = ReceivePort();
      final started = Completer<void>();
      final observed = <Object?>[];
      final listener = probe.listen((value) {
        observed.add(value);
        if (value == 'started') {
          started.complete();
        }
      });
      final cancel = Completer<void>();
      var exits = 0;
      final worker = AgentDocumentService(
        officeWorkerProbePort: probe.sendPort,
        officeWorkerTestDelay: const Duration(seconds: 3),
        onOfficeWorkerExited: () => exits++,
      );
      try {
        final pending = worker.readOfficeText(
          bytes: await deck(),
          format: AgentDocumentFormat.pptx,
          cancellationSignal: cancel.future,
        );
        await started.future;
        cancel.complete();
        final result = await pending;
        expect(result.category, AgentOfficeTextCategory.canceled);
        expect(result.text, isEmpty);
        expect(observed, ['started']);
        expect(exits, 1);
      } finally {
        await listener.cancel();
        probe.close();
      }
    },
  );

  for (final extra in [0, 1]) {
    test(
      'actual full UTF16 boundary extra$extra independently meters CJK UTF8',
      () async {
        final generated = await service.buildPptx(
          fileName: 'boundary',
          slides: [
            AgentDocumentSlideSpec(
              title: '',
              body: '中' * (agentOfficeTextUtf16Units - 9 + extra),
            ),
          ],
        );
        expect(generated.bytes.length, lessThan(agentOfficeTextInputBytes));
        final result = await service.readOfficeText(
          bytes: generated.bytes,
          format: AgentDocumentFormat.pptx,
        );
        expect(
          result.category,
          extra == 0
              ? AgentOfficeTextCategory.complete
              : AgentOfficeTextCategory.tooLarge,
        );
        if (extra == 0) {
          expect(result.text.length, agentOfficeTextUtf16Units);
          expect(
            utf8.encode(result.text).length,
            lessThanOrEqualTo(agentOfficeTextUtf8Bytes),
          );
          expect(result.text, startsWith('Slide 1\n中'));
        } else {
          expect(result.text, isEmpty);
        }
      },
    );
  }

  test('malformed UTF8 retains shipped replacement decoding meaning', () async {
    final original = await deck(body: 'UNIQUE_ORIGINAL_TOKEN');
    final archive = ZipDecoder().decodeBytes(original);
    final slide = archive.findFile('ppt/slides/slide1.xml')!;
    final text = utf8.decode(slide.content);
    final before = text.indexOf('UNIQUE_ORIGINAL_TOKEN');
    expect(before, greaterThan(0));
    final modified = Uint8List.fromList(utf8.encode(text));
    modified[before] = 0xff;
    final rewritten = Archive();
    for (final file in archive.files) {
      rewritten.addFile(
        file.name == slide.name ? ArchiveFile.bytes(file.name, modified) : file,
      );
    }
    final result = await service.readOfficeText(
      bytes: Uint8List.fromList(ZipEncoder().encode(rewritten)),
      format: AgentDocumentFormat.pptx,
    );
    expect(result.category, AgentOfficeTextCategory.complete);
    expect(result.text, contains('�NIQUE_ORIGINAL_TOKEN'));
  });

  test(
    'actual60second work deadline joins original native isolate exit',
    () async {
      final probe = ReceivePort();
      final started = Completer<void>();
      final observed = <Object?>[];
      final listener = probe.listen((value) {
        observed.add(value);
        if (value == 'started') {
          started.complete();
        }
      });
      var exits = 0;
      final worker = AgentDocumentService(
        officeWorkerProbePort: probe.sendPort,
        officeWorkerTestDelay: const Duration(seconds: 75),
        onOfficeWorkerExited: () => exits++,
      );
      try {
        final pending = worker.readOfficeText(
          bytes: await deck(),
          format: AgentDocumentFormat.pptx,
        );
        await started.future;
        final result = await pending;
        expect(result.category, AgentOfficeTextCategory.timeout);
        expect(result.text, isEmpty);
        expect(
          exits,
          1,
          reason: 'Deadline cannot return before actual native exit.',
        );
        expect(observed, ['started']);
      } finally {
        await listener.cancel();
        probe.close();
      }
    },
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'remote execution error is categorical and does not return text',
    () async {
      final worker = AgentDocumentService(
        officeWorkRunner: <R>(R Function() work) async =>
            throw StateError('private error must not escape'),
      );
      final result = await worker.readOfficeText(
        bytes: await deck(),
        format: AgentDocumentFormat.pptx,
      );
      expect(result.category, AgentOfficeTextCategory.unavailable);
      expect(result.text, isEmpty);
    },
  );

  test(
    'late cancel cannot invalidate completed original text or start another worker',
    () async {
      final cancel = Completer<void>();
      var exits = 0;
      final worker = AgentDocumentService(onOfficeWorkerExited: () => exits++);
      final result = await worker.readOfficeText(
        bytes: await deck(),
        format: AgentDocumentFormat.pptx,
        cancellationSignal: cancel.future,
      );
      expect(result.category, AgentOfficeTextCategory.complete);
      cancel.complete();
      await Future<void>.delayed(Duration.zero);
      expect(exits, 1);
      expect(result.text, contains('Original body'));
    },
  );
}
