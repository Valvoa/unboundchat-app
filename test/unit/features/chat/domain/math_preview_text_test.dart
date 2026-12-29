// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/math_preview_text.dart';

void main() {
  test('task checkbox cannot throw while removing UI fences', () {
    expect(chatPreviewText('- [x] Done'), '• ☑ Done');
  });

  test('assistant answer with cards, math and tasks keeps its prose', () {
    const answer = r'''Here is the result.

```ui
{"type":"chart","kind":"bar","labels":["Today"],"series":[{"name":"Total","values":[1e999]}]}
```

- [x] Checked $\frac{1}{2}$ of the data.
- [ ] Review the rest.
''';
    expect(
      chatPreviewText(answer),
      'Here is the result. • ☑ Checked 1/2 of the data. • ☐ Review the rest.',
    );
  });

  group('mathToPreviewText', () {
    test('R5 display blocks match native bracket previews', () {
      const dollars = 'Before.\n\$\$\nx^2 + y^2 = z^2\n\$\$\nAfter.';
      const brackets = 'Before.\n\\[\nx^2 + y^2 = z^2\n\\]\nAfter.';
      const expected = 'Before.\nx^2 + y^2 = z^2\nAfter.';
      expect(mathToPreviewText(dollars), expected);
      expect(mathToPreviewText(brackets), expected);
      expect(mathToPreviewText(r'$$x$$'), 'x');
      expect(mathToPreviewText(r'$$x$$ and $$y$$'), 'x and y');
      expect(mathToPreviewText(r'\$\$x\$\$'), r'\$\$x\$\$');
      expect(mathToPreviewText(r'`$$x$$`'), r'`$$x$$`');
    });

    test('unfinished dollar pairs stay literal in previews', () {
      for (final source in [r'$$x$', r'$x$$', r'$$x', r'$$']) {
        expect(mathToPreviewText(source), source);
      }
    });

    test('the phone-check answer reads as plain text', () {
      expect(
        mathToPreviewText(
          r'$3^{200}$ is larger: $\frac{3^{200}}{2^{300}} = (9/8)^{100} '
          r'\approx 130{,}392$, so by roughly 130,000 times.',
        ),
        '3^200 is larger: 3^200/2^300 = (9/8)^100 ≈ 130,392, so by roughly '
        '130,000 times.',
      );
    });

    final cases = <String, String>{
      // Every delimiter the renderer treats as math loses its delimiters.
      r'Area $\pi r^2$ here': 'Area π r^2 here',
      r'Inline \(a \cdot b\) form': 'Inline a · b form',
      r'Display \[x_{i} \times y\] form': 'Display x_i × y form',
      'Block \$\$\\sum_{k=1}^{n} k\$\$ end': 'Block ∑_(k=1)^n k end',
      // Fractions keep the grouping their braces gave them.
      r'$\frac{a}{b}$': 'a/b',
      r'$\dfrac{a+b}{2}$': '(a+b)/2',
      r'$\frac12$': '1/2',
      r'$2^{n+1}$': '2^(n+1)',
      r'$\sqrt{16} = 4$': '√16 = 4',
      r'$\sqrt[3]{x+1}$': '3√(x+1)',
      // Symbols, Greek, spacing, styling and sizing commands.
      r'$\alpha \leq \beta \neq \infty$': 'α ≤ β ≠ ∞',
      r'$90^\circ$ and $45^{\circ}$': '90° and 45°',
      r'$\text{speed} = \mathbf{v}\,\mathrm{m/s}$': 'speed = v m/s',
      r'$\left( \frac{1}{2} \right)$': '( 1/2 )',
      r'$\log x + \sin\theta$': 'log x + sinθ',
      r'$\hat{x} \pm \overline{y}$': 'x ± y',
      r'$50\%$ off': '50% off',
      r'$\$$': r'$',
    };
    for (final entry in cases.entries) {
      test(entry.key, () {
        expect(mathToPreviewText(entry.key), entry.value);
      });
    }

    test('currency and other dollar signs stay as written', () {
      for (final text in [
        r'It costs $5 and $10.',
        r'Between $5-$10 per month',
        r'Pay $ 20 now and $ 30 later',
        'A lone \$ sign',
      ]) {
        expect(mathToPreviewText(text), text, reason: text);
      }
    });

    test('code is never rewritten', () {
      const fenced = 'Run:\n```\necho \$HOME \$PATH \\frac{a}{b}\n```';
      expect(mathToPreviewText(fenced), fenced);
      const inline = r'Use `$x$` literally, but $x^{2}$ is math.';
      expect(
        mathToPreviewText(inline),
        r'Use `$x$` literally, but x^2 is math.',
      );
    });

    test('text without math is returned unchanged', () {
      const plain = 'Plain **markdown** with a [link](https://example.com).';
      expect(mathToPreviewText(plain), plain);
    });
  });

  test('chatPreviewText is plain, bounded and math-readable', () {
    expect(
      chatPreviewText(r'**Answer:** $\frac{3^{200}}{2^{300}}$ wins'),
      'Answer: 3^200/2^300 wins',
    );
    expect(chatPreviewText('   '), isNull);
  });
}
