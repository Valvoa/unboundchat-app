// SPDX-License-Identifier: MIT
import 'dart:math' as math;

/// A compile failure; source text is never executed as Dart.
enum UiFormulaError {
  tooLong,
  tooManyTokens,
  tooDeep,
  syntax,
  unknownIdentifier,
  unknownFunction,
  wrongArity,
}

/// Exactly one of [expression] and [error] is present.
final class UiFormulaCompileResult {
  const UiFormulaCompileResult._(this.expression, this.error);
  final UiFormula? expression;
  final UiFormulaError? error;
  bool get isSuccess => expression != null;
}

/// An immutable expression tree compiled once for repeated local evaluation.
final class UiFormula {
  const UiFormula._(this._root);
  final _Node _root;

  /// Missing inputs, invalid arithmetic, and non-finite results become NaN.
  double evaluate(Map<String, double> vars) {
    final result = _root.evaluate(vars);
    return result.isFinite ? result : double.nan;
  }
}

/// Compiles bounded arithmetic, allowing only the declared input identifiers.
UiFormulaCompileResult compileUiFormula(
  String source, {
  required Set<String> inputIds,
}) {
  if (source.length > 200) {
    return const UiFormulaCompileResult._(null, UiFormulaError.tooLong);
  }
  try {
    final parser = _Parser(source, inputIds);
    final root = parser.expression();
    if (parser.current != '') throw UiFormulaError.syntax;
    return UiFormulaCompileResult._(UiFormula._(root), null);
    // log-hygiene: ignore compile errors become UiBlockInvalid and a visible raw-source fallback in the UI block renderer
  } on UiFormulaError catch (error) {
    return UiFormulaCompileResult._(null, error);
  }
}

sealed class _Node {
  const _Node();
  double evaluate(Map<String, double> vars);
}

final class _Number extends _Node {
  const _Number(this.value);
  final double value;
  @override
  double evaluate(Map<String, double> vars) => value;
}

final class _Variable extends _Node {
  const _Variable(this.id);
  final String id;
  @override
  double evaluate(Map<String, double> vars) {
    final value = vars[id];
    return value != null && value.isFinite ? value : double.nan;
  }
}

final class _Operation extends _Node {
  const _Operation(this.op, this.args);
  final String op;
  final List<_Node> args;
  @override
  double evaluate(Map<String, double> vars) {
    final values = args.map((arg) => arg.evaluate(vars)).toList();
    if (values.any((value) => !value.isFinite)) return double.nan;
    final a = values.first;
    final b = values.length > 1 ? values[1] : 0.0;
    final result = switch (op) {
      '+' => a + b,
      '-' => a - b,
      '*' => a * b,
      '/' => b == 0 ? double.nan : a / b,
      '%' => b == 0 ? double.nan : a % b,
      '^' || 'pow' => math.pow(a, b).toDouble(),
      'negate' => -a,
      'min' => values.reduce(math.min),
      'max' => values.reduce(math.max),
      'abs' => a.abs(),
      'sqrt' => math.sqrt(a),
      'floor' => a.floorToDouble(),
      'ceil' => a.ceilToDouble(),
      'round' => _round(a, b),
      _ => double.nan,
    };
    return result.isFinite ? result : double.nan;
  }
}

double _round(double value, double digits) {
  if (digits != digits.truncateToDouble()) return double.nan;
  final scale = math.pow(10, digits).toDouble();
  final scaled = value * scale;
  if (!scale.isFinite || scale == 0 || !scaled.isFinite) return double.nan;
  return scaled.roundToDouble() / scale;
}

final _number = RegExp(r'(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)');
final _identifier = RegExp(r'[a-z][a-z0-9_]*');

final class _Parser {
  _Parser(String source, this.ids) {
    var offset = 0;
    while (offset < source.length) {
      final char = source[offset];
      if (char.trim().isEmpty) {
        offset++;
        continue;
      }
      final match =
          _number.matchAsPrefix(source, offset) ??
          _identifier.matchAsPrefix(source, offset);
      if (match != null) {
        tokens.add(match[0]!);
        offset = match.end;
      } else if ('+-*/^%(),'.contains(char)) {
        tokens.add(char);
        offset++;
      } else {
        throw UiFormulaError.syntax;
      }
      if (tokens.length > 200) throw UiFormulaError.tooManyTokens;
    }
  }
  final Set<String> ids;
  final List<String> tokens = [];
  var position = 0;
  var depth = 0;
  String get current => position < tokens.length ? tokens[position] : '';
  bool take(String token) {
    if (current != token) return false;
    position++;
    return true;
  }

  _Node nested(_Node Function() parse) {
    depth++;
    if (depth > 32) throw UiFormulaError.tooDeep;
    final result = parse();
    depth--;
    return result;
  }

  _Node expression() {
    var result = product();
    while (current == '+' || current == '-') {
      final op = tokens[position++];
      result = _Operation(op, [result, product()]);
    }
    return result;
  }

  _Node product() {
    var result = unary();
    while (current == '*' || current == '/' || current == '%') {
      final op = tokens[position++];
      result = _Operation(op, [result, unary()]);
    }
    return result;
  }

  _Node unary() {
    if (take('-')) return _Operation('negate', [nested(unary)]);
    return power();
  }

  _Node power() {
    final left = primary();
    return take('^') ? _Operation('^', [left, nested(unary)]) : left;
  }

  _Node primary() {
    if (take('(')) {
      final result = nested(expression);
      if (!take(')')) throw UiFormulaError.syntax;
      return result;
    }
    final token = current;
    if (token.isEmpty) throw UiFormulaError.syntax;
    position++;
    final number = double.tryParse(token);
    if (number != null) {
      if (!number.isFinite) throw UiFormulaError.syntax;
      return _Number(number);
    }
    if (!_identifier.hasMatch(token)) throw UiFormulaError.syntax;
    if (!take('(')) {
      if (!ids.contains(token)) throw UiFormulaError.unknownIdentifier;
      return _Variable(token);
    }
    if (!const {
      'min',
      'max',
      'round',
      'floor',
      'ceil',
      'abs',
      'sqrt',
      'pow',
    }.contains(token)) {
      throw UiFormulaError.unknownFunction;
    }
    final args = <_Node>[];
    if (!take(')')) {
      do {
        args.add(nested(expression));
      } while (take(','));
      if (!take(')')) throw UiFormulaError.syntax;
    }
    final valid = switch (token) {
      'min' || 'max' => args.length >= 2,
      'round' => args.length == 1 || args.length == 2,
      'pow' => args.length == 2,
      _ => args.length == 1,
    };
    if (!valid) throw UiFormulaError.wrongArity;
    return _Operation(token, List.unmodifiable(args));
  }
}
