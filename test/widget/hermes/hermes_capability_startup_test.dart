// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  testWidgets('ChatApp starts the capability logger once', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(const ProviderScope(child: ChatApp()));
      await tester.pump();
      final snapshots = logs.where(
        (line) => line.contains('event=ui.hermes_capabilities.observed'),
      );
      expect(snapshots, hasLength(1));
      for (final field in [
        'platform=linux',
        'canPick=true',
        'canSave=true',
        'canShare=false',
        'canRecord=true',
        'viewerAvailable=false',
      ]) {
        expect(snapshots.single, contains(field));
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
