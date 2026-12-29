// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../../core/errors/exceptions.dart';
import '../../../core/utils/markdown_normalizer.dart';
import '../../../core/utils/markdown_plain_text.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import 'chat_preview_fallback.dart';
import 'ui_blocks/ui_blocks_plain_text.dart';

final _reportedPreviewFailures = <Type>{};

/// The chat-list preview of a message: plain text, with TeX math made
/// readable instead of shown as source. A broken renderer cannot hide a chat.
String? chatPreviewText(
  String content, {
  @visibleForTesting String? Function(String)? render,
  void Function(Object)? reportFailure,
}) {
  try {
    return render != null
        ? render(content)
        : markdownPreviewText(
            mathToPreviewText(uiBlocksToPlainText(content, preview: true)),
          );
    // log-hygiene: ignore reportChatPreviewFailure emits chat.preview.degraded; worker reporter returns errors to ConversationListPreviewCache.prepare on the owner isolate.
  } catch (error) {
    (reportFailure ?? reportChatPreviewFailure)(error);
    return chatPreviewFallback(content);
  }
}

/// Worker callers return failures to their UI-isolate owner for diagnostics.
void reportChatPreviewFailure(Object error) {
  // One report per actual type, even when release obfuscation gives several
  // types the same public errorType. Never pass exception text or content.
  if (_reportedPreviewFailures.add(error.runtimeType)) {
    AppLogger.instance.event(
      LogEvents.chatPreviewDegraded,
      fields: {
        'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
      },
      error: error,
    );
  }
}

