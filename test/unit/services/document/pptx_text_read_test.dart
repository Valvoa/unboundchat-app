// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart'
    show AgentRunCancelledException;
import 'package:unboundchat/services/document/agent_document_service.dart';

void main() {
  const documents = AgentDocumentService();

  test(
    'complete slide text follows presentation order and retains long bodies',
    () async {
      final body = '${'Evidence '.padRight(500, 'x')}\nSecond paragraph';
      final generated = await documents.buildPptx(
        fileName: 'proof.pptx',
        slides: [
          AgentDocumentSlideSpec(title: 'First', body: body),
          const AgentDocumentSlideSpec(title: 'Second', body: 'Measured 42'),
        ],
      );
      final text = await documents.readPresentationText(
        bytes: generated.bytes,
        fileName: generated.fileName,
      );
      expect(text, 'Slide 1\nFirst\n$body\nSlide 2\nSecond\nMeasured 42\n');
    },
  );

  test(
    'malformed presentation fails instead of returning empty text',
    () async {
      await expectLater(
        documents.readPresentationText(bytes: [0, 1, 2], fileName: 'bad.pptx'),
        throwsA(isA<FormatException>()),
      );
    },
  );

  test(
    'actual compressed presentation cannot bypass expansion budget',
    () async {
      final generated = await documents.buildPptx(
        fileName: 'large.pptx',
        slides: [AgentDocumentSlideSpec(title: 'Large', body: 'x' * 20000)],
      );
      expect(generated.bytes.length, lessThan(20000));
      await expectLater(
        const AgentDocumentService(
          officeExpansionLimitBytes: 10000,
        ).readPresentationText(
          bytes: generated.bytes,
          fileName: generated.fileName,
        ),
        throwsA(isA<FormatException>()),
      );
    },
  );

  test('Stop kills and awaits the actual presentation worker', () async {
    final generated = await documents.buildPptx(
      fileName: 'cancel.pptx',
      slides: const [AgentDocumentSlideSpec(title: 'Cancel', body: '17')],
    );
    final cancellation = Completer<void>();
    final messages = ReceivePort();
    final started = Completer<void>();
    final observed = <String>[];
    final subscription = messages.listen((message) {
      observed.add(message as String);
      if (message == 'started') started.complete();
    });
    var exits = 0;
    final worker = AgentDocumentService(
      officeWorkerProbePort: messages.sendPort,
      officeWorkerTestDelay: const Duration(seconds: 3),
      onOfficeWorkerExited: () => exits++,
    );
    try {
      final reading = worker.readPresentationText(
        bytes: generated.bytes,
        fileName: generated.fileName,
        cancellationSignal: cancellation.future,
      );
      await started.future.timeout(const Duration(seconds: 2));
      cancellation.complete();
      await expectLater(
        reading.timeout(const Duration(seconds: 1)),
        throwsA(isA<AgentRunCancelledException>()),
      );
      expect(exits, 1);
      expect(observed, ['started']);
    } finally {
      await subscription.cancel();
      messages.close();
    }
  });
}
