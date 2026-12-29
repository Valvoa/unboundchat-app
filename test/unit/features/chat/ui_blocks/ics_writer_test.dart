// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ics_writer.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/event/event.dart';
import 'package:unboundchat/features/chat/data/ui_blocks/event_calendar_handoff.dart';

void main() {
  const event = UiEventBlock(
    title: 'Walk, sea; sun\\shade\nMeet',
    start: '2026-10-20T10:00:00+01:00',
    end: '2026-10-20T11:00:00+01:00',
    location: 'Beach, Tenerife',
    notes: 'Line 1\r\nLine 2',
    url: 'https://example.org/event?a=1;b=2,3',
  );

  test('RFC 5545 UTC, CRLF, text escaping, URI and stable UID', () {
    final ics = writeUiEventIcs(event, stamp: DateTime.utc(2026, 10, 18, 12));
    expect(ics, startsWith('BEGIN:VCALENDAR\r\nVERSION:2.0\r\n'));
    expect(ics, endsWith('END:VCALENDAR\r\n'));
    expect(ics, contains('DTSTAMP:20261018T120000Z\r\n'));
    expect(ics, contains('DTSTART:20261020T090000Z\r\n'));
    expect(ics, contains('DTEND:20261020T100000Z\r\n'));
    expect(ics, contains('SUMMARY:Walk\\, sea\\; sun\\\\shade\\nMeet\r\n'));
    expect(ics, contains('DESCRIPTION:Line 1\\nLine 2\r\n'));
    expect(ics, contains('URL:https://example.org/event?a=1;b=2,3\r\n'));
    expect(ics.replaceAll('\r\n', ''), isNot(contains('\n')));
    final unfolded = ics.replaceAll('\r\n ', '');
    final uid = RegExp(r'UID:([^\r]+)').firstMatch(unfolded)![1];
    expect(uid, endsWith('@unboundchat.app'));
    expect(
      writeUiEventIcs(event).replaceAll('\r\n ', ''),
      contains('UID:$uid\r\n'),
    );
  });

  test(
    'calendar text excludes forbidden controls and URL values stay URIs',
    () {
      final ics = writeUiEventIcs(
        const UiEventBlock(
          title: 'Walk\u0000\u0007',
          start: '2026-10-20T10:00:00Z',
          url: 'https://example.org/ž',
        ),
      );
      expect(ics, contains('SUMMARY:Walk\r\n'));
      expect(ics, contains('URL:https://example.org/%C5%BE\r\n'));
    },
  );

  test('all-day dates preserve the source day and exclusive end', () {
    const allDay = UiEventBlock(
      title: 'Walk',
      start: '2026-12-31T00:00:00+14:00',
      allDay: true,
    );
    final ics = writeUiEventIcs(allDay);
    expect(ics, contains('DTSTART;VALUE=DATE:20261231\r\n'));
    expect(ics, contains('DTEND;VALUE=DATE:20270101\r\n'));
    expect(ics, isNot(contains('DTSTART:')));
  });

  test('UTF-8 lines fold at 75 octets without breaking a scalar', () {
    final title = '🌴Ž' * 80;
    final ics = writeUiEventIcs(UiEventBlock(title: title, start: event.start));
    for (final line in ics.split('\r\n')) {
      expect(utf8.encode(line).length, lessThanOrEqualTo(75));
      expect(utf8.decode(utf8.encode(line)), line);
    }
    expect(ics.replaceAll('\r\n ', ''), contains('SUMMARY:$title\r\n'));
  });

  test(
    'handoff shares a real private .ics then removes only its staging folder',
    () async {
      final cache = await Directory.systemTemp.createTemp('handoff-test-');
      addTearDown(() => cache.delete(recursive: true));
      final sibling = File('${cache.path}/keep.txt');
      await sibling.writeAsString('keep');
      String? sharedPath;
      final handoff = EventCalendarHandoff(
        cacheDirectory: () async => cache,
        isCurrent: () => true,
        shareFile: (file, origin) async {
          sharedPath = file.path;
          expect(file.path, startsWith(cache.path));
          expect(file.path, endsWith('/event.ics'));
          expect(await file.readAsString(), contains('BEGIN:VEVENT\r\n'));
        },
      );
      await handoff.share(event);
      expect(sharedPath, isNotNull);
      expect(await File(sharedPath!).exists(), isFalse);
      expect(await sibling.exists(), isTrue);
    },
  );

  test(
    'handoff refuses a changed account and cleans up after share errors',
    () async {
      final cache = await Directory.systemTemp.createTemp('handoff-test-');
      addTearDown(() => cache.delete(recursive: true));
      var current = true;
      var calls = 0;
      final handoff = EventCalendarHandoff(
        cacheDirectory: () async => cache,
        isCurrent: () => current,
        shareFile: (file, origin) async {
          calls++;
          throw StateError('synthetic');
        },
      );
      await expectLater(handoff.share(event), throwsStateError);
      expect(await cache.list().toList(), isEmpty);
      current = false;
      await expectLater(handoff.share(event), throwsStateError);
      expect(calls, 1);
    },
  );
}
