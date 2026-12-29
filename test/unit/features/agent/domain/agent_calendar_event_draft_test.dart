// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_event_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_event_provider_action.dart';

void main() {
  group('AgentCalendarEventDraft', () {
    test('serializes normalized timezone-aware user-visible draft content', () {
      const draft = AgentCalendarEventDraft(
        title: '  Planning review  ',
        startTime: '2026-06-30T09:00:00+02:00',
        endTime: '2026-06-30T10:30:00+02:00',
        timeZone: 'Europe/Warsaw',
        location: '  Office  ',
        conferencingNote: ' Meet link after review ',
        attendees: [' Ada@Example.com ', 'ada@example.com', 'bo@example.com'],
        description: 'Discuss agenda\r\n',
        calendarTargetAlias: 'CAL_0123456789abcdef',
        sourceThreadId: 'thread_item_uuid',
        sourceEventId: 'event_item_uuid',
        status: AgentCalendarEventDraftStatus.ready,
      );

      final decoded = jsonDecode(draft.toJsonString()) as Map<String, dynamic>;

      expect(decoded['version'], agentCalendarEventDraftJsonVersion);
      expect(decoded['kind'], agentCalendarEventDraftArtifactType);
      expect(decoded['title'], 'Planning review');
      expect(decoded['startTime'], '2026-06-30T09:00:00+02:00');
      expect(decoded['endTime'], '2026-06-30T10:30:00+02:00');
      expect(decoded['timeZone'], 'Europe/Warsaw');
      expect(decoded['location'], 'Office');
      expect(decoded['conferencingNote'], 'Meet link after review');
      expect(decoded['attendees'], ['Ada@Example.com', 'bo@example.com']);
      expect(decoded['description'], 'Discuss agenda');
      expect(decoded['calendarTargetAlias'], 'cal_0123456789abcdef');
      expect(decoded['sourceThreadId'], 'thread_item_uuid');
      expect(decoded['sourceEventId'], 'event_item_uuid');
      expect(decoded['status'], 'ready');
      expect(draft.durationMinutes, 90);
    });

    test('safe metadata and result fields exclude draft contents', () {
      const draft = AgentCalendarEventDraft(
        title: 'Private meeting title',
        startTime: '2026-06-30T09:00:00+02:00',
        endTime: '2026-06-30T10:00:00+02:00',
        timeZone: 'Europe/Warsaw',
        location: 'Private location',
        attendees: ['private.attendee@example.com'],
        description: 'Private agenda details',
        status: AgentCalendarEventDraftStatus.ready,
      );

      final metadata = jsonEncode(draft.safeMetadata());
      final result = jsonEncode(
        draft.safeResultFields(
          fileId: 'file-local',
          fileName: 'calendar_event_draft.json',
          sizeBytes: 100,
        ),
      );

      for (final sensitive in const [
        'Private meeting title',
        'Private location',
        'private.attendee@example.com',
        'Private agenda details',
      ]) {
        expect(metadata, isNot(contains(sensitive)));
        expect(result, isNot(contains(sensitive)));
      }
      expect(metadata, contains('attendeeCount'));
      expect(result, contains('attendee_count'));
      expect(result, contains('duration_minutes'));
    });

    test('ready drafts require complete safe timezone-aware fields', () {
      final missing = const AgentCalendarEventDraft(
        status: AgentCalendarEventDraftStatus.ready,
      ).validate();
      expect(
        missing.has(AgentCalendarEventDraftValidationIssue.missingTitle),
        isTrue,
      );
      expect(
        missing.has(AgentCalendarEventDraftValidationIssue.missingStartTime),
        isTrue,
      );
      expect(
        missing.has(AgentCalendarEventDraftValidationIssue.missingEndTime),
        isTrue,
      );

      final unsafe = const AgentCalendarEventDraft(
        title: 'token=private',
        startTime: '2026-06-30T09:00:00',
        endTime: '2026-06-30T08:30:00',
        attendees: ['not-an-email', 'Bearer ya29.private'],
        location: 'secret=value',
        calendarTargetAlias: 'calendar@example.com',
        sourceEventId: '185f8c162afe1234',
        status: AgentCalendarEventDraftStatus.ready,
      ).validate();

      expect(
        unsafe.has(AgentCalendarEventDraftValidationIssue.invalidTitle),
        isTrue,
      );
      expect(
        unsafe.has(AgentCalendarEventDraftValidationIssue.invalidDateRange),
        isTrue,
      );
      expect(
        unsafe.has(AgentCalendarEventDraftValidationIssue.invalidTimeZone),
        isTrue,
      );
      expect(
        unsafe.has(AgentCalendarEventDraftValidationIssue.invalidAttendee),
        isTrue,
      );
      expect(
        unsafe.has(AgentCalendarEventDraftValidationIssue.invalidLocation),
        isTrue,
      );
      expect(
        unsafe.has(
          AgentCalendarEventDraftValidationIssue.invalidCalendarTarget,
        ),
        isTrue,
      );
      expect(
        unsafe.has(
          AgentCalendarEventDraftValidationIssue.invalidSourceReference,
        ),
        isTrue,
      );
    });

    test('named-zone duration uses instants across a DST transition', () {
      const draft = AgentCalendarEventDraft(
        title: 'Spring meeting',
        startTime: '2026-03-08T01:30:00',
        endTime: '2026-03-08T03:30:00',
        timeZone: 'America/New_York',
        status: AgentCalendarEventDraftStatus.ready,
      );
      expect(draft.validate().isValid, isTrue);
      expect(draft.durationMinutes, 60);
      expect(draft.normalizedForSave().startTime, draft.startTime);
    });

    test(
      'timezone resolution preserves explicit offsets and approval content',
      () {
        const draft = AgentCalendarEventDraft(
          title: 'Meeting',
          startTime: '2026-06-30T09:00:00',
          endTime: '2026-06-30T10:00:00',
          timeZone: 'America/New_York',
          status: AgentCalendarEventDraftStatus.ready,
        );
        String binding(AgentCalendarEventDraft value) =>
            agentCalendarEventCreateBindingHash(
              accountId: 1,
              artifactId: 'artifact1',
              draft: value,
            );
        expect(
          binding(draft),
          binding(AgentCalendarEventDraft.fromJson(draft.toJsonString())),
        );
        expect(
          binding(draft),
          isNot(binding(draft.copyWith(timeZone: 'Europe/Warsaw'))),
        );
        expect(
          binding(draft),
          isNot(binding(draft.copyWith(startTime: '2026-06-30T09:01:00'))),
        );
        expect(draft.toJson()['startTime'], draft.startTime);
        final explicit = draft.copyWith(
          startTime: '2026-06-30T09:00:00+02:00',
          endTime: '2026-06-30T08:30:00Z',
        );
        expect(explicit.validate().isValid, isTrue);
        expect(explicit.durationMinutes, 90);
        for (final time in ['2026-03-08T02:30:00', '2026-11-01T01:30:00']) {
          expect(
            draft
                .copyWith(startTime: time)
                .validate()
                .has(AgentCalendarEventDraftValidationIssue.invalidStartTime),
            isTrue,
          );
        }
      },
    );

    test('rejects overflowing calendar and clock components', () {
      for (final time in [
        '2026-02-30T09:00:00Z',
        '2026-02-29T09:00:00+02:00',
        '2026-13-01T09:00:00Z',
        '2026-06-30T24:00:00Z',
        '2026-06-30T09:60:00Z',
        '2026-06-30T09:00:60Z',
        '2026-06-30T09:00:00+02:60',
      ]) {
        final validation = AgentCalendarEventDraft(
          title: 'Meeting',
          startTime: time,
          endTime: time,
          status: AgentCalendarEventDraftStatus.ready,
        ).validate();
        expect(
          validation.has(
            AgentCalendarEventDraftValidationIssue.invalidStartTime,
          ),
          isTrue,
          reason: time,
        );
        expect(
          validation.has(AgentCalendarEventDraftValidationIssue.invalidEndTime),
          isTrue,
          reason: time,
        );
      }
      expect(
        const AgentCalendarEventDraft(
          title: 'Leap day',
          startTime: '2028-02-29T09:00:00+02:00',
          endTime: '2028-02-29T10:00:00+02:00',
          status: AgentCalendarEventDraftStatus.ready,
        ).validate().isValid,
        isTrue,
      );
    });

    test('allows bearer names and prose but rejects credentials', () {
      const draft = AgentCalendarEventDraft(
        title: 'Bearer of good news',
        attendees: ['bearer@example.com'],
        description: 'Talk to the standard bearer.',
        startTime: '2026-06-30T09:00:00Z',
        endTime: '2026-06-30T10:00:00Z',
        status: AgentCalendarEventDraftStatus.ready,
      );
      expect(draft.validate().isValid, isTrue);
      for (final secret in [
        'Bearer ya29.private',
        'Authorization: Bearer abc123',
        'bearer abcDEF0123456789',
      ]) {
        expect(draft.copyWith(description: secret).validate().isValid, isFalse);
      }
    });

    test('loading and normalizing retain oversized calendar fields', () {
      final json = <String, dynamic>{
        'version': 1,
        'title': 'Meeting',
        'startTime': '2026-06-30T09:00:00Z',
        'endTime': '2026-06-30T10:00:00Z',
        'status': 'ready',
        'attendees': List.generate(101, (i) => 'guest$i@example.com'),
      };
      final draft = AgentCalendarEventDraft.fromJson(
        jsonEncode(json),
      ).normalizedForSave();
      expect(draft.attendees, hasLength(101));
      expect(
        draft.validate().has(
          AgentCalendarEventDraftValidationIssue.tooManyAttendees,
        ),
        isTrue,
      );
      final longTitle = AgentCalendarEventDraft.fromJson({
        ...json,
        'attendees': <String>[],
        'title': 'x' * 513,
      }).normalizedForSave();
      expect(longTitle.title, hasLength(513));
      expect(
        longTitle.validate().has(
          AgentCalendarEventDraftValidationIssue.invalidTitle,
        ),
        isTrue,
      );
    });

    test('named timezone can make local date-time text valid', () {
      final validation = const AgentCalendarEventDraft(
        title: 'Office hours',
        startTime: '2026-06-30T09:00:00',
        endTime: '2026-06-30T09:30:00',
        timeZone: 'America/New_York',
        status: AgentCalendarEventDraftStatus.ready,
      ).validate();

      expect(validation.isValid, isTrue);
    });
  });
}
