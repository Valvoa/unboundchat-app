// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'types/event/event.dart';

/// RFC 5545 export. No alarms, attendees or remote calendar side effects.
String writeUiEventIcs(UiEventBlock event, {DateTime? stamp}) {
  String date(DateTime value) =>
      '${value.year.toString().padLeft(4, '0')}'
      '${value.month.toString().padLeft(2, '0')}'
      '${value.day.toString().padLeft(2, '0')}';
  String utc(DateTime value) {
    final time = value.toUtc();
    return '${date(time)}T'
        '${time.hour.toString().padLeft(2, '0')}'
        '${time.minute.toString().padLeft(2, '0')}'
        '${time.second.toString().padLeft(2, '0')}Z';
  }

  final identity = jsonEncode([
    event.title,
    event.start,
    event.end,
    event.allDay,
    event.location,
    event.notes,
    event.url,
  ]);
  final uid = '${sha256.convert(utf8.encode(identity))}@unboundchat.app';
  final lines = [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    'PRODID:-//UnboundChat//Answer event//EN',
    'CALSCALE:GREGORIAN',
    'BEGIN:VEVENT',
    'UID:$uid',
    'DTSTAMP:${utc(stamp ?? DateTime.now())}',
    if (event.allDay) ...[
      'DTSTART;VALUE=DATE:${event.start.substring(0, 10).replaceAll('-', '')}',
      'DTEND;VALUE=DATE:${event.end == null ? date(DateTime.utc(event.wallStart.year, event.wallStart.month, event.wallStart.day + 1)) : event.end!.substring(0, 10).replaceAll('-', '')}',
    ] else ...[
      'DTSTART:${utc(event.startUtc)}',
      if (event.endUtc != null) 'DTEND:${utc(event.endUtc!)}',
    ],
    'SUMMARY:${_escape(event.title!)}',
    if (event.location != null) 'LOCATION:${_escape(event.location!)}',
    if (event.notes != null) 'DESCRIPTION:${_escape(event.notes!)}',
    // URI properties are not TEXT: commas and semicolons are not escaped.
    if (event.url != null) 'URL:${Uri.parse(event.url!).toString()}',
    'END:VEVENT',
    'END:VCALENDAR',
  ];
  return '${lines.map(_fold).join('\r\n')}\r\n';
}

String _escape(String text) => text
    .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'), '')
    .replaceAll('\\', '\\\\')
    .replaceAll('\r\n', '\n')
    .replaceAll('\r', '\n')
    .replaceAll('\n', r'\n')
    .replaceAll(';', r'\;')
    .replaceAll(',', r'\,');

// Folding is measured in UTF-8 octets; never split a Unicode scalar.
String _fold(String text) {
  final out = StringBuffer();
  var length = 0;
  for (final rune in text.runes) {
    final scalar = String.fromCharCode(rune);
    final size = utf8.encode(scalar).length;
    if (length + size > 75) {
      out.write('\r\n ');
      length = 1;
    }
    out.write(scalar);
    length += size;
  }
  return out.toString();
}
