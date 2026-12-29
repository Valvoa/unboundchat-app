// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/device_management_section.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';

const _fullIdentifier =
    '52b34c90-7b73-5dd1-95d9-16ba3a529ba8-extra-long-identifier'
    '@anon.unboundchat.app';

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets(
    'Cloud Sync copy action copies the full ellipsized identifier accessibly',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final platformCalls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          platformCalls.add(call);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: SizedBox(
              width: 360,
              child: DeviceManagementSection(
                userEmail: _fullIdentifier,
                onSignOut: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final l10n = lookupAppLocalizations(const Locale('en'));
      final identifierText = tester.widget<Text>(find.text(_fullIdentifier));
      expect(identifierText.maxLines, 1);
      expect(identifierText.overflow, TextOverflow.ellipsis);

      final copyAction = find.byKey(const ValueKey('sync-account-email-copy'));
      expect(copyAction, findsOneWidget);
      expect(tester.getSize(copyAction), const Size(44, 44));
      final semanticsData = tester.getSemantics(copyAction).getSemanticsData();
      expect(semanticsData.label, l10n.anonEmailCopyButton);
      expect(semanticsData.hasAction(SemanticsAction.tap), isTrue);

      await tester.tap(copyAction);
      await tester.pump();

      final clipboardCall = platformCalls.singleWhere(
        (call) => call.method == 'Clipboard.setData',
      );
      expect(clipboardCall.arguments, {'text': _fullIdentifier});
      expect(find.text(l10n.anonEmailCopiedSnackbar), findsOneWidget);
      await tester.pumpAndSettle();
      semantics.dispose();
    },
  );
}
