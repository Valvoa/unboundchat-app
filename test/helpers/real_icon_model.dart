// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/icon_classifier/conversation_icon_classifier.dart';

/// Join the real asset's worker before entering a widget fixture's fake clock.
/// This keeps icon decisions real without leaving worker deadlines pending.
Future<void> warmRealIconModel() async {
  await TestWidgetsFlutterBinding.instance.runAsync(() async {
    await ConversationIconClassifier.shared.choose(
      '',
      source: IconSource.hermes,
    );
  });
}
