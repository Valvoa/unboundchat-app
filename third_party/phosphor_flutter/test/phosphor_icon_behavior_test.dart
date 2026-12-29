import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

void main() {
  test('regular and duotone style dispatch preserves flattened metadata', () {
    final regular = PhosphorIcons.notePencil();
    final duotone = PhosphorIcons.notePencil(PhosphorIconsStyle.duotone);

    expect(regular, same(PhosphorIconsRegular.notePencil));
    expect(regular.codePoint, 0xe34c);
    expect(regular.fontFamily, 'PhosphorRegular');
    expect(regular.fontPackage, 'phosphor_flutter');

    expect(duotone, same(PhosphorIconsDuotone.notePencil));
    expect(duotone.codePoint, 0xe34d);
    expect(duotone.fontFamily, 'PhosphorDuotone');
    expect(duotone.fontPackage, 'phosphor_flutter');
    expect(duotone, isA<IconData>());
  });

  testWidgets('duotone PhosphorIcon keeps the vendored single-layer behavior', (
    tester,
  ) async {
    final duotone = PhosphorIcons.notePencil(PhosphorIconsStyle.duotone);

    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: PhosphorIcon(
          duotone,
          duotoneSecondaryOpacity: 0.4,
          duotoneSecondaryColor: Colors.blue,
        ),
      ),
    );

    final icon = tester.widget<PhosphorIcon>(find.byType(PhosphorIcon));
    expect(icon.icon, same(duotone));
    expect(icon.duotoneSecondaryOpacity, 0.4);
    expect(icon.duotoneSecondaryColor, Colors.blue);
    expect(find.byType(Stack), findsNothing);
    expect(find.byType(RichText), findsOneWidget);
  });
}
