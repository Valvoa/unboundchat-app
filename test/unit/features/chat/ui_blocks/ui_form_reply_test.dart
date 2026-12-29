// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_form_reply.dart';

String reply(UiFormBlock block, Map<String, Object?> values) =>
    composeUiFormReply(block, values, yesLabel: 'Da', noLabel: 'Ne');
void main() {
  final block = UiFormBlock(
    title: 'Your plan',
    fields: [
      UiFormField(
        id: 'name',
        label: 'Name',
        kind: UiFormFieldKind.text,
        isRequired: true,
      ),
      UiFormField(
        id: 'amount',
        label: 'Amount',
        kind: UiFormFieldKind.number,
        min: 0,
        max: 10,
        unit: 'kg',
      ),
      UiFormField(id: 'extra', label: 'Extra', kind: UiFormFieldKind.toggle),
      UiFormField(id: 'note', label: 'Note', kind: UiFormFieldKind.text),
    ],
  );
  test('one reply has title, field order, units and localized booleans', () {
    expect(
      reply(block, {
        'name': ' Ada ',
        'amount': '2.0',
        'extra': false,
        'note': '  ',
      }),
      'Your plan\nName: Ada\nAmount: 2 kg\nExtra: Ne',
    );
    expect(
      reply(block, {'name': 'Ada', 'amount': 2.5, 'extra': true}),
      'Your plan\nName: Ada\nAmount: 2.5 kg\nExtra: Da',
    );
  });
  test(
    'comma edits validate and replies keep machine-readable dot decimals',
    () {
      for (final text in ['1,5', '1.5', '\u00a01,5\u202f', ',5']) {
        final values = {'name': 'Ada', 'amount': text};
        expect(isUiFormComplete(block, values), isTrue, reason: text);
        expect(
          reply(block, values),
          'Your plan\nName: Ada\nAmount: ${text == ',5' ? '0.5' : '1.5'} kg',
        );
      }
      for (final text in ['10,5', '1.234,5', '1 000,5', '1,']) {
        expect(
          isUiFormComplete(block, {'name': 'Ada', 'amount': text}),
          isFalse,
        );
      }
    },
  );
  test('missing fields use defaults; explicit null clears defaults', () {
    final withDefault = UiFormBlock(
      fields: [
        UiFormField(
          id: 'x',
          label: 'X',
          kind: UiFormFieldKind.number,
          defaultValue: 3.0,
        ),
      ],
    );
    expect(reply(withDefault, {}), 'X: 3');
    expect(reply(withDefault, {'x': null}), '');
    expect(reply(withDefault, {'x': -0.0}), 'X: 0');
    expect(reply(withDefault, {'x': '1e2'}), 'X: 100');
  });
  test('required fields must be filled; false and zero are filled values', () {
    expect(isUiFormComplete(block, {}), isFalse);
    expect(isUiFormComplete(block, {'name': ' '}), isFalse);
    expect(
      isUiFormComplete(block, {'name': 'A', 'amount': 0, 'extra': false}),
      isTrue,
    );
    final toggle = UiFormBlock(
      fields: [
        UiFormField(
          id: 'x',
          label: 'X',
          kind: UiFormFieldKind.toggle,
          isRequired: true,
        ),
      ],
    );
    expect(isUiFormComplete(toggle, {'x': false}), isTrue);
    expect(isUiFormComplete(toggle, {}), isFalse);
    expect(isUiFormComplete(toggle, {'x': 'false'}), isFalse);
  });
  test('numbers must parse, be finite, and fit inclusive bounds', () {
    for (final value in ['oops', 'NaN', 'Infinity', '1e999', -1, 11, true]) {
      expect(isUiFormComplete(block, {'name': 'A', 'amount': value}), isFalse);
    }
    for (final value in [0, 10, ' 2.5 ', '', null]) {
      expect(isUiFormComplete(block, {'name': 'A', 'amount': value}), isTrue);
    }
  });
  test('select validates membership and slider checks bounds', () {
    final other = UiFormBlock(
      fields: [
        UiFormField(
          id: 's',
          label: 'Select',
          kind: UiFormFieldKind.select,
          options: const ['a', 'b'],
          isRequired: true,
        ),
        UiFormField(
          id: 'n',
          label: 'Slider',
          kind: UiFormFieldKind.slider,
          min: 1,
          max: 2,
          defaultValue: 1,
        ),
      ],
    );
    expect(isUiFormComplete(other, {'s': 'b'}), isTrue);
    expect(reply(other, {'s': 'b'}), 'Select: b\nSlider: 1');
    expect(isUiFormComplete(other, {'s': 'c'}), isFalse);
    expect(isUiFormComplete(other, {'s': 1}), isFalse);
    expect(isUiFormComplete(other, {'s': 'a', 'n': 3}), isFalse);
    expect(isUiFormComplete(block, {'name': 4}), isFalse);
  });
}
