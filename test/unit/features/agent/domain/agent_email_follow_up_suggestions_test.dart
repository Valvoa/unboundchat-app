// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_email_follow_up_suggestions.dart';

void main() {
  group('AgentEmailFollowUpSuggestions', () {
    test('normalizes and serializes reviewable suggestion artifacts', () {
      final suggestions = AgentEmailFollowUpSuggestions.fromArguments({
        'source_thread_id': 'thread_item_uuid',
        'source_account_alias': 'Work Gmail',
        'source_message_count': 3,
        'tasks': [
          {
            'title': '  Send revised proposal  ',
            'details': 'Confirm final pricing before Friday.',
            'owner_hint': 'Marko',
            'due_hint': 'Friday',
            'confidence': 0.81234,
          },
        ],
        'decisions': [
          {'title': 'Use the shorter launch checklist'},
        ],
        'agenda_items': [
          {'title': 'Review timeline risks'},
        ],
        'reply_draft_ideas': [
          {'title': 'Thank them and ask for the missing date'},
        ],
      });

      final validation = suggestions.validate();
      expect(validation.isValid, isTrue);

      final normalized = suggestions.normalizedForSave();
      expect(normalized.suggestionCount, 4);
      expect(normalized.tasks.single.title, 'Send revised proposal');
      expect(normalized.tasks.single.confidence, 0.812);

      final json = normalized.toJson();
      expect(json['kind'], agentEmailFollowUpSuggestionsArtifactType);
      expect(json['status'], 'review');
      expect(json['tasks'], hasLength(1));

      final roundTrip = AgentEmailFollowUpSuggestions.fromJson(
        normalized.toJsonString(),
      );
      expect(roundTrip.sourceThreadId, 'thread_item_uuid');
      expect(roundTrip.replyDraftIdeas.single.title, contains('missing date'));
    });

    test('ignores raw thread body fields that are not part of the model', () {
      final suggestions = AgentEmailFollowUpSuggestions.fromArguments({
        'thread_body': 'RAW_PRIVATE_GMAIL_THREAD_BODY_SHOULD_NOT_PERSIST',
        'messages': [
          {'body': 'PRIVATE_MESSAGE_BODY_SHOULD_NOT_PERSIST'},
        ],
        'tasks': [
          {'title': 'Create a follow-up task'},
        ],
      }).normalizedForSave();

      final encoded = suggestions.toJsonString();
      expect(encoded, contains('Create a follow-up task'));
      expect(
        encoded,
        isNot(contains('RAW_PRIVATE_GMAIL_THREAD_BODY_SHOULD_NOT_PERSIST')),
      );
      expect(
        encoded,
        isNot(contains('PRIVATE_MESSAGE_BODY_SHOULD_NOT_PERSIST')),
      );
    });

    test('preserves bearer prose while discarding actual credentials', () {
      final item = AgentEmailFollowUpItem.fromJson({
        'title': 'Bearer of good news',
        'details': 'Ask the standard bearer.',
        'ownerHint': 'Bearer',
      });
      expect(item.validate(), isEmpty);
      expect(item.normalizedForSave().title, 'Bearer of good news');
      expect(item.normalizedForSave().details, 'Ask the standard bearer.');
      expect(
        AgentEmailFollowUpItem.fromJson({'title': 'Bearer ya29.private'}).title,
        isEmpty,
      );
    });

    test('requires at least one safe suggestion', () {
      final empty = const AgentEmailFollowUpSuggestions().validate();
      expect(
        empty.has(
          AgentEmailFollowUpSuggestionsValidationIssue.emptySuggestions,
        ),
        isTrue,
      );

      final secret = AgentEmailFollowUpSuggestions.fromArguments({
        'tasks': [
          {'title': 'secret=private-token-value'},
        ],
      }).validate();
      expect(
        secret.has(AgentEmailFollowUpSuggestionsValidationIssue.invalidItem),
        isTrue,
      );
    });
  });
}
