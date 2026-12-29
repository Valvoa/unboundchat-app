// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_transcript_export.dart';

import '../../../helpers/test_database.dart';

const _recipient = '11111111-1111-4111-8111-111111111111';
const _imageAsset = '22222222-2222-4222-8222-222222222222';
const _voiceAsset = '33333333-3333-4333-8333-333333333333';
const _documentAsset = '44444444-4444-4444-8444-444444444444';
const _plaintextDigest =
    'abababababababababababababababababababababababababababababababab';
const _ciphertextDigest =
    'cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd';

const _codeBlock =
    'Ran the tool:\n'
    '\n'
    '```dart\n'
    'void main() {}\n'
    '```';

void main() {
  late AppDatabase db;
  late DriftHermesMessengerRepository repository;
  late int nextClientId;

  setUp(() {
    db = createTestDatabase();
    nextClientId = 0;
    repository = DriftHermesMessengerRepository(
      db,
      clientMessageIdGenerator: () => 'client-${++nextClientId}',
      now: () => DateTime.utc(2026, 9, 7, 12),
    );
  });

  tearDown(() => db.close());

  /// Seeds the golden conversation: a local send, plain and fenced Hermes
  /// text, an answered clarify prompt, an unanswered approval prompt, and an
  /// inbound image with a caption.
  Future<HermesConversationBinding> seedGolden() async {
    final binding = await _bind(repository);
    await repository.queueText(
      conversationId: binding.conversationId,
      text: 'Hello Hermes',
    );
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 5,
      events: [
        _event(sequence: 1, eventId: 'e1', text: 'Hi! I can help.'),
        _event(sequence: 2, eventId: 'e2', text: _codeBlock),
        _event(
          sequence: 3,
          eventId: 'e3',
          text: 'ignored prompt content',
          prompt: _clarifyPrompt(selectedOptionId: 'c0'),
        ),
        _event(
          sequence: 4,
          eventId: 'e4',
          text: 'ignored approval content',
          prompt: _approvalPrompt(),
        ),
        _event(sequence: 5, eventId: 'e5', text: 'Beach photo'),
      ],
    );
    final captioned = (await db.select(db.messages).get()).singleWhere(
      (message) => message.content == 'Beach photo',
    );
    await _attachMedia(
      db,
      localMessageId: captioned.id,
      assetId: _imageAsset,
      kind: HermesMediaKind.image,
      mimeType: 'image/png',
      displayName: 'sunset.png',
    );
    return binding;
  }

  test(
    'golden transcript renders exactly in Markdown and plain text',
    () async {
      final binding = await seedGolden();

      final transcript = await repository.readTranscript(
        binding.conversationId,
      );

      expect(renderHermesTranscriptMarkdown(transcript), '''
## Helper

### You · 2026-09-07T12:00:00.000Z

Hello Hermes

### Hermes · 2026-09-07T12:00:01.000Z

Hi! I can help.

### Hermes · 2026-09-07T12:00:02.000Z

Ran the tool:

```dart
void main() {}
```

### Hermes · 2026-09-07T12:00:03.000Z

Which file should I open? → The config file

### Hermes · 2026-09-07T12:00:04.000Z

Allow running the build? → (no answer)

### Hermes · 2026-09-07T12:00:05.000Z

[image: sunset.png]
Beach photo

''');

      expect(renderHermesTranscriptPlainText(transcript), '''
HELPER

[YOU] 2026-09-07T12:00:00.000Z
Hello Hermes

[HERMES] 2026-09-07T12:00:01.000Z
Hi! I can help.

[HERMES] 2026-09-07T12:00:02.000Z
Ran the tool:

```dart
void main() {}
```

[HERMES] 2026-09-07T12:00:03.000Z
Which file should I open? → The config file

[HERMES] 2026-09-07T12:00:04.000Z
Allow running the build? → (no answer)

[HERMES] 2026-09-07T12:00:05.000Z
[image: sunset.png]
Beach photo

''');
    },
  );

  test('transcript leaks no bytes, paths, digests or relay ids', () async {
    final binding = await seedGolden();

    final transcript = await repository.readTranscript(binding.conversationId);
    final rendered = [
      renderHermesTranscriptMarkdown(transcript),
      renderHermesTranscriptPlainText(transcript),
    ];

    for (final output in rendered) {
      // Local vault identity, digests, mime types and asset identity.
      expect(output, isNot(contains('.uhm')));
      expect(output, isNot(contains(_imageAsset)));
      expect(output, isNot(contains(_plaintextDigest)));
      expect(output, isNot(contains(_ciphertextDigest)));
      expect(output, isNot(contains('image/png')));
      // Relay and event identity.
      expect(output, isNot(contains('relay-')));
      expect(output, isNot(contains('channel-1')));
      expect(output, isNot(contains('gateway-1')));
      expect(output, isNot(contains(_recipient)));
      expect(output, isNot(contains('client-')));
      // Nothing path-shaped may come from media; the only slash-free
      // placeholder carries the display name alone.
      expect(output, isNot(contains('/')));
      expect(output, isNot(contains(r'\')));
      expect(output, isNot(contains('e3')));
    }
  });

  test('messages sharing a timestamp export in ascending id order', () async {
    final binding = await _bind(repository);
    final first = await repository.queueText(
      conversationId: binding.conversationId,
      text: 'first body',
    );
    final second = await repository.queueText(
      conversationId: binding.conversationId,
      text: 'second body',
    );
    expect(second.localMessageId, greaterThan(first.localMessageId));

    final transcript = await repository.readTranscript(binding.conversationId);

    expect(transcript.entries.map((entry) => entry.body).toList(), [
      'first body',
      'second body',
    ]);
    expect(transcript.entries.first.at, transcript.entries.last.at);
  });

  for (final skewMinutes in [-1, 1]) {
    test(
      'export follows relay order and time with $skewMinutes minute skew',
      () async {
        final binding = await _bind(repository);
        final deviceAt = DateTime.utc(
          2026,
          9,
          7,
          12,
        ).add(Duration(minutes: skewMinutes));
        final skewed = DriftHermesMessengerRepository(db, now: () => deviceAt);
        final queued = await skewed.queueText(
          conversationId: binding.conversationId,
          text: 'Question from a skewed clock',
        );
        final relayAt = DateTime.utc(2026, 9, 7, 12, 0, 0, 123);
        final replyAt = relayAt.add(const Duration(milliseconds: 456));
        await repository.applyRemoteEventBatch(
          gatewayId: 'gateway-1',
          nextCursor: 3,
          events: [
            _event(
              sequence: 1,
              eventId: 'before',
              text: 'Earlier answer',
              createdAt: relayAt.subtract(const Duration(seconds: 1)),
            ),
            HermesRemoteEvent(
              kind: HermesRemoteEventKind.message,
              channelId: 'channel-1',
              eventId: 'echo',
              relayMessageId: 'relay-echo',
              clientMessageId: queued.clientMessageId,
              sequence: 2,
              direction: HermesMessageDirection.outbound,
              text: 'Question from a skewed clock',
              createdAt: relayAt,
            ),
            _event(
              sequence: 3,
              eventId: 'reply',
              text: 'The reply',
              createdAt: replyAt,
            ),
          ],
        );
        final displayed = await repository
            .watchRichConversationMessages(binding.conversationId)
            .first;
        expect(displayed.map((entry) => entry.message.content), [
          'Earlier answer',
          'Question from a skewed clock',
          'The reply',
        ]);
        expect(displayed[1].message.createdAt.toUtc(), deviceAt);

        final transcript = await repository.readTranscript(
          binding.conversationId,
        );

        expect(
          transcript.entries.map((entry) => entry.body),
          displayed.map((entry) => entry.message.content),
        );
        expect(transcript.entries.map((entry) => entry.at), [
          relayAt.subtract(const Duration(seconds: 1)),
          relayAt,
          replyAt,
        ]);
        for (final output in [
          renderHermesTranscriptMarkdown(transcript),
          renderHermesTranscriptPlainText(transcript),
        ]) {
          expect(output, contains(relayAt.toIso8601String()));
          expect(output, contains(replyAt.toIso8601String()));
          expect(output, isNot(contains(deviceAt.toIso8601String())));
        }
      },
    );
  }

  test(
    'export relay sequence preserves media grouping and ready selection',
    () async {
      final binding = await _bind(repository);
      final queued = await repository.queueText(
        conversationId: binding.conversationId,
        text: 'Caption',
      );
      final at = DateTime.utc(2026, 9, 7, 12);
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway-1',
        nextCursor: 2,
        events: [
          _event(
            sequence: 1,
            eventId: 'lower-sequence',
            text: 'First',
            createdAt: at,
          ),
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'channel-1',
            eventId: 'echo',
            relayMessageId: 'relay-echo',
            clientMessageId: queued.clientMessageId,
            sequence: 2,
            direction: HermesMessageDirection.outbound,
            text: 'Caption',
            createdAt: at,
          ),
        ],
      );
      await _attachMedia(
        db,
        localMessageId: queued.localMessageId,
        assetId: _imageAsset,
        kind: HermesMediaKind.image,
        mimeType: 'image/png',
        displayName: 'ready.png',
      );
      await _attachMedia(
        db,
        localMessageId: queued.localMessageId,
        assetId: _documentAsset,
        kind: HermesMediaKind.document,
        mimeType: 'text/plain',
        displayName: 'newest.txt',
        eventSequence: 2,
      );
      await (db.update(
        db.hermesMediaAssets,
      )..where((row) => row.assetId.equals(_documentAsset))).write(
        const HermesMediaAssetsCompanion(
          state: Value(HermesMediaAssetState.unavailable),
        ),
      );

      final transcript = await repository.readTranscript(
        binding.conversationId,
      );
      expect(transcript.entries.map((entry) => entry.body), [
        'First',
        '[image: ready.png]\nCaption',
      ]);
      await (db.update(
        db.hermesMediaAssets,
      )..where((row) => row.assetId.equals(_documentAsset))).write(
        const HermesMediaAssetsCompanion(
          state: Value(HermesMediaAssetState.ready),
        ),
      );
      final newest = await repository.readTranscript(binding.conversationId);
      expect(newest.entries.map((entry) => entry.body), [
        'First',
        '[file: newest.txt]\nCaption',
      ]);
      for (final output in [
        renderHermesTranscriptMarkdown(transcript),
        renderHermesTranscriptPlainText(newest),
      ]) {
        for (final private in [
          _imageAsset,
          _documentAsset,
          _plaintextDigest,
          _ciphertextDigest,
          '.uhm',
          'image/png',
          'text/plain',
          'relay-echo',
        ]) {
          expect(output, isNot(contains(private)));
        }
      }
    },
  );

  test('prompt answers fall back to (no answer) and hide content', () async {
    final binding = await _bind(repository);
    await repository.applyRemoteEventBatch(
      gatewayId: 'gateway-1',
      nextCursor: 2,
      events: [
        _event(
          sequence: 1,
          eventId: 'unanswered',
          text: 'never exported content',
          prompt: _clarifyPrompt(),
        ),
        _event(
          sequence: 2,
          eventId: 'ghost-answer',
          text: 'also never exported',
          prompt: _approvalPrompt(),
        ),
      ],
    );
    final ghost = (await db.select(db.hermesMessagePromptStates).get())
        .singleWhere((row) => row.appliedEventId == 'ghost-answer');
    await (db.update(db.hermesMessagePromptStates)
          ..where((row) => row.messageBindingId.equals(ghost.messageBindingId)))
        .write(
          const HermesMessagePromptStatesCompanion(
            selectedOptionId: Value('no-such-option'),
          ),
        );

    final transcript = await repository.readTranscript(binding.conversationId);
    final markdown = renderHermesTranscriptMarkdown(transcript);

    expect(transcript.entries.map((entry) => entry.body).toList(), [
      'Which file should I open? → (no answer)',
      'Allow running the build? → (no answer)',
    ]);
    expect(markdown, isNot(contains('never exported content')));
    expect(markdown, isNot(contains('also never exported')));
  });

  test('voice media renders [audio] and never its display name', () async {
    final binding = await _bind(repository);
    final queued = await repository.queueText(
      conversationId: binding.conversationId,
      text: 'placeholder body',
    );
    await (db.update(db.messages)
          ..where((row) => row.id.equals(queued.localMessageId)))
        .write(const MessagesCompanion(content: Value('')));
    await _attachMedia(
      db,
      localMessageId: queued.localMessageId,
      assetId: _voiceAsset,
      kind: HermesMediaKind.voice,
      mimeType: 'audio/mp4',
      displayName: 'secret-voice-note.m4a',
    );

    final transcript = await repository.readTranscript(binding.conversationId);
    final markdown = renderHermesTranscriptMarkdown(transcript);

    expect(transcript.entries.single.body, '[audio]');
    expect(markdown, isNot(contains('secret-voice-note')));
    expect(markdown, isNot(contains('m4a')));
  });

  test('document media keeps its caption under a [file] placeholder', () async {
    final binding = await _bind(repository);
    final queued = await repository.queueText(
      conversationId: binding.conversationId,
      text: 'Signed today',
    );
    await _attachMedia(
      db,
      localMessageId: queued.localMessageId,
      assetId: _documentAsset,
      kind: HermesMediaKind.document,
      mimeType: 'text/plain',
      displayName: 'contract.txt',
    );

    final transcript = await repository.readTranscript(binding.conversationId);

    expect(
      transcript.entries.single.body,
      '[file: contract.txt]\nSigned today',
    );
    expect(
      renderHermesTranscriptMarkdown(transcript),
      isNot(contains('text/plain')),
    );
  });

  test('a non-Hermes or unknown conversation produces no transcript', () async {
    final local = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Local chat',
            createdAt: Value(DateTime.utc(2026, 9, 7, 12)),
            updatedAt: Value(DateTime.utc(2026, 9, 7, 12)),
          ),
        );

    await expectLater(
      repository.readTranscript(local),
      throwsA(
        isA<HermesMessengerException>().having(
          (error) => error.reason,
          'reason',
          HermesMessengerFailure.conversationNotHermes,
        ),
      ),
    );
    await expectLater(
      repository.readTranscript(9999),
      throwsA(
        isA<HermesMessengerException>().having(
          (error) => error.reason,
          'reason',
          HermesMessengerFailure.conversationNotFound,
        ),
      ),
    );
  });
}

