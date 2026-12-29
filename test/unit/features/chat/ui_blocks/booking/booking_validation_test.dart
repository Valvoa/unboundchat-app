// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';

void main() {
  const reservation = {'type': 'booking', 'kind': 'hotel', 'title': 'Stay'};
  const person = {'type': 'contact', 'name': 'Casa Example'};
  const leg = {
    'type': 'flight',
    'from': {'code': 'XXA'},
    'to': {'code': 'XXB'},
  };
  final invalid = <String, Map<String, dynamic>>{
    'missing booking title': {...reservation}..remove('title'),
    'missing booking kind': {...reservation}..remove('kind'),
    'missing contact name': {...person}..remove('name'),
    'missing departure airport': {...leg}..remove('from'),
    'missing arrival airport': {...leg}..remove('to'),
    'overlong code': {...reservation, 'code': 'x' * 41},
    'unknown booking status': {...reservation, 'status': 'paid'},
    'unknown flight status': {...leg, 'status': 'flying'},
    'guest count over limit': {...reservation, 'guests': 100},
    'invalid IATA': {
      ...leg,
      'from': {'code': 'xxa'},
    },
    'calendar normalization': {...reservation, 'start': '2026-02-30'},
    'missing clock offset': {...reservation, 'start': '2027-02-15T13:45'},
    'end before start': {
      ...reservation,
      'start': '2027-02-16',
      'end': '2027-02-15',
    },
    // An end equal to the start is a single moment, accepted without an end
    // (booking_single_moment_test.dart).
    'mixed date precision': {
      ...reservation,
      'start': '2027-02-16',
      'end': '2027-02-17T13:45+01:00',
    },
    'unsafe web link': {...reservation, 'url': 'javascript:alert(1)'},
    'dial command': {...reservation, 'phone': '+34;123'},
    'WhatsApp command': {...person, 'whatsapp': '+34;123'},
    'email query injection': {
      ...person,
      'emails': ['a@example.org?bcc=b@example.org'],
    },
    'too many phone rows': {
      ...person,
      'phones': List.filled(4, {'number': '+44 7700 900456'}),
    },
    'too many email rows': {
      ...person,
      'emails': List.filled(4, 'a@example.org'),
    },
    'airport city limit': {
      ...leg,
      'from': {'code': 'XXA', 'city': 'x' * 81},
    },
    'airport terminal limit': {
      ...leg,
      'from': {'code': 'XXA', 'terminal': 'x' * 21},
    },
    'airport gate limit': {
      ...leg,
      'to': {'code': 'XXB', 'gate': 'x' * 21},
    },
  };
  for (final entry in invalid.entries) {
    test('rejects ${entry.key}', () {
      expect(parseUiBlock(jsonEncode(entry.value)), isA<UiBlockInvalid>());
    });
  }
}
