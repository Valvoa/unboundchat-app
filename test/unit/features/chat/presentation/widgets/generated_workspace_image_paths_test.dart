// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/generated_workspace_image.dart';

void main() {
  group('generatedWorkspaceImagePath', () {
    test('accepts the image tools\' folders, absolute or relative', () {
      for (final destination in [
        '/chat/images/call_1-generated-image.png',
        'images/call_1-generated-image.png',
        './images/call_1-generated-image.JPG',
        '/chat/.images/0b6c.webp',
      ]) {
        expect(
          generatedWorkspaceImagePath(destination)?.display,
          startsWith('/chat/'),
          reason: destination,
        );
      }
    });

    test('refuses web, other folders and other files', () {
      for (final destination in [
        'https://example.com/images/a.png',
        'sandbox:/chat/images/a.png',
        '/chat/report.png',
        '/chat/images/notes.md',
        '/project/images/a.png',
        '/home/images/a.png',
        '../images/a.png',
      ]) {
        expect(
          generatedWorkspaceImagePath(destination),
          isNull,
          reason: destination,
        );
      }
    });
  });

  group('inlineGeneratedWorkspaceImages', () {
    test('turns only generated-image links into images', () {
      expect(
        inlineGeneratedWorkspaceImages(
          'Here: [Your lighthouse](/chat/images/a.png). See '
          '[the report](/chat/report.md) and '
          '[a photo](https://example.com/images/b.png).',
        ),
        'Here: ![Your lighthouse](/chat/images/a.png). See '
        '[the report](/chat/report.md) and '
        '[a photo](https://example.com/images/b.png).',
      );
    });

    test('leaves code and existing images alone', () {
      const source = '`[x](/chat/images/a.png)`\n\n![Kept](/chat/images/a.png)';
      expect(
        inlineGeneratedWorkspaceImages(source),
        '`[x](/chat/images/a.png)`\n\n![Kept](/chat/images/a.png)',
      );
    });

    test(
      'makes standalone workspace paths into links without changing code',
      () {
        expect(
          inlineGeneratedWorkspaceImages('Created `/chat/expenses.csv`.'),
          'Created [/chat/expenses.csv](/chat/expenses.csv).',
        );
        expect(
          inlineGeneratedWorkspaceImages('See /chat/expenses.csv.'),
          'See [/chat/expenses.csv](/chat/expenses.csv).',
        );
        const examples = [
          '`cat /chat/expenses.csv`',
          '```sh\ncat /chat/expenses.csv\n```',
          '[CSV](/chat/expenses.csv)',
          '[`/chat/expenses.csv`](/chat/expenses.csv)',
          'https://example.com/chat/expenses.csv',
          '`/chat/../private.csv`',
          '/chat/../private.csv',
        ];
        for (final source in examples) {
          expect(inlineGeneratedWorkspaceImages(source), source);
        }
        final linked = inlineGeneratedWorkspaceImages(
          '`/chat/my expenses.csv`',
        );
        expect(linked, '[/chat/my expenses.csv](/chat/my%20expenses.csv)');
        expect(inlineGeneratedWorkspaceImages(linked), linked);
        expect(
          inlineGeneratedWorkspaceImages('`/chat/quarter (1).csv`'),
          '[/chat/quarter (1).csv](/chat/quarter%20%281%29.csv)',
        );
      },
    );

    test('escaped file link labels remain intact', () {
      const source = r'[Quarter \[1\]](/chat/expenses.csv)';
      expect(inlineGeneratedWorkspaceImages(source), source);
      final linked = inlineGeneratedWorkspaceImages('`/chat/a[b].csv`');
      expect(linked, r'[/chat/a\[b\].csv](/chat/a%5Bb%5D.csv)');
      expect(inlineGeneratedWorkspaceImages(linked), linked);
    });

    test('generatedWorkspaceImageLabel reads the plain description', () {
      expect(
        generatedWorkspaceImageLabel(
          '![**Lighthouse** &amp; sea](/chat/images/a.png)',
          '/chat/images/a.png',
        ),
        'Lighthouse & sea',
      );
      expect(
        generatedWorkspaceImageLabel(
          '![](/chat/images/a.png)',
          '/chat/images/a.png',
        ),
        isNull,
      );
    });
  });
}
