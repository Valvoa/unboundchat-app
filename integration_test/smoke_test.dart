// SPDX-License-Identifier: MIT
// Integration smoke pack — runs against the real built app on a target
// platform (Windows desktop by default). Designed to catch native
// plugin / DB / secure-storage breakage that widget tests cannot see.
//
// Run with:
//   flutter test integration_test/smoke_test.dart -d windows --reporter json
//
// Three tests, intentionally tiny — these are infrastructure checks,
// not feature checks. Feature behaviour is the scenario suite's job.

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:unboundchat/core/database/database.dart';

import 'diagnostic_package_guard.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(requireDiagnosticPackage);

  testWidgets('smoke: minimal app pumps without exception', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: Center(child: Text('smoke'))),
      ),
    );
    expect(find.text('smoke'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('smoke: navigation push and pop completes', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) => Scaffold(
            body: Center(
              child: ElevatedButton(
                onPressed: () => Navigator.of(ctx).push(
                  MaterialPageRoute<void>(
                    builder: (_) =>
                        const Scaffold(body: Center(child: Text('next'))),
                  ),
                ),
                child: const Text('go'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('next'), findsOneWidget);

    final NavigatorState nav = tester.state(find.byType(Navigator));
    nav.pop();
    await tester.pumpAndSettle();
    expect(find.text('go'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('smoke: Drift schema opens on the real platform', (tester) async {
    // Verifies the real native sqlite3 binding works on this platform.
    // `NativeDatabase.memory()` still goes through the device's native
    // SQLite library, so a load failure on Windows/Android/iOS will
    // surface here even though the database itself is in memory.
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    try {
      // Probe the schema: a SELECT against any generated table
      // confirms migrations ran and column types are valid.
      final folders = await db.select(db.folders).get();
      expect(folders, isEmpty);
    } finally {
      await db.close();
    }
  });
}
