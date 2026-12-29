// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_conflicts_screen.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';

import '../../helpers/test_app.dart';

class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

void main() {
  setUp(initTestPreferences);

  testWidgets('a failed conflict query is not rendered as no conflicts', (
    tester,
  ) async {
    final controller = _MockSettingsSyncController();
    when(
      () => controller.getAllConflicts(),
    ).thenThrow(StateError('conflict query failed'));

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          settingsSyncControllerProvider.overrideWithValue(controller),
        ],
        child: const SyncConflictsScreen(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text("Couldn't load this section"), findsWidgets);
    expect(find.text('No Conflicts'), findsNothing);
  });

  testWidgets('missing source uses existing unavailable state', (tester) async {
    final controller = _MockSettingsSyncController();
    when(() => controller.getAllConflicts()).thenAnswer(
      (_) async => [
        SettingsSyncConflict(
          id: 1,
          entityType: 'message',
          localId: 1,
          localTitle: 'Private local draft',
          localUpdatedAt: DateTime(2026),
          hasConflictCopy: true,
        ),
      ],
    );
    await _pumpConflicts(tester, controller);
    expect(find.text('Revision unavailable'), findsOneWidget);
    expect(find.text('Private local draft'), findsOneWidget);
  });

  testWidgets('a changed conflict reloads and shows the specific warning', (
    tester,
  ) async {
    final controller = _MockSettingsSyncController();
    final conflict = _conflict();
    when(
      () => controller.getAllConflicts(),
    ).thenAnswer((_) async => [conflict]);
    when(
      () => controller.resolveConflict(
        conflict,
        SettingsConflictResolution.keepLocal,
      ),
    ).thenThrow(
      const SyncConflictChangedException(
        entityType: 'conversation',
        conflictId: 1,
        guard: SyncConflictRevisionGuard.promote,
        expectedRevision: 2,
        observedRevision: 3,
      ),
    );

    await _pumpConflicts(tester, controller);
    await tester.tap(find.text('Keep Local'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.text(
        'This conflict changed while you were resolving it. '
        'The list has been refreshed.',
      ),
      findsOneWidget,
    );
    expect(
      find.text("Couldn't resolve the settings conflicts. Try again."),
      findsNothing,
    );
    verify(() => controller.getAllConflicts()).called(2);
  });

  testWidgets('partial resolve all is shown as a warning with honest counts', (
    tester,
  ) async {
    final controller = _MockSettingsSyncController();
    when(
      () => controller.getAllConflicts(),
    ).thenAnswer((_) async => [_conflict()]);
    when(
      () =>
          controller.resolveAllConflicts(SettingsConflictResolution.keepLocal),
    ).thenAnswer(
      (_) async =>
          const SettingsConflictResolutionBatchResult(resolved: 1, failed: 1),
    );

    await _pumpConflicts(tester, controller);
    tester
        .widget<PopupMenuButton<SettingsConflictResolution>>(
          find.byType(PopupMenuButton<SettingsConflictResolution>),
        )
        .onSelected!(SettingsConflictResolution.keepLocal);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Resolve'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(
      find.text('Resolved 1 of 2 conflicts. Open the list to retry the rest.'),
      findsOneWidget,
    );
    expect(find.byIcon(AppIcons.warningAmberOutlined), findsWidgets);
    expect(find.byIcon(AppIcons.checkCircleOutline), findsNothing);
    expect(
      find.text("Couldn't resolve the settings conflicts. Try again."),
      findsNothing,
    );
  });

  testWidgets('resolving a conversation preserves a message with the same ID', (
    tester,
  ) async {
    final controller = _MockSettingsSyncController();
    final conversation = _conflict();
    final message = SettingsSyncConflict(
      id: conversation.id,
      entityType: 'message',
      localId: conversation.id,
      localTitle: 'Message conflict',
      localUpdatedAt: DateTime(2026),
      hasConflictCopy: true,
    );
    var queries = 0;
    when(() => controller.getAllConflicts()).thenAnswer(
      (_) async => ++queries == 1 ? [conversation, message] : [message],
    );
    when(
      () => controller.resolveConflict(
        conversation,
        SettingsConflictResolution.keepLocal,
      ),
    ).thenAnswer((_) async {});
    await _pumpConflicts(tester, controller);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Keep Local').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('Local title'), findsNothing);
    expect(find.text('Message conflict'), findsWidgets);
    expect(find.text('Keep Local'), findsOneWidget);
    verify(() => controller.getAllConflicts()).called(2);
    await tester.fling(find.byType(ListView), const Offset(0, 500), 1000);
    await tester.pumpAndSettle();
    expect(find.text('Message conflict'), findsWidgets);
    expect(find.text('Keep Local'), findsOneWidget);
  });

  testWidgets('successful resolve bursts then removes its card after 200ms', (
    tester,
  ) async {
    final controller = _MockSettingsSyncController();
    final conflict = _conflict();
    when(
      () => controller.getAllConflicts(),
    ).thenAnswer((_) async => [conflict]);
    when(
      () => controller.resolveConflict(
        conflict,
        SettingsConflictResolution.keepLocal,
      ),
    ).thenAnswer((_) async {});
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          settingsSyncControllerProvider.overrideWithValue(controller),
        ],
        child: const PixelFxHost(child: SyncConflictsScreen()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('Keep Local'));
    await tester.pump();
    expect(find.byKey(const ValueKey(('conversation', 1))), findsOneWidget);
    expect(
      tester
          .state<PixelFxHostState>(find.byType(PixelFxHost))
          .debugParticleCount,
      greaterThan(0),
    );
    await tester.pump(const Duration(milliseconds: 199));
    expect(find.byKey(const ValueKey(('conversation', 1))), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(find.byKey(const ValueKey(('conversation', 1))), findsNothing);
  });

  testWidgets('successful resolve reloads the authoritative conflict list', (
    tester,
  ) async {
    final controller = _MockSettingsSyncController();
    final first = _conflict();
    final second = SettingsSyncConflict(
      id: 2,
      entityType: 'conversation',
      localId: 2,
      localTitle: 'Second title',
      remoteTitle: 'Second remote title',
      localUpdatedAt: DateTime(2026),
      remoteUpdatedAt: DateTime(2026),
      hasConflictCopy: true,
    );
    var queries = 0;
    when(
      () => controller.getAllConflicts(),
    ).thenAnswer((_) async => ++queries == 1 ? [first, second] : []);
    when(
      () => controller.resolveConflict(
        first,
        SettingsConflictResolution.keepLocal,
      ),
    ).thenAnswer((_) async {});
    await _pumpConflicts(tester, controller);
    await tester.tap(find.text('Keep Local').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey(('conversation', 1))), findsNothing);
    expect(find.byKey(const ValueKey(('conversation', 2))), findsNothing);
    verify(() => controller.getAllConflicts()).called(2);
  });

  testWidgets('reduced motion removes a resolved card with no particles', (
    tester,
  ) async {
    final controller = _MockSettingsSyncController();
    final conflict = _conflict();
    when(
      () => controller.getAllConflicts(),
    ).thenAnswer((_) async => [conflict]);
    when(
      () => controller.resolveConflict(
        conflict,
        SettingsConflictResolution.keepLocal,
      ),
    ).thenAnswer((_) async {});
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          settingsSyncControllerProvider.overrideWithValue(controller),
        ],
        child: const MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: PixelFxHost(child: SyncConflictsScreen()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('Keep Local'));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey(('conversation', 1))), findsNothing);
    expect(
      tester
          .state<PixelFxHostState>(find.byType(PixelFxHost))
          .debugParticleCount,
      0,
    );
  });
}

Future<void> _pumpConflicts(
  WidgetTester tester,
  SettingsSyncController controller,
) async {
  tester.view.physicalSize = const Size(1200, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    createTestApp(
      overrides: [settingsSyncControllerProvider.overrideWithValue(controller)],
      child: const SyncConflictsScreen(),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

SettingsSyncConflict _conflict() {
  return SettingsSyncConflict(
    id: 1,
    entityType: 'conversation',
    localId: 1,
    localTitle: 'Local title',
    remoteTitle: 'Remote title',
    localUpdatedAt: DateTime(2026),
    remoteUpdatedAt: DateTime(2026),
    hasConflictCopy: true,
  );
}
