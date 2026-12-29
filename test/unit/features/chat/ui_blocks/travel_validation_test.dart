// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_state.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_blocks_plain_text.dart';

UiBlock _parse(Map<String, dynamic> map) => parseUiBlock(jsonEncode(map));
void _reject(Map<String, dynamic> map, UiBlockInvalidReason reason) {
  final source = jsonEncode(map);
  final block = parseUiBlock(source);
  expect(block, isA<UiBlockInvalid>());
  expect((block as UiBlockInvalid).reason, reason);
  expect(block.source, source);
}

Map<String, dynamic> _weather([Map<String, dynamic> extra = const {}]) => {
  'type': 'weather',
  'location': 'Demo Haven',
  'now': {'temp': 24, 'condition': 'clear'},
  ...extra,
};
void main() {
  test(
    'place bounds and unknown or malformed facts stay a visible fallback',
    () {
      _reject({'type': 'place'}, UiBlockInvalidReason.missingField);
      _reject({'type': 'place', 'name': ''}, UiBlockInvalidReason.outOfRange);
      for (final facts in [
        {'rating': -0.1},
        {'rating': 5.1},
        {'reviews': -1},
        {'reviews': 1.5},
        {'price': '€€€€€'},
        {'lat': 91, 'lng': 0},
        {'lat': 0, 'lng': 181},
        {
          'open': {'now': true, 'until': '24:00'},
        },
        {
          'open': {'now': false, 'until': '10:00'},
        },
        {'phone': 'tel:123?body=x'},
        {'website': 'javascript:alert(1)'},
        {'image': 'file:///home/photo.png'},
        {'image': 'https://user:pass@example.org/a'},
      ]) {
        _reject({
          'type': 'place',
          'name': 'A',
          ...facts,
        }, UiBlockInvalidReason.outOfRange);
      }
      _reject({
        'type': 'place',
        'name': 'A',
        'lat': 12,
      }, UiBlockInvalidReason.missingField);
      _reject({
        'type': 'place',
        'name': 'A',
        'open': {},
      }, UiBlockInvalidReason.missingField);
      _reject({
        'type': 'place',
        'name': 'A',
        'open': {'now': 'true'},
      }, UiBlockInvalidReason.wrongType);
      for (final rating in [0, 5]) {
        expect(
          _parse({
            'type': 'place',
            'name': 'A',
            'rating': rating,
            'price': '€€€€',
            'reviews': 0,
          }),
          isA<UiPlaceBlock>(),
        );
      }
    },
  );
  test('phone numbers must contain a real dial destination', () {
    _reject({
      'type': 'place',
      'name': 'A',
      'phone': '---',
    }, UiBlockInvalidReason.outOfRange);
  });
  test('place plain text keeps all known facts, links and contact data', () {
    final source = jsonEncode({
      'type': 'place',
      'name': 'La Prueba',
      'category': 'Tapas',
      'rating': 4.4,
      'reviews': 820,
      'price': '€€',
      'open': {'now': true, 'until': '23:30'},
      'distance': '12 min walk',
      'address': 'Demo Haven',
      'phone': '+1 202 555 0147',
      'website': 'https://example.org',
      'image': 'https://example.org/photo.jpg',
      'lat': 30.12,
      'lng': -40.56,
    });
    final plain = uiBlocksToPlainText(
      '```ui\n$source\n```',
      style: UiPlainTextStyle.plain,
    );
    for (final fact in [
      'La Prueba',
      'Tapas',
      '4.4',
      '820',
      '€€',
      '23:30',
      '12 min walk',
      'Demo Haven',
      '+1 202 555 0147',
      'https://example.org',
      '30.12',
      '-40.56',
      'photo.jpg',
    ]) {
      expect(plain, contains(fact));
    }
  });
  test('places enforces 2–10 and bounds local saved expansion', () {
    Map<String, dynamic> places(int n) => {
      'type': 'places',
      'items': List.generate(n, (i) => {'name': 'Stop $i'}),
    };
    _reject({'type': 'places'}, UiBlockInvalidReason.missingField);
    _reject(places(1), UiBlockInvalidReason.outOfRange);
    _reject(places(11), UiBlockInvalidReason.tooMany);
    for (final n in [2, 10]) {
      expect(_parse(places(n)), isA<UiPlacesBlock>());
    }
    final block = _parse(places(2));
    final state = UiBlockState.validate(block, {
      'expanded': [1, 1, -1, 2, '0'],
      'unknown': true,
    });
    expect(state, {
      'expanded': [1],
    });
    final encoded = UiBlockState.merge(null, 'places', state);
    expect(
      UiBlockState.validate(block, UiBlockState.decode(encoded)['places']),
      state,
    );
  });
  test(
    'dayplan validates items and between-item legs, keeps travel and costs',
    () {
      Map<String, dynamic> plan(int n) => {
        'type': 'dayplan',
        'items': List.generate(n, (i) => {'time': '09:00', 'title': 'Stop $i'}),
      };
      _reject(plan(0), UiBlockInvalidReason.outOfRange);
      _reject(plan(16), UiBlockInvalidReason.tooMany);
      _reject({
        'type': 'dayplan',
        'items': [
          {'title': 'Stop'},
        ],
      }, UiBlockInvalidReason.missingField);
      _reject({
        ...plan(1),
        'legs': [
          {'mode': 'walk', 'duration': '5 min'},
        ],
      }, UiBlockInvalidReason.tooMany);
      _reject({
        ...plan(2),
        'legs': [
          {'mode': 'plane', 'duration': '5 min'},
        ],
      }, UiBlockInvalidReason.outOfRange);
      expect(_parse(plan(15)), isA<UiDayplanBlock>());
      for (final mode in UiTravelMode.values) {
        final source = jsonEncode({
          ...plan(3),
          'legs': [
            null,
            {'mode': mode.name, 'duration': '40 min', 'note': 'XX-00'},
          ],
        });
        final text = uiBlocksToPlainText('```ui\n$source\n```');
        expect(text, contains('${mode.name} · 40 min · XX-00'));
        expect(text, contains('09:00 · Stop 2'));
      }
    },
  );
  test(
    'weather bounds arrays, conditions, units, probabilities and min/max',
    () {
      _reject({
        'type': 'weather',
        'location': 'A',
      }, UiBlockInvalidReason.missingField);
      _reject(
        _weather({
          'now': {'condition': 'clear'},
        }),
        UiBlockInvalidReason.missingField,
      );
      _reject(
        _weather({
          'now': {'temp': 24, 'condition': 'sunny'},
        }),
        UiBlockInvalidReason.outOfRange,
      );
      _reject(_weather({'unit': 'K'}), UiBlockInvalidReason.outOfRange);
      _reject(
        _weather({
          'hourly': List.filled(25, {
            'time': '20',
            'temp': 22,
            'condition': 'clear',
          }),
        }),
        UiBlockInvalidReason.tooMany,
      );
      _reject(
        _weather({
          'daily': List.filled(8, {
            'day': 'Sun',
            'min': 18,
            'max': 25,
            'condition': 'clear',
          }),
        }),
        UiBlockInvalidReason.tooMany,
      );
      _reject(
        _weather({
          'daily': [
            {'day': 'Sun', 'min': 26, 'max': 25, 'condition': 'clear'},
          ],
        }),
        UiBlockInvalidReason.outOfRange,
      );
      for (final precip in [-1, 101]) {
        _reject(
          _weather({
            'hourly': [
              {
                'time': '20',
                'temp': 22,
                'condition': 'clear',
                'precip': precip,
              },
            ],
          }),
          UiBlockInvalidReason.outOfRange,
        );
      }
      for (final condition in UiWeatherCondition.values) {
        final block =
            _parse(
                  _weather({
                    'unit': 'F',
                    'now': {'temp': 75, 'condition': condition.code},
                  }),
                )
                as UiWeatherBlock;
        expect(block.now.condition, condition);
        expect(block.unit, 'F');
      }
      expect((_parse(_weather()) as UiWeatherBlock).unit, 'C');
      expect(
        _parse(
          _weather({
            'hourly': List.filled(24, {
              'time': '20',
              'temp': 22,
              'condition': 'clear',
            }),
            'daily': List.filled(7, {
              'day': 'Sun',
              'min': 18,
              'max': 25,
              'condition': 'clear',
            }),
          }),
        ),
        isA<UiWeatherBlock>(),
      );
    },
  );
  test(
    'daily bars share the week range, including a constant-temperature week',
    () {
      final block =
          _parse(
                _weather({
                  'daily': [
                    {'day': 'Sun', 'min': 10, 'max': 20, 'condition': 'clear'},
                    {
                      'day': 'Mon',
                      'min': 15,
                      'max': 30,
                      'condition': 'rain',
                      'precip': 60,
                    },
                  ],
                }),
              )
              as UiWeatherBlock;
      expect(block.dayRange(block.daily[0]), (start: 0.0, width: 0.5));
      expect(block.dayRange(block.daily[1]), (start: 0.25, width: 0.75));
      final constant =
          _parse(
                _weather({
                  'daily': [
                    {'day': 'Sun', 'min': 18, 'max': 18, 'condition': 'clear'},
                  ],
                }),
              )
              as UiWeatherBlock;
      expect(constant.dayRange(constant.daily.single), (
        start: 0.0,
        width: 1.0,
      ));
      final text = uiBlocksToPlainText(
        '```ui\n${jsonEncode(_weather({
          'source': 'Demo Met',
          'now': {'temp': 24, 'condition': 'clear', 'wind': '18 km/h', 'feels': 25},
          'hourly': [
            {'time': '20:00', 'temp': 22, 'condition': 'partly', 'precip': 10},
          ],
          'daily': [
            {'day': 'Sun', 'min': 18, 'max': 25, 'condition': 'clear', 'precip': 0},
          ],
        }))}\n```',
      );
      for (final fact in [
        'Demo Met',
        '24°C',
        '18 km/h',
        '25°C',
        '20:00',
        '22°C',
        '10%',
        'Sun',
        '18–25°C',
        '0%',
      ]) {
        expect(text, contains(fact));
      }
    },
  );
}
