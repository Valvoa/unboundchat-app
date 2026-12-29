// SPDX-License-Identifier: MIT
import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_formula.dart';

UiFormulaCompileResult compile(String text) =>
    compileUiFormula(text, inputIds: {'x', 'y'});
double evaluate(String text, [Map<String, double> values = const {}]) {
  final result = compile(text);
  expect(result.error, isNull, reason: text);
  return result.expression!.evaluate(values);
}

void main() {
  test('precedence, associativity, unary minus and decimals', () {
    final cases = <String, double>{
      '1 + 2 * 3': 7,
      '(1 + 2) * 3': 9,
      '8 / 4 / 2': 1,
      '10 - 3 - 2': 5,
      '2^3^2': 512,
      '-2^2': -4,
      '(-2)^2': 4,
      '2^-2': 0.25,
      '--2': 2,
      '2*-3': -6,
      '-2^-2': -0.25,
      '10 % 3': 1,
      '-5 % 3': 1,
      '.5 + 1.25': 1.75,
      '2.': 2,
      '2^3*4': 32,
    };
    for (final entry in cases.entries) {
      expect(evaluate(entry.key), entry.value, reason: entry.key);
    }
    expect(evaluate('x * y + 1', {'x': 2, 'y': 3}), 7);
  });
  test('every function including variadic min/max and round digits', () {
    final cases = <String, double>{
      'min(4,2,9,-1)': -1,
      'max(4,2,9,-1)': 9,
      'round(1.6)': 2,
      'round(1.236,2)': 1.24,
      'round(123,-1)': 120,
      'round(-1.5)': -2,
      'floor(-1.2)': -2,
      'ceil(-1.2)': -1,
      'abs(-3)': 3,
      'sqrt(9)': 3,
      'pow(2,3)': 8,
      'max(min(1,2),sqrt(9))': 3,
    };
    for (final entry in cases.entries) {
      expect(
        evaluate(entry.key),
        closeTo(entry.value, 1e-12),
        reason: entry.key,
      );
    }
  });
  test(
    'runtime problems return NaN and propagate through outer operations',
    () {
      for (final expression in [
        '1/0',
        '0/0',
        '2%0',
        'sqrt(-1)',
        'pow(-1,.5)',
        '10^999',
        'round(1,999)',
        'round(1,-999)',
        'round(1,1.5)',
        'x + 1',
        'min(1,1/0)',
        '(1/0)^0',
        '0^-1',
      ]) {
        expect(evaluate(expression).isNaN, isTrue, reason: expression);
      }
      for (final number in [
        double.nan,
        double.infinity,
        double.negativeInfinity,
      ]) {
        expect(evaluate('x', {'x': number}).isNaN, isTrue);
      }
      expect(evaluate('floor(x)', {'x': 1e308}), 1e308);
      expect(evaluate('round(x)', {'x': 1e308}), 1e308);
    },
  );
  test('unknown names, syntax, and arity yield compile errors', () {
    expect(compile('mystery(1)').error, UiFormulaError.unknownFunction);
    expect(compile('missing + 1').error, UiFormulaError.unknownIdentifier);
    for (final expression in [
      '',
      ' ',
      '1+',
      '()',
      '1 2',
      '1e3',
      'x.y',
      '+1',
      '2**3',
      '1,2',
      '(1',
      '1)',
      'abs(1,)',
      '2(3)',
      '1..2',
    ]) {
      expect(compile(expression).isSuccess, isFalse, reason: expression);
    }
    for (final expression in [
      'min(1)',
      'max()',
      'round()',
      'round(1,2,3)',
      'floor(1,2)',
      'ceil()',
      'sqrt(1,2)',
      'abs()',
      'pow(2)',
    ]) {
      expect(
        compile(expression).error,
        UiFormulaError.wrongArity,
        reason: expression,
      );
    }
  });
  test('length, nesting and token caps reject without throwing', () {
    expect(compile("1${' ' * 199}").isSuccess, isTrue);
    expect(compile("1${' ' * 200}").error, UiFormulaError.tooLong);
    expect(compile("${'(' * 32}1${')' * 32}").isSuccess, isTrue);
    expect(compile("${'(' * 33}1${')' * 33}").error, UiFormulaError.tooDeep);
    expect(compile('-' * 32 + '1').isSuccess, isTrue);
    expect(compile('-' * 33 + '1').error, UiFormulaError.tooDeep);
    expect(
      compile(List.filled(34, '1').join('^')).error,
      UiFormulaError.tooDeep,
    );
    // Every token needs at least one character. A 201-token formula also
    // exceeds the length cap, which deliberately rejects it first.
    expect(compile("-${List.filled(100, '1').join('+')}").isSuccess, isTrue);
    expect(compile(List.filled(101, '1').join('+')).isSuccess, isFalse);
  });
  test('fixed-seed arbitrary formula text never escapes the public API', () {
    final random = Random(801);
    const alphabet = '012xy+-*/^%()., sqrt';
    for (var i = 0; i < 1000; i++) {
      final source = List.generate(
        random.nextInt(201),
        (_) => alphabet[random.nextInt(alphabet.length)],
      ).join();
      final result = compile(source);
      if (result.expression != null) {
        expect(
          () => result.expression!.evaluate({'x': 1e308, 'y': 0}),
          returnsNormally,
        );
      } else {
        expect(result.error, isNotNull);
      }
    }
  });
}
