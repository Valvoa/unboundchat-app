// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_geometry.dart';

void main() {
  testWidgets('two mounted row copies keep independent geometry', (
    tester,
  ) async {
    final registry = MessageGeometryRegistry();
    Widget rows({bool first = true, bool second = true}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Column(
        children: [
          if (first)
            MessageGeometry(
              key: const ValueKey('first'),
              registry: registry,
              id: 1,
              child: const SizedBox(width: 40, height: 20),
            ),
          if (second)
            MessageGeometry(
              key: const ValueKey('second'),
              registry: registry,
              id: 1,
              child: const SizedBox(width: 60, height: 30),
            ),
        ],
      ),
    );
    await tester.pumpWidget(rows());
    expect(tester.takeException(), isNull);
    expect(registry.rectOf(1)?.size, const Size(60, 30));
    await tester.pumpWidget(rows(second: false));
    expect(registry.rectOf(1)?.size, const Size(40, 20));
    await tester.pumpWidget(rows());
    await tester.pumpWidget(rows(first: false));
    expect(registry.rectOf(1)?.size, const Size(60, 30));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(registry.rectOf(1), isNull);
  });

  testWidgets(
    'reused row moves its measurement to the current registry and id',
    (tester) async {
      final first = MessageGeometryRegistry();
      final second = MessageGeometryRegistry();
      Widget row(MessageGeometryRegistry registry, int id) => Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: MessageGeometry(
            registry: registry,
            id: id,
            child: const SizedBox(width: 40, height: 20),
          ),
        ),
      );
      await tester.pumpWidget(row(first, 1));
      expect(first.rectOf(1), isNotNull);
      await tester.pumpWidget(row(second, 2));
      expect(first.rectOf(1), isNull);
      expect(second.rectOf(2), isNotNull);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(second.rectOf(2), isNull);
    },
  );
}
