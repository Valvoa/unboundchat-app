// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_connection_provider.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/data/repositories/self_hosted_endpoint_repository.dart';
import 'package:unboundchat/features/self_hosted/presentation/screens/edit_endpoint_screen.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/key_field.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/silent_error_log_capture.dart';
import '../_harness/scenario_harness.dart';

class _PendingConnection extends SelfHostedConnectionTester {
  const _PendingConnection(this.result);

  final Completer<ConnectionTestResult> result;

  @override
  Future<ConnectionTestResult> testConnection({
    required String baseUrl,
    required String? apiKey,
    required String endpointId,
    required String endpointName,
  }) => result.future;
}

void main() {
  group('EditEndpointScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash for new endpoint', (tester) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        // No `endpoint` arg → "create new" mode.
        child: const EditEndpointScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'EditEndpointScreen',
      );
    });

    testWidgets('URL scans during a test and editing clears the result', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      final result = Completer<ConnectionTestResult>();
      await pumpScreen(
        tester,
        child: const EditEndpointScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          selfHostedConnectionTesterProvider.overrideWithValue(
            _PendingConnection(result),
          ),
        ],
      );
      await tester.enterText(find.byType(TextFormField).first, 'Local');
      final url = find.descendant(
        of: find.byType(KeyField),
        matching: find.byType(TextField),
      );
      await tester.enterText(url, 'http://127.0.0.1:11434/v1');
      await tester.tap(find.text('Test Connection'));
      await tester.pump();
      expect(
        tester.widget<KeyField>(find.byType(KeyField)).state,
        KeyFieldState.busy,
      );
      result.complete(ConnectionTestResult.success(modelCount: 3));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Connected'), findsWidgets);
      await tester.enterText(url, 'http://127.0.0.1:11435/v1');
      await tester.pump();
      expect(find.textContaining('Connected'), findsNothing);
      await drainAnimations(tester);
    });

    for (final editCredential in [false, true]) {
      for (final fail in [false, true]) {
        testWidgets('discards pending ${fail ? 'error' : 'success'} after '
            '${editCredential ? 'credential' : 'URL controller'} edit', (
          tester,
        ) async {
          final (overrides: overrides, db: _) = createTestOverrides();
          final logs = SilentErrorLogCapture()..install();
          addTearDown(logs.clear);
          final result = Completer<ConnectionTestResult>();
          await pumpScreen(
            tester,
            child: const EditEndpointScreen(),
            overrides: [
              ...overrides,
              ...streamOverrides(),
              selfHostedConnectionTesterProvider.overrideWithValue(
                _PendingConnection(result),
              ),
            ],
          );
          await tester.enterText(find.byType(TextFormField).first, 'Local');
          final url = find.descendant(
            of: find.byType(KeyField),
            matching: find.byType(TextField),
          );
          await tester.enterText(url, 'https://endpoint.test/v1');
          await tester.tap(find.text('Test Connection'));
          await tester.pump();
          if (editCredential) {
            await tester.enterText(
              find.byType(TextFormField).last,
              'private-canary',
            );
          } else {
            // Busy KeyField is read-only; exercise a programmatic URL change.
            tester.widget<TextField>(url).controller!.text =
                'https://changed.test/v1';
          }
          if (fail) {
            result.completeError(StateError('private-canary'));
          } else {
            result.complete(ConnectionTestResult.success(modelCount: 3));
          }
          await tester.pump();
          await tester.pump();
          expect(find.textContaining('Connected'), findsNothing);
          expect(find.textContaining('Connection failed'), findsNothing);
          expect(
            logs.lines,
            contains(
              allOf(
                contains('event=ui.guarded_action.observed'),
                contains('action=self_hosted_connection_test'),
              ),
            ),
          );
          if (fail) {
            expect(
              logs.lines,
              contains(
                allOf(
                  contains('event=model.self_hosted_endpoint_test.failed'),
                  contains('errorCode=async_read_failed'),
                  contains('errorRuntimeType=StateError'),
                ),
              ),
            );
          }
          expect(logs.lines.join('\n'), isNot(contains('private-canary')));
          expect(tester.takeException(), isNull);
          await drainAnimations(tester);
        });
      }
    }

    testWidgets('credential edits clear a completed connection result', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      final result = Completer<ConnectionTestResult>();
      await pumpScreen(
        tester,
        child: const EditEndpointScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          selfHostedConnectionTesterProvider.overrideWithValue(
            _PendingConnection(result),
          ),
        ],
      );
      await tester.enterText(find.byType(TextFormField).first, 'Local');
      await tester.enterText(
        find.descendant(
          of: find.byType(KeyField),
          matching: find.byType(TextField),
        ),
        'https://endpoint.test/v1',
      );
      await tester.tap(find.text('Test Connection'));
      await tester.pump();
      result.complete(ConnectionTestResult.success(modelCount: 3));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Connected'), findsWidgets);
      await tester.enterText(find.byType(TextFormField).last, 'private-canary');
      await tester.pump();
      expect(find.textContaining('Connected'), findsNothing);
      await drainAnimations(tester);
    });

    testWidgets('URL validation clears when the user edits it', (tester) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await pumpScreen(
        tester,
        child: const EditEndpointScreen(),
        overrides: [...overrides, ...streamOverrides()],
      );
      await tester.enterText(find.byType(TextFormField).first, 'Local');
      await tester.tap(find.text('Test Connection'));
      await tester.pump();
      expect(find.text('Please enter a URL'), findsOneWidget);
      await tester.enterText(
        find.descendant(
          of: find.byType(KeyField),
          matching: find.byType(TextField),
        ),
        'h',
      );
      await tester.pump();
      expect(find.text('Please enter a URL'), findsNothing);
      expect(find.text('Please enter a valid HTTP or HTTPS URL'), findsNothing);
      await drainAnimations(tester);
    });

    testWidgets('adding /v1 clears an old connection result', (tester) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      final result = Completer<ConnectionTestResult>();
      await pumpScreen(
        tester,
        child: const EditEndpointScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          selfHostedConnectionTesterProvider.overrideWithValue(
            _PendingConnection(result),
          ),
        ],
      );
      await tester.enterText(find.byType(TextFormField).first, 'Local');
      final url = find.descendant(
        of: find.byType(KeyField),
        matching: find.byType(TextField),
      );
      await tester.enterText(url, 'http://127.0.0.1:11434');
      await tester.pump();
      expect(find.text('Tap to append /v1 to the URL'), findsOneWidget);
      await tester.tap(find.text('Test Connection'));
      await tester.pump();
      expect(find.text('Tap to append /v1 to the URL'), findsNothing);
      result.complete(ConnectionTestResult.success(modelCount: 3));
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Connected'), findsWidgets);
      await tester.tap(find.text('Tap to append /v1 to the URL'));
      await tester.pump();
      expect(find.textContaining('Connected'), findsNothing);
      expect(tester.widget<TextField>(url).controller!.text, endsWith('/v1'));
      await drainAnimations(tester);
    });

    testWidgets('saving an endpoint reloads the catalog it emptied', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      final loads = <ModelsNotifier>[];
      _CountingModels.current = null;
      await pumpScreen(
        tester,
        child: const EditEndpointScreen(),
        overrides: [
          ...overrides.where(
            (override) => override.origin != modelsNotifierProvider,
          ),
          ...streamOverrides(),
          modelsNotifierProvider.overrideWith(() => _CountingModels(loads)),
        ],
      );
      await tester.enterText(find.byType(TextFormField).first, 'Local');
      await tester.enterText(
        find.descendant(
          of: find.byType(KeyField),
          matching: find.byType(TextField),
        ),
        'http://127.0.0.1:11434/v1',
      );
      final save = find.widgetWithText(CtaButton, 'Add Endpoint');
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pump();
      await tester.pump();
      expect(loads, [same(_CountingModels.current)]);
      await drainAnimations(tester);
    });

    for (final key in ['sk-valid123', '']) {
      testWidgets('adding an endpoint with key "$key" saves and closes', (
        tester,
      ) async {
        // Registered first, so the fixture's own journal stubs still win.
        final stored = <String, String>{};
        final storage = MockSecureStorageService();
        when(() => storage.read(any())).thenAnswer(
          (call) async => stored[call.positionalArguments.first as String],
        );
        when(() => storage.write(any(), any())).thenAnswer((call) async {
          stored[call.positionalArguments[0] as String] =
              call.positionalArguments[1] as String;
        });
        when(() => storage.delete(any())).thenAnswer((call) async {
          stored.remove(call.positionalArguments.first as String);
        });
        final (overrides: overrides, db: _) = createTestOverrides(
          secureStorage: storage,
        );
        // The repository queues each data scope's work on a static chain whose
        // futures stay bound to the fake-async zone of the test that queued
        // them, so after an earlier save here a guest save never runs. A scope
        // of its own keeps this case independent of the tests before it.
        final repository = SelfHostedEndpointRepository(
          secureStorage: storage,
          identity: LocalDataIdentity.authenticated('scenario-add-key-$key'),
        );
        final loads = <ModelsNotifier>[];
        await pumpScreen(
          tester,
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => const EditEndpointScreen(),
                ),
              ),
              child: const Text('open'),
            ),
          ),
          overrides: [
            ...overrides.where(
              (override) => override.origin != modelsNotifierProvider,
            ),
            ...streamOverrides(),
            modelsNotifierProvider.overrideWith(() => _CountingModels(loads)),
            selfHostedEndpointRepositoryProvider.overrideWithValue(repository),
          ],
        );
        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.enterText(find.byType(TextFormField).first, 'Local');
        await tester.enterText(
          find.descendant(
            of: find.byType(KeyField),
            matching: find.byType(TextField),
          ),
          // A key needs an HTTPS URL.
          'https://localhost:1234/v1',
        );
        await tester.enterText(find.byType(TextFormField).last, key);
        final save = find.widgetWithText(CtaButton, 'Add Endpoint');
        await tester.ensureVisible(save);
        await tester.tap(save);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(EditEndpointScreen), findsNothing);
        final endpoints = await repository.getEndpoints();
        expect(endpoints, hasLength(1));
        expect(
          await repository.getApiKey(endpoints.single.id),
          key.isEmpty ? isNull : key,
        );
        expect(tester.takeException(), isNull);
        await drainAnimations(tester);
      });
    }
  });
}

/// Like the real notifier, a rebuild starts empty and loads nothing itself.
class _CountingModels extends ModelsNotifier {
  _CountingModels(this._loads);

  final List<ModelsNotifier> _loads;
  static ModelsNotifier? current;

  @override
  ModelsState build() {
    super.build();
    current = this;
    return const ModelsState();
  }

  @override
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) async => _loads.add(this);
}
