// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/types/booking/travel_fields.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';

UiBlock parse(Map<String, dynamic> data) => parseUiBlock(jsonEncode(data));
Map<String, dynamic> booking() => {
  'type': 'booking',
  'kind': 'restaurant',
  'title': 'Casa Ejemplo',
};
Map<String, dynamic> flight() => {
  'type': 'flight',
  'number': 'ZZ 4821',
  'from': {'code': 'XXA'},
  'to': {'code': 'XXB'},
};
Map<String, dynamic> contact() => {'type': 'contact', 'name': 'Casa Example'};

void main() {
  test('booking accepts known facts and plain text keeps codes and phones', () {
    final data = {
      ...booking(),
      'code': 'AB-12 34',
      'phone': '+44 7700 900456',
      'start': '2027-02-15T13:45:00+01:00',
      'notes': '**Window** table',
    };
    expect(parse(data), isNot(isA<UiBlockInvalid>()));
    final text = uiBlocksToPlainText('```ui\n${jsonEncode(data)}\n```');
    for (final value in [
      'Casa Ejemplo',
      'AB-12 34',
      '+44 7700 900456',
      '2027-02-15T13:45:00+01:00',
    ]) {
      expect(text, contains(value));
    }
  });
  test('booking requires title and kind and rejects invalid enums', () {
    for (final key in ['title', 'kind']) {
      expect(parse(booking()..remove(key)), isA<UiBlockInvalid>());
    }
    for (final entry in {'kind': 'taxi', 'status': 'paid'}.entries) {
      expect(
        parse({...booking(), entry.key: entry.value}),
        isA<UiBlockInvalid>(),
      );
    }
  });
  test('booking bounds do not silently trim ticket facts', () {
    for (final entry in {
      'title': 120,
      'code': 40,
      'price': 40,
      'notes': 400,
      'provider': 80,
    }.entries) {
      expect(
        parse({...booking(), entry.key: 'x' * entry.value}),
        isNot(isA<UiBlockInvalid>()),
      );
      expect(
        parse({...booking(), entry.key: 'x' * (entry.value + 1)}),
        isA<UiBlockInvalid>(),
      );
    }
    for (final guests in [0, 100, 1.5, '2']) {
      expect(parse({...booking(), 'guests': guests}), isA<UiBlockInvalid>());
    }
    expect(parse({...booking(), 'guests': 99}), isNot(isA<UiBlockInvalid>()));
  });
  test(
    'booking dates need valid offsets and ordered end; hotels allow dates',
    () {
      expect(
        parse({
          ...booking(),
          'kind': 'hotel',
          'start': '2027-02-15',
          'end': '2027-02-17',
        }),
        isNot(isA<UiBlockInvalid>()),
      );
      for (final start in [
        '2027-02-15',
        '2026-02-30T13:45+01:00',
        '2027-02-15T25:30+01:00',
        '2027-02-15T13:45',
        '2027-02-15T13:45+24:00',
      ]) {
        expect(parse({...booking(), 'start': start}), isA<UiBlockInvalid>());
      }
      expect(
        parse({
          ...booking(),
          'start': '2027-02-15T13:45+01:00',
          'end': '2027-02-15T13:15+00:00',
        }),
        isNot(isA<UiBlockInvalid>()),
      );
      expect(
        parse({
          ...booking(),
          'start': '2027-02-15T13:45+01:00',
          'end': '2027-02-15T14:15+02:00',
        }),
        isA<UiBlockInvalid>(),
      );
      expect(
        parse({...booking(), 'end': '2027-02-15T13:45+01:00'}),
        isA<UiBlockInvalid>(),
      );
    },
  );
  test('booking rejects unsafe URLs and dial commands', () {
    for (final url in [
      'javascript:alert(1)',
      'file:///tmp/a',
      'https://u:p@example.org',
      'https://',
      'https://example.org/\n',
    ]) {
      expect(parse({...booking(), 'url': url}), isA<UiBlockInvalid>());
    }
    for (final phone in ['+34;123', 'tel:123', '12#34', 'abc', '+', '12+345']) {
      expect(parse({...booking(), 'phone': phone}), isA<UiBlockInvalid>());
    }
    expect(
      parse({...booking(), 'url': 'https://example.org/?q=a%26b'}),
      isNot(isA<UiBlockInvalid>()),
    );
  });
  test('flight accepts a sourced leg and plain text retains local times', () {
    final data = {
      ...flight(),
      'date': '2027-02-15',
      'status': 'delayed',
      'seat': '27C',
      'baggage': '6',
      'from': {
        'code': 'XXA',
        'city': 'Demoport',
        'scheduled': '2027-02-15T13:25+01:00',
        'actual': '2027-02-15T14:30+01:00',
        'terminal': '4',
        'gate': 'C27',
      },
      'to': {'code': 'XXB', 'scheduled': '2027-02-15T18:05+02:00'},
    };
    expect(parse(data), isNot(isA<UiBlockInvalid>()));
    final text = uiBlocksToPlainText('```ui\n${jsonEncode(data)}\n```');
    for (final value in [
      'ZZ 4821',
      'XXA → XXB',
      '14:30+01:00',
      '18:05+02:00',
      '27C',
      'C27',
      'Baggage belt: 6',
    ]) {
      expect(text, contains(value));
    }
  });
  test('flight validates IATA, endpoint types, enums, dates and limits', () {
    for (final code in ['xxa', 'XX', 'XXAA', 'X1A', 'ХXA']) {
      expect(
        parse({
          ...flight(),
          'from': {'code': code},
        }),
        isA<UiBlockInvalid>(),
      );
    }
    for (final key in ['from', 'to']) {
      expect(parse(flight()..remove(key)), isA<UiBlockInvalid>());
    }
    expect(parse({...flight(), 'from': []}), isA<UiBlockInvalid>());
    expect(parse({...flight(), 'status': 'unknown'}), isA<UiBlockInvalid>());
    expect(parse({...flight(), 'date': '2026-02-30'}), isA<UiBlockInvalid>());
    expect(
      parse({
        ...flight(),
        'from': {'code': 'XXA', 'scheduled': '2027-02-15T13:45'},
      }),
      isA<UiBlockInvalid>(),
    );
    for (final entry in {
      'airline': 60,
      'number': 10,
      'duration': 40,
      'seat': 20,
      'baggage': 40,
      'aircraft': 80,
    }.entries) {
      expect(
        parse({...flight(), entry.key: 'x' * entry.value}),
        isNot(isA<UiBlockInvalid>()),
      );
      expect(
        parse({...flight(), entry.key: 'x' * (entry.value + 1)}),
        isA<UiBlockInvalid>(),
      );
    }
  });
  test('contact keeps formatted phones, emails and WhatsApp in plain text', () {
    final data = {
      ...contact(),
      'phones': [
        {'label': 'Bookings', 'number': '+44 (7700) 900-456'},
        {'label': 'Office', 'number': '+1 (202) 555-0147'},
      ],
      'emails': ['hola@example.org'],
      'whatsapp': '+44 7700 900456',
      'hours': '12:00–23:00',
    };
    expect(parse(data), isNot(isA<UiBlockInvalid>()));
    final text = uiBlocksToPlainText('```ui\n${jsonEncode(data)}\n```');
    for (final value in [
      'Casa Example',
      '+44 (7700) 900-456',
      '+1 (202) 555-0147',
      'hola@example.org',
      '+44 7700 900456',
      '12:00–23:00',
    ]) {
      expect(text, contains(value));
    }
  });
  test('contact validates missing names, limits and unsafe destinations', () {
    expect(parse(contact()..remove('name')), isA<UiBlockInvalid>());
    for (final entry in {
      'name': 80,
      'role': 80,
      'org': 80,
      'hours': 120,
      'note': 300,
    }.entries) {
      expect(
        parse({...contact(), entry.key: 'x' * entry.value}),
        isNot(isA<UiBlockInvalid>()),
      );
      expect(
        parse({...contact(), entry.key: 'x' * (entry.value + 1)}),
        isA<UiBlockInvalid>(),
      );
    }
    expect(
      parse({
        ...contact(),
        'phones': List.generate(4, (_) => {'number': '+44 7700 900456'}),
      }),
      isA<UiBlockInvalid>(),
    );
    expect(
      parse({...contact(), 'emails': List.filled(4, 'a@example.org')}),
      isA<UiBlockInvalid>(),
    );
    expect(parse({...contact(), 'whatsapp': '+34;123'}), isA<UiBlockInvalid>());
    expect(
      parse({...contact(), 'url': 'javascript:alert(1)'}),
      isA<UiBlockInvalid>(),
    );
    for (final email in [
      'bad',
      'a@b',
      'a@example.org?subject=hack',
      'a@example.org\r\nBcc:x@y.org',
    ]) {
      expect(
        parse({
          ...contact(),
          'emails': [email],
        }),
        isA<UiBlockInvalid>(),
      );
    }
  });
  test('booking and flight use explicit enum defaults', () {
    expect(
      (parse(booking()) as UiBookingBlock).status,
      UiBookingStatus.unknown,
    );
    expect((parse(flight()) as UiFlightBlock).status, UiFlightStatus.scheduled);
    for (final status in ['confirmed', 'pending', 'cancelled', 'unknown']) {
      expect(
        (parse({...booking(), 'status': status}) as UiBookingBlock).status.name,
        status,
      );
    }
    for (final status in [
      'scheduled',
      'boarding',
      'departed',
      'delayed',
      'cancelled',
      'landed',
      'diverted',
    ]) {
      expect(
        (parse({...flight(), 'status': status}) as UiFlightBlock).status.name,
        status,
      );
    }
  });
  test('phone and WhatsApp destinations use only safe digits', () {
    expect(
      travelTelephone('+44 (7700) 900-456').toString(),
      'tel:+447700900456',
    );
    expect(
      travelWhatsapp('+44 (7700) 900-456').toString(),
      'https://wa.me/447700900456',
    );
    expect(travelTelephone('+1 (202) 555-0147').toString(), 'tel:+12025550147');
    expect(
      travelWhatsapp('+1 (202) 555-0147').toString(),
      'https://wa.me/12025550147',
    );
  });
  test('empty and wrong-type source facts remain visible invalid blocks', () {
    for (final source in [booking(), flight(), contact()]) {
      final key = source['type'] == 'booking'
          ? 'title'
          : source['type'] == 'contact'
          ? 'name'
          : 'number';
      for (final value in ['', 42, []]) {
        expect(parse({...source, key: value}), isA<UiBlockInvalid>());
      }
      if (source['type'] == 'flight') {
        expect(
          parse({...source, key: null}),
          isA<UiFlightBlock>().having((b) => b.number, 'number', isNull),
        );
      } else {
        expect(parse({...source, key: null}), isA<UiBlockInvalid>());
      }
    }
    for (final source in [booking(), contact()]) {
      expect(parse({...source, 'address': 'x' * 401}), isA<UiBlockInvalid>());
      expect(
        parse({...source, 'url': 'https://example.org/${'x' * 2048}'}),
        isA<UiBlockInvalid>(),
      );
    }
  });
}
