// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_agenda_summary.dart';

void main() {
  group('AgentAgendaSummary', () {
    test('serializes normalized agenda content with local source handles', () {
      final summary = AgentAgendaSummary.fromArguments({
        'title': '  Weekly agenda  ',
        'overview': 'Prep the account review.',
        'range_start': '2026-06-30T09:00:00+02:00',
        'range_end': '2026-06-30T12:00:00+02:00',
        'source_event_ids': ['event_item_uuid', 'event_item_uuid'],
        'source_thread_ids': ['thread_item_uuid'],
        'events': [
          {
            'title': 'Account review',
            'summary': 'Review renewal risks.',
            'start_time': '2026-06-30T09:30:00+02:00',
            'end_time': '2026-06-30T10:00:00+02:00',
            'attendee_count': 4,
            'source_event_id': 'event_item_uuid',
          },
        ],
        'follow_ups': [
          {
            'title': 'Send decision summary',
            'source_thread_id': 'thread_item_uuid',
          },
        ],
      });

      expect(summary.validate().isValid, isTrue);

      final decoded =
          jsonDecode(summary.toJsonString()) as Map<String, dynamic>;
      expect(decoded['version'], agentAgendaSummaryJsonVersion);
      expect(decoded['kind'], agentAgendaSummaryArtifactType);
      expect(decoded['title'], 'Weekly agenda');
      expect(decoded['sourceEventIds'], ['event_item_uuid']);
      expect(decoded['sourceThreadIds'], ['thread_item_uuid']);
      expect(decoded['events'], hasLength(1));
      expect(decoded['followUps'], hasLength(1));
    });

    test('safe metadata and result fields exclude agenda content', () {
      final summary = AgentAgendaSummary.fromArguments({
        'title': 'Private meeting title',
        'overview': 'Private agenda overview',
        'events': [
          {'title': 'Private event title'},
        ],
        'follow_ups': [
          {'title': 'Private follow up'},
        ],
        'source_event_ids': ['event_item_uuid'],
      });

      final metadata = jsonEncode(summary.safeMetadata());
      final result = jsonEncode(
        summary.safeResultFields(
          fileId: 'file-local',
          fileName: 'agenda_summary.json',
          sizeBytes: 100,
        ),
      );

      for (final sensitive in const [
        'Private meeting title',
        'Private agenda overview',
        'Private event title',
        'Private follow up',
        'event_item_uuid',
      ]) {
        expect(metadata, isNot(contains(sensitive)));
        expect(result, isNot(contains(sensitive)));
      }
      expect(metadata, contains('agendaItemCount'));
      expect(result, contains('follow_up_count'));
      expect(result, contains('has_source_context'));
    });

    test('rejects provider-looking source ids and ignores raw bodies', () {
      const rawEventDescription = 'RAW_PRIVATE_EVENT_DESCRIPTION';
      const rawThreadBody = 'RAW_PRIVATE_THREAD_BODY';
      final invalid = AgentAgendaSummary.fromArguments({
        'overview': 'ok',
        'source_event_ids': ['evt_provider_id'],
      }).validate();

      expect(
        invalid.has(AgentAgendaSummaryValidationIssue.invalidSource),
        isTrue,
      );

      final summary = AgentAgendaSummary.fromArguments({
        'overview': 'Derived safe summary',
        'event_description': rawEventDescription,
        'thread_body': rawThreadBody,
        'events': [
          {
            'title': 'Derived event title',
            'raw_body': rawEventDescription,
            'source_event_id': 'event_item_uuid',
          },
        ],
      });

      final encoded = summary.toJsonString();
      expect(encoded, contains('Derived safe summary'));
      expect(encoded, isNot(contains(rawEventDescription)));
      expect(encoded, isNot(contains(rawThreadBody)));
    });
  });
}
