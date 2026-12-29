// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/revisions/data/providers/revision_compare_provider.dart';
import 'package:unboundchat/features/revisions/presentation/widgets/revision_compare_sheet.dart';

import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
  });

  for (final fail in [false, true]) {
    testWidgets('discards stale comparison ${fail ? 'error' : 'success'}', (
      tester,
    ) async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final pending = Completer<RevisionCompareResult>();
      final fake = _FakeRevisionCompareActions(
        pending: pending,
        revisions: [
          ..._FakeRevisionCompareActions._defaultRevisions,
          RevisionSummary(
            revisionNumber: 3,
            fileSize: 16,
            createdAt: DateTime(2026, 6, 30, 12),
          ),
        ],
      );
      await tester.pumpWidget(_app(fake, initialBase: 1, initialTarget: 2));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
      );
      await tester.pump();
      final dropdown = tester.widget<DropdownButtonFormField<int>>(
        find.byKey(const ValueKey(ScenarioKeys.revisionCompareBaseDropdown)),
      );
      dropdown.onChanged!(2);
      tester
          .widget<DropdownButtonFormField<int>>(
            find.byKey(
              const ValueKey(ScenarioKeys.revisionCompareTargetDropdown),
            ),
          )
          .onChanged!(3);
      await tester.pump();
      if (fail) {
        pending.completeError(StateError('private-canary'));
      } else {
        pending.complete(_goldenResult);
      }
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey(ScenarioKeys.revisionCompareResult)),
        findsNothing,
      );
      expect(find.text('Could not load revisions'), findsNothing);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=ui.guarded_action.observed'),
            contains('action=revision_compare'),
          ),
        ),
      );
      if (fail) {
        expect(
          logs.lines,
          contains(
            allOf(
              contains('event=ui.guarded_action.failed'),
              contains('errorCode=async_read_failed'),
              contains('errorRuntimeType=StateError'),
            ),
          ),
        );
      }
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('reports comparison failure without private content', (
    tester,
  ) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    final pending = Completer<RevisionCompareResult>();
    await tester.pumpWidget(
      _app(_FakeRevisionCompareActions(pending: pending)),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
    );
    await tester.pump();
    pending.completeError(StateError('private-canary'));
    await tester.pumpAndSettle();
    expect(find.text('Could not load revisions'), findsOneWidget);
    expect(
      logs.lines,
      contains(
        allOf(
          contains('event=ui.guarded_action.failed'),
          contains('errorRuntimeType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
    expect(logs.lines.join('\n'), isNot(contains('private-canary')));
  });

  testWidgets('shows empty state when fewer than two revisions exist', (
    tester,
  ) async {
    final fake = _FakeRevisionCompareActions(
      revisions: [
        RevisionSummary(
          revisionNumber: 1,
          fileSize: 12,
          createdAt: DateTime(2026, 6, 30),
          mimeType: 'text/plain',
        ),
      ],
    );

    await tester.pumpWidget(_app(fake));
    await tester.pumpAndSettle();

    expect(find.text('Need two revisions'), findsOneWidget);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
      findsNothing,
    );
  });

  testWidgets('shows changed counts and bounded excerpts', (tester) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    final fake = _FakeRevisionCompareActions(
      result: const RevisionCompareResult(
        status: RevisionCompareStatus.changed,
        baseRevision: 1,
        targetRevision: 2,
        insertedLineCount: 1,
        deletedLineCount: 1,
        changedLineCount: 2,
        excerpts: ['- old line', '+ new line'],
      ),
    );

    await tester.pumpWidget(_app(fake));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey(ScenarioKeys.revisionCompareResult)),
      findsOneWidget,
    );
    expect(find.text('Changes found'), findsOneWidget);
    for (final phase in ['started', 'ok']) {
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=performance.render_mode.observed'),
            contains('operation=revision_compare'),
            contains('phase=$phase'),
            contains('mode=lazy_rows'),
          ),
        ),
      );
    }
    expect(find.text('1 inserted'), findsOneWidget);
    expect(find.text('1 deleted'), findsOneWidget);
    expect(find.text('2 changed'), findsOneWidget);
    expect(find.textContaining('old line'), findsOneWidget);
    expect(find.textContaining('new line'), findsOneWidget);
  });

  testWidgets('renders aligned diff hunks with operation rows', (tester) async {
    final fake = _FakeRevisionCompareActions(
      result: const RevisionCompareResult(
        status: RevisionCompareStatus.changed,
        baseRevision: 1,
        targetRevision: 2,
        insertedLineCount: 1,
        deletedLineCount: 1,
        changedLineCount: 1,
        excerpts: ['- old line', '+ new line'],
        hunks: [
          RevisionDiffHunk(
            oldStart: 1,
            oldCount: 2,
            newStart: 1,
            newCount: 2,
            lines: [
              RevisionDiffLine(
                operation: RevisionDiffOperation.context,
                text: 'context',
                oldLineNumber: 1,
                newLineNumber: 1,
              ),
              RevisionDiffLine(
                operation: RevisionDiffOperation.delete,
                text: 'old line',
                oldLineNumber: 2,
                newLineNumber: 2,
              ),
              RevisionDiffLine(
                operation: RevisionDiffOperation.insert,
                text: 'new line',
                oldLineNumber: 3,
                newLineNumber: 2,
              ),
            ],
          ),
        ],
      ),
    );

    await tester.pumpWidget(_app(fake));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('${ScenarioKeys.revisionCompareHunkPrefix}.0')),
      findsOneWidget,
    );
    expect(find.text('@@ -1,2 +1,2 @@'), findsNWidgets(2));
    expect(find.text('- old line'), findsOneWidget);
    expect(find.text('+ new line'), findsOneWidget);
  });

  for (final width in [400.0, 1000.0]) {
    for (final manyHunks in [false, true]) {
      testWidgets('lazily renders rows at $width, many hunks: $manyHunks', (
        tester,
      ) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final fake = _FakeRevisionCompareActions(
          result: RevisionCompareResult(
            status: RevisionCompareStatus.changed,
            baseRevision: 1,
            targetRevision: 2,
            insertedLineCount: 1000,
            deletedLineCount: 1000,
            changedLineCount: 1000,
            excerpts: const ['- row'],
            hunks: List.generate(
              manyHunks ? 1000 : 1,
              (h) => RevisionDiffHunk(
                oldStart: h + 1,
                oldCount: manyHunks ? 1 : 1000,
                newStart: h + 1,
                newCount: manyHunks ? 1 : 1000,
                lines: List.generate(
                  manyHunks ? 2 : 2000,
                  (i) => RevisionDiffLine(
                    operation: i.isEven
                        ? RevisionDiffOperation.delete
                        : RevisionDiffOperation.insert,
                    text: 'row ${manyHunks ? h : i ~/ 2}',
                    oldLineNumber: manyHunks ? h + 1 : i ~/ 2 + 1,
                    newLineNumber: manyHunks ? h + 1 : i ~/ 2 + 1,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpWidget(_app(fake));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
        );
        await tester.pumpAndSettle();
        expect(find.text('- row 999'), findsNothing);
        expect(find.text('+ row 999'), findsNothing);
        expect(find.byType(SelectableText).evaluate().length, lessThan(100));
        await tester.scrollUntilVisible(
          find.text('- row 999'),
          600,
          scrollable: find.byType(Scrollable).first,
          maxScrolls: 150,
          continuous: true,
        );
        expect(find.text('- row 999'), findsOneWidget);
        await tester.scrollUntilVisible(
          find.text('+ row 999'),
          600,
          scrollable: find.byType(Scrollable).first,
          maxScrolls: 150,
          continuous: true,
        );
        expect(find.text('+ row 999'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('labels approximate fallback comparisons', (tester) async {
    final fake = _FakeRevisionCompareActions(
      result: const RevisionCompareResult(
        status: RevisionCompareStatus.changed,
        baseRevision: 1,
        targetRevision: 2,
        insertedLineCount: 1,
        deletedLineCount: 1,
        changedLineCount: 2,
        excerpts: ['- old line', '+ new line'],
        approximate: true,
      ),
    );
    await tester.pumpWidget(_app(fake));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('comparison is approximate'), findsOneWidget);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.revisionCompareExcerpts)),
      findsOneWidget,
    );
  });

  testWidgets('shows unchanged result state', (tester) async {
    await _expectResultState(
      tester,
      const RevisionCompareResult(
        status: RevisionCompareStatus.unchanged,
        baseRevision: 1,
        targetRevision: 2,
        insertedLineCount: 0,
        deletedLineCount: 0,
        changedLineCount: 0,
        excerpts: [],
      ),
      expectedTitle: 'No changes',
    );
  });

  testWidgets('shows unsupported result state', (tester) async {
    await _expectResultState(
      tester,
      const RevisionCompareResult.unsupported(
        baseRevision: 1,
        targetRevision: 2,
      ),
      expectedTitle: 'Unsupported comparison',
    );
  });

  testWidgets('shows no comparable text result state', (tester) async {
    await _expectResultState(
      tester,
      const RevisionCompareResult(
        status: RevisionCompareStatus.empty,
        baseRevision: 1,
        targetRevision: 2,
        insertedLineCount: 0,
        deletedLineCount: 0,
        changedLineCount: 0,
        excerpts: [],
      ),
      expectedTitle: 'No comparable text',
    );
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        '${brightness.name} ${formFactor.name} revision compare golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: _overrides(
              _FakeRevisionCompareActions(result: _goldenResult),
            ),
            tickerModeEnabled: true,
            home: _goldenHost(),
          );
          await tester.tap(find.text('open'));
          await tester.pumpAndSettle();
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(
            find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
          );
          await tester.pumpAndSettle();
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile(
              'goldens/revision_compare_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );
    }
  }

  testWidgets('RTL mobile revision compare golden', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    PlatformUI.debugIsDesktopOverride = false;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    await tester.pumpWidget(
      ProviderScope(
        overrides: _overrides(
          _FakeRevisionCompareActions(result: _goldenResult),
        ),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          theme: AppTheme.fromSeed(AccentPresets.defaultSeed, Brightness.light),
          home: _goldenHost(),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/revision_compare_light_mobile_ar.png'),
    );
  });
}

Widget _goldenHost() => Scaffold(
  body: Builder(
    builder: (context) => TextButton(
      onPressed: () => RevisionCompareSheet.show(
        context: context,
        target: const RevisionCompareTarget.projectFile(
          projectId: 1,
          fileId: 2,
          displayName: 'notes.txt',
        ),
      ),
      child: const Opacity(opacity: 0, child: Text('open')),
    ),
  ),
);

const _goldenResult = RevisionCompareResult(
  status: RevisionCompareStatus.changed,
  baseRevision: 1,
  targetRevision: 2,
  insertedLineCount: 1,
  deletedLineCount: 1,
  changedLineCount: 2,
  excerpts: ['- old line', '+ new line'],
  hunks: [
    RevisionDiffHunk(
      oldStart: 1,
      oldCount: 2,
      newStart: 1,
      newCount: 2,
      lines: [
        RevisionDiffLine(
          operation: RevisionDiffOperation.context,
          text: 'Shared opening',
          oldLineNumber: 1,
          newLineNumber: 1,
        ),
        RevisionDiffLine(
          operation: RevisionDiffOperation.delete,
          text: 'Old decision',
          oldLineNumber: 2,
          newLineNumber: 2,
        ),
        RevisionDiffLine(
          operation: RevisionDiffOperation.insert,
          text: 'New decision',
          oldLineNumber: 2,
          newLineNumber: 2,
        ),
        RevisionDiffLine(
          operation: RevisionDiffOperation.context,
          text: 'Shared closing',
          oldLineNumber: 3,
          newLineNumber: 3,
        ),
      ],
    ),
  ],
);

Future<void> _expectResultState(
  WidgetTester tester,
  RevisionCompareResult result, {
  required String expectedTitle,
}) async {
  final fake = _FakeRevisionCompareActions(result: result);
  await tester.pumpWidget(_app(fake));
  await tester.pumpAndSettle();
  await tester.tap(
    find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
  );
  await tester.pumpAndSettle();

  expect(find.text(expectedTitle), findsOneWidget);
  expect(
    find.byKey(const ValueKey(ScenarioKeys.revisionCompareResult)),
    findsOneWidget,
  );
}

Widget _app(
  _FakeRevisionCompareActions fake, {
  int? initialBase,
  int? initialTarget,
}) {
  return createTestApp(
    overrides: _overrides(fake),
    child: Scaffold(
      body: RevisionCompareSheet(
        initialBaseRevision: initialBase,
        initialTargetRevision: initialTarget,
        target: const RevisionCompareTarget.projectFile(
          projectId: 1,
          fileId: 2,
          displayName: 'notes.txt',
        ),
      ),
    ),
  );
}

List<Override> _overrides(_FakeRevisionCompareActions fake) {
  return [revisionCompareControllerProvider.overrideWithValue(fake)];
}

class _FakeRevisionCompareActions implements RevisionCompareActions {
  _FakeRevisionCompareActions({
    List<RevisionSummary>? revisions,
    RevisionCompareResult? result,
    this.pending,
  }) : _revisions = revisions ?? _defaultRevisions,
       _result = result;

  static final _defaultRevisions = [
    RevisionSummary(
      revisionNumber: 1,
      fileSize: 12,
      createdAt: DateTime(2026, 6, 30, 10),
      mimeType: 'text/plain',
    ),
    RevisionSummary(
      revisionNumber: 2,
      fileSize: 14,
      createdAt: DateTime(2026, 6, 30, 11),
      mimeType: 'text/plain',
    ),
  ];

  final List<RevisionSummary> _revisions;
  final RevisionCompareResult? _result;
  final Completer<RevisionCompareResult>? pending;

  @override
  Future<List<RevisionSummary>> revisions(RevisionCompareTarget target) async {
    return _revisions;
  }

  @override
  Future<RevisionCompareResult> compare({
    required RevisionCompareTarget target,
    required int baseRevision,
    required int targetRevision,
    int maxExcerpts = RevisionCompareController.defaultMaxExcerpts,
  }) async {
    if (pending != null) return pending!.future;
    return _result ??
        RevisionCompareResult.unavailable(
          baseRevision: baseRevision,
          targetRevision: targetRevision,
        );
  }
}