/// Rewrites the math of [source] as readable plain text and leaves the rest.
///
/// Only spans the chat renderer itself treats as math are touched: `$$…$$`,
/// `\[…\]`, `\(…\)`, and `$…$` under the same currency-safe rule the renderer
/// uses, so `$5 and $10` stays as written. Code is never touched. Inside a
/// span, common commands become their symbols (`\frac{a}{b}` → `a/b`,
/// `^{x}` → `^x`, `\cdot` → `·`); anything unrecognised loses only its
/// backslash and braces.
String mathToPreviewText(String source) {
  if (!source.contains(r'$') && !source.contains(r'\')) return source;
  var text = source;
  for (final pattern in _mathSpans) {
    text = replaceOutsideMarkdownCode(
      text,
      pattern,
      (match) => _texToPlain(match.group(1)!),
    );
  }
  return text;
}

final _mathSpans = [
  RegExp(r'(?<!\\)\$\$([\s\S]+?)(?<!\\)\$\$'),
  RegExp(r'\\\[([\s\S]+?)\\\]'),
  RegExp(r'\\\(([\s\S]+?)\\\)'),
  // The renderer's inline rule: no space inside the delimiters and no digit
  // right after the closing one, which keeps prices as text.
  RegExp(
    r'(?<![\\$])\$(?![\s$])'
    r'([^$\r\n]*?(?:[^$\s]|\\\$))(?<!\\)\$(?![\d$])',
  ),
];

const _symbols = <String, String>{
  'cdot': '·',
  'times': '×',
  'div': '÷',
  'pm': '±',
  'mp': '∓',
  'approx': '≈',
  'neq': '≠',
  'ne': '≠',
  'leq': '≤',
  'le': '≤',
  'geq': '≥',
  'ge': '≥',
  'll': '≪',
  'gg': '≫',
  'equiv': '≡',
  'sim': '~',
  'propto': '∝',
  'infty': '∞',
  'to': '→',
  'rightarrow': '→',
  'leftarrow': '←',
  'Rightarrow': '⇒',
  'implies': '⇒',
  'Leftrightarrow': '⇔',
  'iff': '⇔',
  'in': '∈',
  'notin': '∉',
  'subset': '⊂',
  'subseteq': '⊆',
  'cup': '∪',
  'cap': '∩',
  'forall': '∀',
  'exists': '∃',
  'partial': '∂',
  'nabla': '∇',
  'sum': '∑',
  'prod': '∏',
  'int': '∫',
  'circ': '∘',
  'degree': '°',
  'ldots': '…',
  'cdots': '…',
  'dots': '…',
  'alpha': 'α',
  'beta': 'β',
  'gamma': 'γ',
  'delta': 'δ',
  'epsilon': 'ε',
  'varepsilon': 'ε',
  'zeta': 'ζ',
  'eta': 'η',
  'theta': 'θ',
  'iota': 'ι',
  'kappa': 'κ',
  'lambda': 'λ',
  'mu': 'μ',
  'nu': 'ν',
  'xi': 'ξ',
  'pi': 'π',
  'rho': 'ρ',
  'sigma': 'σ',
  'tau': 'τ',
  'phi': 'φ',
  'varphi': 'φ',
  'chi': 'χ',
  'psi': 'ψ',
  'omega': 'ω',
  'Gamma': 'Γ',
  'Delta': 'Δ',
  'Theta': 'Θ',
  'Lambda': 'Λ',
  'Xi': 'Ξ',
  'Pi': 'Π',
  'Sigma': 'Σ',
  'Phi': 'Φ',
  'Psi': 'Ψ',
  'Omega': 'Ω',
  'quad': ' ',
  'qquad': ' ',
};

// Commands that only size or style their argument; the argument stays.
const _transparent = {
  'left',
  'right',
  'big',
  'Big',
  'bigg',
  'Bigg',
  'displaystyle',
  'textstyle',
};

const _fractions = {'frac', 'dfrac', 'tfrac', 'cfrac'};

final _degree = RegExp(r'\^\s*(?:\\circ|\{\s*\\circ\s*\})');

String _texToPlain(String tex) {
  final out = StringBuffer();
  var i = 0;
  while (i < tex.length) {
    final char = tex[i];
    if (char == r'\') {
      i = _command(tex, i, out);
    } else if (char == '^' && _degree.matchAsPrefix(tex, i) != null) {
      out.write('°');
      i = _degree.matchAsPrefix(tex, i)!.end;
    } else if (char == '^' || char == '_') {
      out.write(char);
      i++;
      if (i < tex.length && tex[i] == '{') {
        final (body, end) = _group(tex, i);
        out.write(_wrap(_texToPlain(body)));
        i = end;
      }
    } else if (char == '{' || char == '}') {
      i++;
    } else if (char == '~') {
      out.write(' ');
      i++;
    } else {
      out.write(char);
      i++;
    }
  }
  return out.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// Writes the command at [start] (a backslash) and returns where it ends.
int _command(String tex, int start, StringBuffer out) {
  final nameEnd = RegExp(r'[A-Za-z]+').matchAsPrefix(tex, start + 1)?.end;
  if (nameEnd == null) {
    // `\{`, `\%`, `\,` and friends: a literal, or a thin space.
    if (start + 1 >= tex.length) return start + 1;
    final next = tex[start + 1];
    out.write(switch (next) {
      ',' || ';' || ':' || ' ' => ' ',
      '!' => '',
      r'\' => ' ',
      _ => next,
    });
    return start + 2;
  }
  final name = tex.substring(start + 1, nameEnd);
  var i = nameEnd;
  if (_fractions.contains(name)) {
    final (numerator, afterNumerator) = _argument(tex, i);
    final (denominator, end) = _argument(tex, afterNumerator);
    out.write(
      '${_wrap(_texToPlain(numerator))}/${_wrap(_texToPlain(denominator))}',
    );
    return end;
  }
  if (name == 'sqrt') {
    var index = '';
    if (i < tex.length && tex[i] == '[') {
      final close = tex.indexOf(']', i);
      if (close > i) {
        index = _texToPlain(tex.substring(i + 1, close));
        i = close + 1;
      }
    }
    final (radicand, end) = _argument(tex, i);
    out.write('$index√${_wrap(_texToPlain(radicand))}');
    return end;
  }
  if (_transparent.contains(name)) {
    // `\left.` is an invisible delimiter.
    return i < tex.length && tex[i] == '.' ? i + 1 : i;
  }
  if (_symbols[name] case final symbol?) {
    out.write(symbol);
    return i;
  }
  // `\log`, `\text{…}`, `\mathbf{…}`, `\hat{x}`: the readable part is the
  // name of a function, or the argument of a styling command.
  if (i < tex.length && tex[i] == '{') return i;
  out.write(name);
  return i;
}

/// The braced group or single character at [start], skipping spaces.
(String, int) _argument(String tex, int start) {
  var i = start;
  while (i < tex.length && tex[i] == ' ') {
    i++;
  }
  if (i >= tex.length) return ('', i);
  if (tex[i] == '{') return _group(tex, i);
  if (tex[i] == r'\') {
    final end = RegExp(r'\\[A-Za-z]+|\\.').matchAsPrefix(tex, i)?.end ?? i + 1;
    return (tex.substring(i, end), end);
  }
  return (tex[i], i + 1);
}

/// The body of the brace group opening at [open], and the index after it.
(String, int) _group(String tex, int open) {
  var depth = 0;
  for (var i = open; i < tex.length; i++) {
    final char = tex[i];
    if (char == r'\') {
      i++;
    } else if (char == '{') {
      depth++;
    } else if (char == '}' && --depth == 0) {
      return (tex.substring(open + 1, i), i + 1);
    }
  }
  return (tex.substring(open + 1), tex.length);
}

// A compound operand keeps its grouping once its braces are gone:
// `\frac{a+b}{2}` reads `(a+b)/2`, `2^{n+1}` reads `2^(n+1)`.
String _wrap(String operand) =>
    operand.length > 1 && RegExp(r'[\s+\-−=<>±·×÷/]').hasMatch(operand)
    ? '($operand)'
    : operand;
