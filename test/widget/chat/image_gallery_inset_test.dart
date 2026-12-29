// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/chat/presentation/screens/image_gallery_screen.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('gallery indicator offset includes the bottom view inset', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);

    const images = [
      Attachment(
        id: 1,
        messageId: 1,
        filePath: '/tmp/gallery-one.png',
        fileName: 'gallery-one.png',
        type: AttachmentType.image,
        fileSize: 1,
      ),
      Attachment(
        id: 2,
        messageId: 1,
        filePath: '/tmp/gallery-two.png',
        fileName: 'gallery-two.png',
        type: AttachmentType.image,
        fileSize: 1,
      ),
    ];

    Widget subject(double bottomInset) {
      return createTestApp(
        overrides: [
          ...overrides,
          conversationImagesProvider(
            1,
          ).overrideWithValue(const AsyncData(images)),
        ],
        child: MediaQuery(
          data: MediaQueryData(
            viewPadding: EdgeInsets.only(bottom: bottomInset),
          ),
          child: ImageGalleryScreen(
            key: ValueKey(bottomInset),
            conversationId: 1,
          ),
        ),
      );
    }

    Finder indicatorPositioned() => find.ancestor(
      of: find.text('1 / 2'),
      matching: find.byType(Positioned),
    );

    await tester.pumpWidget(subject(0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('gallery-one.png'));
    await tester.pumpAndSettle();
    final withoutInset = tester
        .widget<Positioned>(indicatorPositioned())
        .bottom;

    await tester.pumpWidget(subject(48));
    await tester.pumpAndSettle();
    await tester.tap(find.text('gallery-one.png'));
    await tester.pumpAndSettle();
    final withInset = tester.widget<Positioned>(indicatorPositioned()).bottom;

    expect(withoutInset, 32);
    expect(withInset, 80);
    expect(withInset! - withoutInset!, 48);
    await tester.tap(find.byIcon(AppIcons.gridView));
    await tester.pumpAndSettle();
    expect(find.text('gallery-one.png'), findsOneWidget);
  });
}
