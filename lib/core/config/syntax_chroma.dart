// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'app_chroma.dart';

/// Syntax roles derive from readable semantic inks on the active surface.
extension SyntaxChroma on AppChroma {
  static final _palettes = Expando<_SyntaxPalette>();
  _SyntaxPalette get _syntax => _palettes[this] ??= _SyntaxPalette(this);

  Color get syntaxKeyword => _syntax.keyword;
  Color get syntaxString => _syntax.string;
  Color get syntaxNumber => _syntax.number;
  Color get syntaxComment => textTertiary;
  Color get syntaxFunction => _syntax.function;
  Color get syntaxType => _syntax.type;

  TextStyle syntaxStyle(String? scope, {String? token}) {
    final name = scope ?? '';
    final color = switch (name) {
      'keyword' ||
      'selector-tag' ||
      'name' ||
      'link' ||
      'meta.keyword' ||
      'tag' ||
      'literal' ||
      'meta' => syntaxKeyword,
      'string' ||
      'regexp' ||
      'attr' ||
      'attribute' ||
      'meta.string' ||
      'quote' ||
      'addition' => syntaxString,
      'number' || 'bullet' => syntaxNumber,
      'comment' || 'doctag' => syntaxComment,
      'type' ||
      'error' ||
      'symbol' ||
      'selector-class' ||
      'selector-id' ||
      'selector-attr' ||
      'deletion' => syntaxType,
      'built_in'
          when token != null &&
              (token.endsWith('Error') || token.endsWith('Exception')) =>
        syntaxType,
      'built_in' || 'section' || 'selector-pseudo' => syntaxFunction,
      _ when name.startsWith('title.class') => syntaxType,
      _ when name.startsWith('title') => syntaxFunction,
      _ => textPrimary,
    };
    return TextStyle(
      color: color,
      fontStyle: name == 'comment' || name == 'doctag'
          ? FontStyle.italic
          : FontStyle.normal,
    );
  }
}

// Hue rotation can reduce contrast even when the starting accent is readable.
// Resolve this palette once per immutable theme, rather than once per token.
class _SyntaxPalette {
  _SyntaxPalette(AppChroma c)
    : keyword = _readable(c, Color.lerp(c.accentInk, c.textPrimary, .12)!),
      string = _readable(c, c.success),
      number = _readable(c, c.warning),
      function = _readable(
        c,
        Color.lerp(
          HSLColor.fromColor(c.accentInk).withHue(275).toColor(),
          c.textPrimary,
          .22,
        )!,
      ),
      type = _readable(c, c.danger);

  final Color keyword;
  final Color string;
  final Color number;
  final Color function;
  final Color type;

  static Color _readable(AppChroma c, Color candidate) {
    for (var i = 0; i < 12; i++) {
      if ([c.canvas, c.surface].every(
        (background) => AppChroma.contrastRatio(candidate, background) >= 4.5,
      )) {
        return candidate;
      }
      candidate = Color.lerp(candidate, c.textPrimary, .1)!;
    }
    return c.textPrimary;
  }
}
