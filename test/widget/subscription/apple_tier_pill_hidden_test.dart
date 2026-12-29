// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_page_head.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets('iOS BYOK tier pill stays hidden', (tester) async {
    AppConfig.debugApplePureByokOverride = true;
    addTearDown(() => AppConfig.debugApplePureByokOverride = null);
    await tester.pumpWidget(
      createTestApp(
        overrides: [effectiveProProvider.overrideWithValue(false)],
        child: const Scaffold(body: ConversationsPageHead()),
      ),
    );
    expect(find.text('PRO'), findsNothing);
    expect(find.text('FREE'), findsNothing);
  });
}
