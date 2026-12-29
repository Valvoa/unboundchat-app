// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft.dart';

void main() {
  group('AgentEmailDraft', () {
    test('serializes normalized user-visible draft content', () {
      const draft = AgentEmailDraft(
        to: [' Ada@Example.com ', 'ada@example.com'],
        cc: ['cc@example.com', 'other@example.com'],
        subject: '  Subject  ',
        body: 'Body\r\n',
        replyThreadId: 'thread_item_uuid',
        sourceEventId: 'event_item_uuid',
        sourceThreadId: 'source_thread_item_uuid',
        attachments: [
          AgentEmailDraftAttachmentMetadata(
            fileName: 'proposal.pdf',
            mimeType: 'APPLICATION/PDF',
            sizeBytes: 42,
          ),
        ],
        providerAccountAlias: ' work ',
        status: AgentEmailDraftStatus.ready,
      );

      final decoded = jsonDecode(draft.toJsonString()) as Map<String, dynamic>;

      expect(decoded['version'], agentEmailDraftJsonVersion);
      expect(decoded['kind'], agentEmailDraftArtifactType);
      expect(decoded['to'], ['Ada@Example.com']);
      expect(decoded['cc'], ['cc@example.com', 'other@example.com']);
      expect(decoded['subject'], 'Subject');
      expect(decoded['body'], 'Body');
      expect(decoded['replyThreadId'], 'thread_item_uuid');
      expect(decoded['sourceEventId'], 'event_item_uuid');
      expect(decoded['sourceThreadId'], 'source_thread_item_uuid');
      expect(decoded['attachments'], [
        {
          'fileName': 'proposal.pdf',
          'mimeType': 'application/pdf',
          'sizeBytes': 42,
        },
      ]);
      expect(decoded['providerAccountAlias'], 'work');
      expect(decoded['status'], 'ready');
    });

    test(
      'safe metadata and result fields exclude recipients subject and body',
      () {
        const draft = AgentEmailDraft(
          to: ['private.recipient@example.com'],
          subject: 'Private Subject',
          body: 'Private body text',
          status: AgentEmailDraftStatus.ready,
        );

        final metadata = jsonEncode(draft.safeMetadata());
        final result = jsonEncode(
          draft.safeResultFields(
            fileId: 'file-local',
            fileName: 'email_draft.json',
            sizeBytes: 100,
          ),
        );

        for (final sensitive in const [
          'private.recipient@example.com',
          'Private Subject',
          'Private body text',
        ]) {
          expect(metadata, isNot(contains(sensitive)));
          expect(result, isNot(contains(sensitive)));
        }
        expect(metadata, contains('recipientCount'));
        expect(metadata, contains('hasSourceContext'));
        expect(result, contains('recipient_count'));
        expect(result, contains('has_source_context'));
      },
    );

    test(
      'load normalize validate rejects oversized content without shortening',
      () {
        final raw = {
          'version': 1,
          'to': ['a@example.com'],
          'subject': 'Subject',
          'body': 'x' * 500001,
          'status': 'ready',
        };
        final draft = AgentEmailDraft.fromJson(
          jsonEncode(raw),
        ).normalizedForSave();
        expect(draft.body, hasLength(500001));
        expect(
          draft.validate().has(AgentEmailDraftValidationIssue.invalidBody),
          isTrue,
        );
        final attachments = AgentEmailDraft.fromJson({
          ...raw,
          'body': 'Body',
          'attachments': List.generate(26, (i) => {'fileName': 'file$i.pdf'}),
        }).normalizedForSave();
        expect(attachments.attachments, hasLength(26));
        expect(
          attachments.validate().has(
            AgentEmailDraftValidationIssue.tooManyAttachments,
          ),
          isTrue,
        );
      },
    );

    test(
      'loading preserves invalid attachment metadata and optional fields',
      () {
        final draft = AgentEmailDraft.fromJson({
          'version': 1,
          'to': ['a@example.com'],
          'subject': 'Subject',
          'body': 'Body',
          'status': 'ready',
          'replyThreadId': 'x' * 65,
          'providerAccountAlias': 'x' * 121,
          'attachments': [
            {
              'fileName': 'x' * 161,
              'mimeType': 'invalid',
              'sizeBytes': 104857601,
            },
          ],
        }).normalizedForSave();
        final validation = draft.validate();
        expect(
          validation.has(
            AgentEmailDraftValidationIssue.invalidAttachmentMetadata,
          ),
          isTrue,
        );
        expect(
          validation.has(AgentEmailDraftValidationIssue.invalidReplyThread),
          isTrue,
        );
        expect(
          validation.has(
            AgentEmailDraftValidationIssue.invalidProviderAccountAlias,
          ),
          isTrue,
        );
      },
    );

    test('allows bearer names and prose but rejects credential syntax', () {
      const draft = AgentEmailDraft(
        to: ['bearer@example.com'],
        subject: 'Bearer of good news',
        body:
            'Bearer responsibilities include being a standard bearer for the team.',
        status: AgentEmailDraftStatus.ready,
      );
      expect(draft.validate().isValid, isTrue);
      for (final secret in [
        'Bearer ya29.private',
        'Authorization: Bearer abc123',
        'Authorization: Bearer alphabetic',
        'Bearer abc.def',
        'bearer abcDEF0123456789',
      ]) {
        expect(draft.copyWith(body: secret).validate().isValid, isFalse);
      }
    });

    test('ready drafts require complete safe fields', () {
      final missing = const AgentEmailDraft(
        status: AgentEmailDraftStatus.ready,
      ).validate();
      expect(
        missing.has(AgentEmailDraftValidationIssue.missingRecipient),
        isTrue,
      );
      expect(
        missing.has(AgentEmailDraftValidationIssue.missingSubject),
        isTrue,
      );
      expect(missing.has(AgentEmailDraftValidationIssue.missingBody), isTrue);

      final unsafe = const AgentEmailDraft(
        to: ['not-an-email', 'Bearer ya29.private'],
        subject: 'token=private',
        body: 'ok',
        replyThreadId: '185f8c162afe1234',
        sourceEventId: 'evt_provider_id',
        sourceThreadId: 'gmail_provider_id',
        providerAccountAlias: 'secret=value',
        status: AgentEmailDraftStatus.ready,
      ).validate();

      expect(
        unsafe.has(AgentEmailDraftValidationIssue.invalidRecipient),
        isTrue,
      );
      expect(unsafe.has(AgentEmailDraftValidationIssue.invalidSubject), isTrue);
      expect(
        unsafe.has(AgentEmailDraftValidationIssue.invalidReplyThread),
        isTrue,
      );
      expect(
        unsafe.has(AgentEmailDraftValidationIssue.invalidSourceReference),
        isTrue,
      );
      expect(
        unsafe.has(AgentEmailDraftValidationIssue.invalidProviderAccountAlias),
        isTrue,
      );
    });
  });
}