HermesPrompt _clarifyPrompt({String? selectedOptionId}) => HermesPrompt(
  body: 'Which file should I open?',
  promptId: 'aaaaaa.bbbbbbbb',
  kind: HermesPromptKind.clarify,
  options: const [
    HermesPromptOption(id: 'c0', label: 'The config file'),
    HermesPromptOption(id: 'other', label: '✏️ Other (type your answer)'),
  ],
  state: selectedOptionId == null
      ? HermesPromptState.open
      : HermesPromptState.acknowledged,
  ownerEvidence: HermesPromptOwnerEvidence.matching,
  selectedOptionId: selectedOptionId,
);

HermesPrompt _approvalPrompt() => HermesPrompt(
  body: 'Allow running the build?',
  promptId: 'cccccc.dddddddd',
  kind: HermesPromptKind.approval,
  options: const [
    HermesPromptOption(
      id: 'once',
      label: 'Allow Once',
      style: HermesPromptOptionStyle.primary,
    ),
    HermesPromptOption(
      id: 'deny',
      label: 'Deny',
      style: HermesPromptOptionStyle.danger,
    ),
  ],
  state: HermesPromptState.open,
  ownerEvidence: HermesPromptOwnerEvidence.matching,
  selectedOptionId: null,
);

HermesRemoteEvent _event({
  required int sequence,
  required String eventId,
  required String text,
  HermesPrompt? prompt,
  DateTime? createdAt,
}) => HermesRemoteEvent(
  kind: HermesRemoteEventKind.message,
  channelId: 'channel-1',
  eventId: eventId,
  relayMessageId: 'relay-$eventId',
  sequence: sequence,
  direction: HermesMessageDirection.inbound,
  text: text,
  createdAt: createdAt ?? DateTime.utc(2026, 9, 7, 12, 0, sequence),
  prompt: prompt,
);

Future<HermesConversationBinding> _bind(
  DriftHermesMessengerRepository repository,
) => repository.bindChannel(
  gatewayId: 'gateway-1',
  localDeviceId: _recipient,
  channelId: 'channel-1',
  displayName: 'Helper',
);

Future<void> _attachMedia(
  AppDatabase db, {
  required int localMessageId,
  required String assetId,
  required HermesMediaKind kind,
  required String mimeType,
  required String displayName,
  int eventSequence = 1,
}) async {
  final binding = (await db.select(db.hermesMessageBindings).get()).singleWhere(
    (row) => row.localMessageId == localMessageId,
  );
  await db
      .into(db.hermesMediaAssets)
      .insert(
        HermesMediaAssetsCompanion.insert(
          assetId: assetId,
          generation: 1,
          direction: binding.direction,
          kind: kind,
          mimeType: mimeType,
          displayName: displayName,
          plaintextSize: const Value(3),
          plaintextSha256: const Value(_plaintextDigest),
          localCiphertextSize: const Value(163),
          localCiphertextSha256: const Value(_ciphertextDigest),
          envelopeVersion: const Value(1),
          keyVersion: const Value(1),
          localName: '$assetId.uhm',
          state: HermesMediaAssetState.ready,
          createdAt: DateTime.utc(2026, 9, 7, 12),
          updatedAt: DateTime.utc(2026, 9, 7, 12),
        ),
      );
  await db
      .into(db.hermesMessageMedia)
      .insert(
        HermesMessageMediaCompanion.insert(
          role: HermesMediaLinkRole.receipt,
          receiptMessageId: Value('receipt-$assetId'),
          messageBindingId: Value(binding.id),
          assetId: assetId,
          assetGeneration: 1,
          channelBindingId: binding.channelBindingId,
          direction: binding.direction,
          relayMediaId: Value(assetId),
          eventId: Value('media-event-$assetId'),
          eventSequence: Value(eventSequence),
          relayAccountGeneration: const Value(_recipient),
          relayGatewayGeneration: const Value(_recipient),
          appDeviceId: const Value(_recipient),
          appDeviceGeneration: const Value(_recipient),
          capabilityRevisionAtEvent: const Value(1),
          responsibility: const Value(HermesMediaResponsibility.mediaRequired),
          inboundAttemptCount: const Value(0),
          transferState: HermesMediaTransferState.ready,
          cancelState: HermesMediaCancelState.none,
          createdAt: DateTime.utc(2026, 9, 7, 12),
          updatedAt: DateTime.utc(2026, 9, 7, 12),
        ),
      );
}
