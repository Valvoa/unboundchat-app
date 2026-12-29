// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_artifacts_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_calendar_event_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_email_draft.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_artifact_browser_sheet.dart';
import 'package:unboundchat/features/connectors/data/google/google_contact_recipient_resolver.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/code_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/assistant_remote_image.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
  });

  testWidgets('regression Markdown images use explicit guarded loading', (
    tester,
  ) async {
    final entry = _entry(id: 20);
    final fake = _FakeArtifactActions(
      [entry],
      previews: {
        20: _preview(
          entry,
          text:
              '# Safe heading\n\n![x](https://attacker.example/private-content)',
        ),
      },
    );
    addTearDown(fake.dispose);
    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.20')),
    );
    await _pumpFrames(tester);
    expect(find.byType(AssistantRemoteImage), findsOneWidget);
    expect(find.byType(Image), findsNothing);
    expect(find.textContaining('Safe heading'), findsOneWidget);
    expect(
      tester.widget<GptMarkdown>(find.byType(GptMarkdown)).imageBuilder,
      isNotNull,
    );
  });

  for (final calendar in [false, true]) {
    final kind = calendar ? 'calendar' : 'email';
    final saveKey = calendar
        ? ScenarioKeys.agentCalendarEventDraftSaveButton
        : ScenarioKeys.agentEmailDraftSaveButton;
    final editKey = calendar
        ? ScenarioKeys.agentCalendarEventDraftTitleField
        : ScenarioKeys.agentEmailDraftSubjectField;
    final savedMessage = calendar
        ? 'Calendar event draft saved.'
        : 'Email draft saved.';
    final failedMessage = calendar
        ? 'Could not save calendar event draft.'
        : 'Could not save email draft.';

    testWidgets(
      'regression unreadable $kind can be repaired with its stored revision',
      (tester) async {
        final fake = _draftActions(calendar);
        fake._drafts.clear();
        fake._calendarDrafts.clear();
        fake.revisions[4] = 0;
        addTearDown(fake.dispose);
        await _openDraft(tester, fake);
        await tester.enterText(find.byKey(ValueKey(editKey)), 'Repaired draft');
        if (!calendar) {
          await tester.enterText(
            find.byKey(const ValueKey(ScenarioKeys.agentEmailDraftToField)),
            'a@example.com',
          );
        }
        await tester.tap(find.byKey(ValueKey(saveKey)));
        await _pumpFrames(tester);
        expect(fake.expectedRevisions, [0]);
        expect(find.text(savedMessage), findsOneWidget);
        fake.revisions[4] = 3;
        await tester.enterText(find.byKey(ValueKey(editKey)), 'Stale repair');
        await tester.tap(find.byKey(ValueKey(saveKey)));
        await _pumpFrames(tester);
        expect(fake.expectedRevisions, [0, 1]);
        expect(find.text(failedMessage), findsOneWidget);
      },
    );

    testWidgets(
      'regression $kind repair refuses a row repaired while opening',
      (tester) async {
        final fake = _draftActions(calendar);
        fake._drafts.clear();
        fake._calendarDrafts.clear();
        fake.onRevisionRead = () {
          if (calendar) {
            fake._calendarDrafts[4] = const AgentCalendarEventDraft(
              title: 'Other writer',
            );
          } else {
            fake._drafts[4] = const AgentEmailDraft(subject: 'Other writer');
          }
        };
        addTearDown(fake.dispose);
        await _openDraft(tester, fake);
        await tester.enterText(find.byKey(ValueKey(editKey)), 'Stale repair');
        await tester.tap(find.byKey(ValueKey(saveKey)));
        await _pumpFrames(tester);
        expect(fake.expectedRevisions, [-1]);
        expect(find.text(failedMessage), findsOneWidget);
        expect(
          calendar ? fake._calendarDrafts[4]!.title : fake._drafts[4]!.subject,
          'Other writer',
        );
      },
    );

    testWidgets('regression $kind retains the captured revision across saves', (
      tester,
    ) async {
      final fake = _draftActions(calendar);
      addTearDown(fake.dispose);
      await _openDraft(tester, fake);
      await tester.tap(find.byKey(ValueKey(saveKey)));
      await _pumpFrames(tester);
      expect(fake.expectedRevisions, [1]);
      await tester.enterText(find.byKey(ValueKey(editKey)), 'Second edit');
      await tester.tap(find.byKey(ValueKey(saveKey)));
      await _pumpFrames(tester);
      expect(fake.expectedRevisions, [1, 2]);
      expect(find.text(savedMessage), findsOneWidget);
      // A different writer advances the row while this editor stays open.
      fake.revisions[4] = 4;
      await tester.enterText(find.byKey(ValueKey(editKey)), 'Unsaved edit');
      await tester.tap(find.byKey(ValueKey(saveKey)));
      await _pumpFrames(tester);
      expect(fake.expectedRevisions, [1, 2, 3]);
      expect(find.text(failedMessage), findsOneWidget);
      expect(find.text('Unsaved edit'), findsOneWidget);
    });

    testWidgets(
      'regression $kind save owns late settlement and blocks replay',
      (tester) async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final pending = Completer<void>();
        final fake = _draftActions(calendar, settlement: pending.future);
        addTearDown(fake.dispose);
        await _openDraft(tester, fake);
        await tester.tap(find.byKey(ValueKey(saveKey)));
        await tester.pump();
        await tester.pump(
          InteractionBudgets.storage + const Duration(seconds: 1),
        );
        expect(
          tester.widget<FilledButton>(find.byKey(ValueKey(saveKey))).onPressed,
          isNull,
        );
        expect(find.text(failedMessage), findsNothing);
        expect(
          lines.any(
            (line) => line.contains('agent.artifact_draft_save.timed_out'),
          ),
          isTrue,
        );
        await tester.tap(find.byTooltip('Export').last);
        await _pumpFrames(tester);
        expect(fake.saveCalls, 1);
        expect(
          find.byKey(
            const ValueKey(ScenarioKeys.agentArtifactExportConfirmDialog),
          ),
          findsNothing,
        );
        pending.complete();
        await _pumpFrames(tester);
        expect(find.text(savedMessage), findsOneWidget);
        expect(
          lines.any((line) => line.contains('agent.artifact_draft_save.ok')),
          isTrue,
        );
        expect(fake.saveCalls, 1);
        await tester.pump(const Duration(seconds: 10));
      },
    );

    testWidgets('regression $kind disposed save logs late failure', (
      tester,
    ) async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final pending = Completer<void>();
      final fake = _draftActions(calendar, settlement: pending.future);
      addTearDown(fake.dispose);
      await _openDraft(tester, fake);
      await tester.tap(find.byKey(ValueKey(saveKey)));
      await tester.pump();
      await tester.pump(
        InteractionBudgets.storage + const Duration(seconds: 1),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      pending.completeError(StateError('synthetic-private-payload'));
      await tester.pump();
      expect(
        lines.any((line) => line.contains('agent.artifact_draft_save.failed')),
        isTrue,
      );
      expect(lines.join(), isNot(contains('synthetic-private-payload')));
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'regression $kind dirty export saves before privacy confirmation',
      (tester) async {
        final pending = Completer<void>();
        final fake = _draftActions(calendar, settlement: pending.future);
        addTearDown(fake.dispose);
        await _openDraft(tester, fake);
        await tester.enterText(find.byKey(ValueKey(editKey)), 'Visible edit');
        await tester.tap(find.byTooltip('Export').last);
        await _pumpFrames(tester);
        expect(fake.saveCalls, 1);
        await tester.pump(
          InteractionBudgets.storage + const Duration(seconds: 1),
        );
        expect(
          find.byKey(
            const ValueKey(ScenarioKeys.agentArtifactExportConfirmDialog),
          ),
          findsNothing,
        );
        pending.complete();
        await _pumpFrames(tester);
        expect(
          calendar
              ? fake.savedCalendarDrafts[4]?.title
              : fake.savedDrafts[4]?.subject,
          'Visible edit',
        );
        expect(
          find.byKey(
            const ValueKey(ScenarioKeys.agentArtifactExportConfirmDialog),
          ),
          findsOneWidget,
        );
        expect(fake.exportedIds, isEmpty);
        await tester.tap(
          find.byKey(
            const ValueKey(ScenarioKeys.agentArtifactExportConfirmButton),
          ),
        );
        await _pumpFrames(tester);
        expect(fake.exportedIds, [4]);
        await tester.pump(const Duration(seconds: 10));
      },
    );

    testWidgets(
      'regression $kind export stops on edits during save with diagnostics',
      (tester) async {
        final lines = <String>[];
        // The session projection retains event IDs, but filters custom state
        // fields. Capture the structured local line to assert that boundary.
        final previousPrint = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) lines.add(message);
        };
        try {
          final pending = Completer<void>();
          final fake = _draftActions(calendar, settlement: pending.future);
          addTearDown(fake.dispose);
          await _openDraft(tester, fake);
          await tester.enterText(find.byKey(ValueKey(editKey)), 'Saved edit');
          await tester.tap(find.byTooltip('Export').last);
          await _pumpFrames(tester);
          expect(fake.saveCalls, 1);
          await tester.enterText(
            find.byKey(ValueKey(editKey)),
            'Newer visible edit',
          );
          pending.complete();
          await _pumpFrames(tester);
          expect(
            find.byKey(
              const ValueKey(ScenarioKeys.agentArtifactExportConfirmDialog),
            ),
            findsNothing,
          );
          expect(fake.exportedIds, isEmpty);
          expect(
            calendar
                ? fake.savedCalendarDrafts[4]?.title
                : fake.savedDrafts[4]?.subject,
            'Saved edit',
          );
          expect(
            lines.any(
              (line) =>
                  line.contains('agent.artifact_export.degraded') &&
                  line.contains('draft_changed_during_save'),
            ),
            isTrue,
          );
          expect(lines.join(), isNot(contains('Newer visible edit')));
          await tester.pump(const Duration(seconds: 10));
        } finally {
          debugPrint = previousPrint;
        }
      },
    );

    testWidgets('regression $kind dirty export stops on failed save', (
      tester,
    ) async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fake = _draftActions(calendar, refused: true);
      addTearDown(fake.dispose);
      await _openDraft(tester, fake);
      await tester.enterText(find.byKey(ValueKey(editKey)), 'Visible edit');
      await tester.tap(find.byTooltip('Export').last);
      await _pumpFrames(tester);
      expect(fake.saveCalls, 1);
      expect(
        find.byKey(
          const ValueKey(ScenarioKeys.agentArtifactExportConfirmDialog),
        ),
        findsNothing,
      );
      expect(fake.exportedIds, isEmpty);
      expect(
        lines.any((line) => line.contains('agent.artifact_draft_save.failed')),
        isTrue,
      );
      await tester.pump(const Duration(seconds: 10));
    });
  }

  for (final staleFailure in [false, true]) {
    testWidgets(
      'regression contact replacement fences stale completion $staleFailure',
      (tester) async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final contacts = _PendingContactResolver();
        final fake = _draftActions(false);
        addTearDown(fake.dispose);
        await _openDraft(tester, fake, contacts: contacts);
        await tester.tap(
          find.byKey(
            const ValueKey(ScenarioKeys.agentEmailDraftToContactButton),
          ),
        );
        await _pumpFrames(tester);
        final field = find.byKey(
          const ValueKey(ScenarioKeys.agentContactPickerSearchField),
        );
        Future<void> submit(String query) async {
          await tester.enterText(field, query);
          await tester.testTextInput.receiveAction(TextInputAction.search);
          await tester.pump();
        }

        await submit('Alice');
        await submit('Bob');
        expect(contacts.requests.first.cancellationToken.isCancelled, isTrue);
        contacts.pending[1].complete(_contactResult('Bob'));
        await _pumpFrames(tester);
        if (staleFailure) {
          contacts.pending[0].completeError(
            StateError('private-contact-query'),
          );
        } else {
          contacts.pending[0].complete(_contactResult('Alice'));
        }
        await _pumpFrames(tester);
        expect(
          find.byWidgetPredicate(
            (widget) => widget is Text && widget.data == 'Bob',
          ),
          findsOneWidget,
        );
        expect(find.text('Alice'), findsNothing);
        expect(
          lines.any(
            (line) =>
                line.contains('agent.contact_recipient_resolution.cancelled'),
          ),
          isTrue,
        );
        expect(lines.join(), isNot(contains('private-contact-query')));
        await submit('Carol');
        await tester.pumpWidget(const SizedBox.shrink());
        expect(contacts.requests.last.cancellationToken.isCancelled, isTrue);
        contacts.pending.last.complete(_contactResult('Carol'));
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'regression stale contact completion cannot clear current loading',
    (tester) async {
      final contacts = _PendingContactResolver();
      final fake = _draftActions(false);
      addTearDown(fake.dispose);
      await _openDraft(tester, fake, contacts: contacts);
      await tester.tap(
        find.byKey(const ValueKey(ScenarioKeys.agentEmailDraftToContactButton)),
      );
      await _pumpFrames(tester);
      final field = find.byKey(
        const ValueKey(ScenarioKeys.agentContactPickerSearchField),
      );
      for (final query in ['Alice', 'Bob']) {
        await tester.enterText(field, query);
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pump();
      }
      contacts.pending[0].complete(_contactResult('Alice'));
      await _pumpFrames(tester);
      expect(
        tester
            .widget<IconButton>(
              find.byKey(
                const ValueKey(ScenarioKeys.agentContactPickerSearchButton),
              ),
            )
            .onPressed,
        isNull,
      );
      expect(find.text('Alice'), findsNothing);
      contacts.pending[1].complete(_contactResult('Bob'));
      await _pumpFrames(tester);
      expect(
        tester
            .widget<IconButton>(
              find.byKey(
                const ValueKey(ScenarioKeys.agentContactPickerSearchButton),
              ),
            )
            .onPressed,
        isNotNull,
      );
      expect(find.text('Bob@example.com'), findsOneWidget);
    },
  );

  testWidgets('regression current contact failure is logged without content', (
    tester,
  ) async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final contacts = _PendingContactResolver();
    final fake = _draftActions(false);
    addTearDown(fake.dispose);
    await _openDraft(tester, fake, contacts: contacts);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentEmailDraftToContactButton)),
    );
    await _pumpFrames(tester);
    await tester.enterText(
      find.byKey(const ValueKey(ScenarioKeys.agentContactPickerSearchField)),
      'Alice',
    );
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    contacts.pending.single.completeError(StateError('private-contact-query'));
    await _pumpFrames(tester);
    expect(find.text('Failed'), findsOneWidget);
    expect(
      lines.any(
        (line) => line.contains('agent.contact_recipient_resolution.failed'),
      ),
      isTrue,
    );
    expect(lines.join(), isNot(contains('private-contact-query')));
  });

  testWidgets('renders artifact list with generated metadata', (tester) async {
    final fake = _FakeArtifactActions([
      _entry(id: 1, fileName: 'report.md', isGenerated: true),
    ]);
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactBrowserSheet)),
      findsOneWidget,
    );
    expect(find.text('report.md'), findsOneWidget);
    expect(find.text('Generated'), findsOneWidget);
    expect(find.textContaining('Markdown'), findsOneWidget);
    expect(find.textContaining('Size'), findsOneWidget);
    expect(find.textContaining('Created'), findsOneWidget);
    expect(find.textContaining(r'C:\Users'), findsNothing);
  });

  testWidgets('opens preview and wires copy and export actions', (
    tester,
  ) async {
    String? clipboardText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboardText =
              (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final fake = _FakeArtifactActions(
      [_entry(id: 2, fileName: 'notes.txt')],
      previews: {
        2: _preview(
          _entry(id: 2, fileName: 'notes.txt'),
          text: 'Alpha [local path]',
        ),
      },
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.2')),
    );
    await _pumpFrames(tester);

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactPreviewSheet)),
      findsOneWidget,
    );
    expect(find.text('Artifact preview'), findsOneWidget);
    expect(find.textContaining('[local path]'), findsOneWidget);
    expect(find.textContaining(r'C:\Users'), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactCopyButton)),
    );
    await _pumpFrames(tester);
    expect(clipboardText, 'Alpha [local path]');
    expect(find.text('Artifact preview copied.'), findsOneWidget);

    final exportButton = find.byKey(
      const ValueKey(ScenarioKeys.agentArtifactPreviewExportButton),
    );
    final origin = tester.getRect(exportButton);
    await tester.tap(exportButton);
    await _pumpFrames(tester);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactExportConfirmDialog)),
      findsOneWidget,
    );
    expect(fake.exportedIds, isEmpty);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactExportConfirmButton)),
    );
    await _pumpFrames(tester);
    expect(fake.exportedIds, contains(2));
    expect(fake.exportOrigins.single, origin);
  });

  testWidgets('list export forwards its invoking widget global rectangle', (
    tester,
  ) async {
    final fake = _FakeArtifactActions([_entry(id: 71)]);
    addTearDown(fake.dispose);
    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    final exportButton = find.byKey(
      const ValueKey('${ScenarioKeys.agentArtifactExportPrefix}.71'),
    );
    final origin = tester.getRect(exportButton);
    expect(origin.isEmpty, isFalse);
    await tester.tap(exportButton);
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactExportConfirmButton)),
    );
    await _pumpFrames(tester);
    expect(fake.exportOrigins.single, origin);
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('confirmation stays unbounded and cancel performs no export', (
    tester,
  ) async {
    final fake = _FakeArtifactActions([_entry(id: 7)]);
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactExportPrefix}.7')),
    );
    await tester.pump();
    await tester.pump(
      InteractionBudgets.longOperation + const Duration(seconds: 1),
    );

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactExportConfirmDialog)),
      findsOneWidget,
    );
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pump();
    expect(fake.exportedIds, isEmpty);
  });

  testWidgets('a picker left open past every budget is never called failed', (
    tester,
  ) async {
    // The save dialog / share sheet waits for a human. It used to be bounded
    // by InteractionBudgets.longOperation, which told the user the export had
    // failed while the picker was still open (chatapp-6w25).
    final emittedLines = <String>[];
    AppLogger.instance.installSessionSink(emittedLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final pending = Completer<AgentArtifactTransferResult>();
    final fake = _FakeArtifactActions([
      _entry(id: 8),
    ], exportResult: pending.future);
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactExportPrefix}.8')),
    );
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactExportConfirmButton)),
    );
    await tester.pump();
    await tester.pump(
      InteractionBudgets.longOperation + const Duration(minutes: 1),
    );
    await tester.pump();

    expect(find.text('Could not export artifact.'), findsNothing);
    expect(emittedLines, isEmpty);

    pending.complete(
      const AgentArtifactTransferResult(
        status: AgentArtifactTransferStatus.completed,
      ),
    );
    await _pumpFrames(tester);

    expect(find.text('Artifact exported.'), findsOneWidget);
    expect(find.text('Could not export artifact.'), findsNothing);
    // Let the feedback auto-dismiss so no animation timer outlives the test.
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('an abandoned storage read reports an unknown outcome', (
    tester,
  ) async {
    final fake = _FakeArtifactActions(
      [_entry(id: 9)],
      exportResult: Future.value(
        const AgentArtifactTransferResult(
          status: AgentArtifactTransferStatus.outcomeUnknown,
        ),
      ),
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactExportPrefix}.9')),
    );
    await tester.pump();
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactExportConfirmButton)),
    );
    await _pumpFrames(tester);

    expect(
      find.text(
        "The export didn't finish in time. Check whether the file was saved before trying again.",
      ),
      findsOneWidget,
    );
    expect(find.text('Could not export artifact.'), findsNothing);
    expect(find.text('Artifact exported.'), findsNothing);
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('renders markdown by default and toggles to raw source', (
    tester,
  ) async {
    final entry = _entry(id: 20, fileName: 'guide.md');
    final fake = _FakeArtifactActions(
      [entry],
      previews: {
        20: _preview(entry, text: '# Heading\n\n```dart\nvoid main() {}\n```'),
      },
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.20')),
    );
    await _pumpFrames(tester);

    expect(find.byType(GptMarkdown), findsOneWidget);
    expect(find.byType(CodeBubble), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactPreviewRenderToggle)),
    );
    await _pumpFrames(tester);
    expect(find.byType(GptMarkdown), findsNothing);
    expect(find.textContaining('# Heading'), findsOneWidget);
  });

  testWidgets('renders bounded CSV grid and JSON code block', (tester) async {
    String? clipboardText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboardText =
              (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final csvEntry = _entry(
      id: 21,
      fileName: 'data.csv',
      previewKind: AgentArtifactPreviewKind.csv,
    );
    final jsonEntry = _entry(
      id: 22,
      fileName: 'data.json',
      previewKind: AgentArtifactPreviewKind.json,
    );
    final csv = [
      List.generate(17, (index) => 'column$index').join(','),
      for (var row = 0; row < 100; row++) 'value$row,other$row',
    ].join('\n');
    final fake = _FakeArtifactActions(
      [csvEntry, jsonEntry],
      previews: {
        21: _preview(csvEntry, text: 'ASCII', rawText: csv, isTruncated: true),
        22: _preview(jsonEntry, text: '{\n  "ok": true\n}'),
      },
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.21')),
    );
    await _pumpFrames(tester);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactPreviewGrid)),
      findsOneWidget,
    );
    expect(
      find.byKey(
        const ValueKey('${ScenarioKeys.agentArtifactPreviewGridHeader}.15'),
      ),
      findsOneWidget,
    );
    expect(
      find.text('Grid limited to 100 rows and 16 columns.'),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactPreviewCopyButton)),
    );
    await _pumpFrames(tester);
    expect(clipboardText, csv);
    Navigator.of(tester.element(find.byType(AgentArtifactBrowserSheet))).pop();
    await _pumpFrames(tester);

    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.22')),
    );
    await _pumpFrames(tester);
    expect(find.byType(CodeBubble), findsOneWidget);
    // "JSON" appears both as the preview-kind pill and the code block header.
    expect(
      find.descendant(of: find.byType(CodeBubble), matching: find.text('JSON')),
      findsOneWidget,
    );
  });

  testWidgets('header-only CSV fits at double text scale', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final entry = _entry(
      id: 31,
      fileName: 'headers.csv',
      previewKind: AgentArtifactPreviewKind.csv,
    );
    final fake = _FakeArtifactActions(
      [entry],
      previews: {
        31: _preview(entry, text: 'ASCII', rawText: 'name,description'),
      },
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.31')),
    );
    await _pumpFrames(tester);

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactPreviewGrid)),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('quotes preview source into composer provider', (tester) async {
    final entry = _entry(id: 23, fileName: 'notes.md');
    final fake = _FakeArtifactActions(
      [entry],
      previews: {23: _preview(entry, text: 'alpha\nbeta')},
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(AgentArtifactBrowserSheet)),
    );
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.23')),
    );
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactPreviewQuoteButton)),
    );
    await _pumpFrames(tester);

    expect(
      container.read(composerInsertProvider),
      '> alpha\n> beta\n> — notes.md',
    );
  });

  test('formats artifact quotes line by line', () {
    expect(
      formatArtifactQuote('first\nsecond', 'report.md'),
      '> first\n> second\n> — report.md',
    );
  });

  testWidgets('unsupported artifact shows safe state and export only', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final entry = _entry(
      id: 3,
      fileName: 'archive.bin',
      previewKind: AgentArtifactPreviewKind.unsupported,
      canPreview: false,
      mimeType: 'application/octet-stream',
    );
    final fake = _FakeArtifactActions(
      [entry],
      previews: {3: _preview(entry, text: null)},
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.3')),
    );
    await _pumpFrames(tester);

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactUnsupportedState)),
      findsOneWidget,
    );
    expect(find.text('Preview unavailable'), findsOneWidget);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactCopyButton)),
      findsNothing,
    );
    expect(find.textContaining(r'C:\Users'), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactPreviewExportButton)),
    );
    await _pumpFrames(tester);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactExportConfirmDialog)),
      findsOneWidget,
    );
    expect(fake.exportedIds, isEmpty);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactExportConfirmButton)),
    );
    await _pumpFrames(tester);
    expect(fake.exportedIds, contains(3));
  });

  testWidgets('PDF without extracted text stays labeled and export-only', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final entry = _entry(
      id: 4,
      fileName: 'source.pdf',
      previewKind: AgentArtifactPreviewKind.pdf,
      canPreview: false,
      mimeType: 'application/pdf',
    );
    final fake = _FakeArtifactActions(
      [entry],
      previews: {4: _preview(entry, text: null)},
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.4')),
    );
    await _pumpFrames(tester);

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactUnsupportedState)),
      findsOneWidget,
    );
    expect(find.text('Preview unavailable'), findsOneWidget);
    expect(find.text('PDF'), findsWidgets);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactCopyButton)),
      findsNothing,
    );
    expect(find.textContaining(r'C:\Users'), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactPreviewExportButton)),
    );
    await _pumpFrames(tester);
    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactExportConfirmDialog)),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentArtifactExportConfirmButton)),
    );
    await _pumpFrames(tester);
    expect(fake.exportedIds, contains(4));
  });

  testWidgets('opens email draft editor and saves valid local changes', (
    tester,
  ) async {
    final entry = _entry(
      id: 4,
      fileName: 'email_draft.json',
      mimeType: agentEmailDraftMimeType,
      previewKind: AgentArtifactPreviewKind.emailDraft,
      artifactType: agentEmailDraftArtifactType,
      recipientCount: 1,
      attachmentCount: 0,
      draftStatus: AgentEmailDraftStatus.editing.jsonName,
    );
    final fake = _FakeArtifactActions(
      [entry],
      drafts: {
        4: const AgentEmailDraft(
          to: ['old.recipient@example.com'],
          subject: 'Old subject',
          body: 'Old body',
        ),
      },
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.4')),
    );
    await _pumpFrames(tester);

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentEmailDraftEditorSheet)),
      findsOneWidget,
    );
    await tester.enterText(
      find.byKey(const ValueKey(ScenarioKeys.agentEmailDraftToField)),
      'new.recipient@example.com',
    );
    await tester.enterText(
      find.byKey(const ValueKey(ScenarioKeys.agentEmailDraftSubjectField)),
      'New subject',
    );
    await tester.enterText(
      find.byKey(const ValueKey(ScenarioKeys.agentEmailDraftBodyField)),
      'New body',
    );
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentEmailDraftSaveButton)),
    );
    await _pumpFrames(tester);

    expect(fake.savedDrafts[4], isNotNull);
    expect(fake.savedDrafts[4]!.to, ['new.recipient@example.com']);
    expect(fake.savedDrafts[4]!.subject, 'New subject');
    expect(fake.savedDrafts[4]!.body, 'New body');
    expect(find.text('Email draft saved.'), findsOneWidget);
  });

  testWidgets('opens calendar event draft editor and saves local changes', (
    tester,
  ) async {
    final entry = _entry(
      id: 5,
      fileName: 'calendar_event_draft.json',
      mimeType: agentCalendarEventDraftMimeType,
      previewKind: AgentArtifactPreviewKind.calendarEventDraft,
      artifactType: agentCalendarEventDraftArtifactType,
      attendeeCount: 1,
      draftStatus: AgentCalendarEventDraftStatus.editing.jsonName,
    );
    final fake = _FakeArtifactActions(
      [entry],
      calendarDrafts: {
        5: const AgentCalendarEventDraft(
          title: 'Old event',
          startTime: '2026-06-30T09:00:00+02:00',
          endTime: '2026-06-30T09:30:00+02:00',
          timeZone: 'Europe/Warsaw',
          attendees: ['old.attendee@example.com'],
        ),
      },
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.5')),
    );
    await _pumpFrames(tester);

    expect(
      find.byKey(
        const ValueKey(ScenarioKeys.agentCalendarEventDraftEditorSheet),
      ),
      findsOneWidget,
    );
    await tester.enterText(
      find.byKey(
        const ValueKey(ScenarioKeys.agentCalendarEventDraftTitleField),
      ),
      'New event',
    );
    await tester.enterText(
      find.byKey(
        const ValueKey(ScenarioKeys.agentCalendarEventDraftStartField),
      ),
      '2026-06-30T10:00:00+02:00',
    );
    await tester.enterText(
      find.byKey(const ValueKey(ScenarioKeys.agentCalendarEventDraftEndField)),
      '2026-06-30T10:45:00+02:00',
    );
    await tester.enterText(
      find.byKey(
        const ValueKey(ScenarioKeys.agentCalendarEventDraftAttendeesField),
      ),
      'new.attendee@example.com',
    );
    final formScrollable = find.byWidgetPredicate(
      (widget) =>
          widget is Scrollable && widget.axisDirection == AxisDirection.down,
    );
    await tester.scrollUntilVisible(
      find.byKey(
        const ValueKey(ScenarioKeys.agentCalendarEventDraftDescriptionField),
      ),
      280,
      scrollable: formScrollable.last,
    );
    await tester.pump();
    await tester.enterText(
      find.byKey(
        const ValueKey(ScenarioKeys.agentCalendarEventDraftDescriptionField),
      ),
      'Agenda details',
    );
    await tester.tap(
      find.byKey(
        const ValueKey(ScenarioKeys.agentCalendarEventDraftSaveButton),
      ),
    );
    await _pumpFrames(tester);

    expect(fake.savedCalendarDrafts[5], isNotNull);
    expect(fake.savedCalendarDrafts[5]!.title, 'New event');
    expect(fake.savedCalendarDrafts[5]!.startTime, '2026-06-30T10:00:00+02:00');
    expect(fake.savedCalendarDrafts[5]!.endTime, '2026-06-30T10:45:00+02:00');
    expect(fake.savedCalendarDrafts[5]!.attendees, [
      'new.attendee@example.com',
    ]);
    expect(fake.savedCalendarDrafts[5]!.description, 'Agenda details');
    expect(find.text('Calendar event draft saved.'), findsOneWidget);
  });

  testWidgets('contact picker requires explicit email selection for drafts', (
    tester,
  ) async {
    final entry = _entry(
      id: 6,
      fileName: 'email_draft.json',
      mimeType: agentEmailDraftMimeType,
      previewKind: AgentArtifactPreviewKind.emailDraft,
      artifactType: agentEmailDraftArtifactType,
      draftStatus: AgentEmailDraftStatus.editing.jsonName,
    );
    final fake = _FakeArtifactActions(
      [entry],
      drafts: {
        6: const AgentEmailDraft(
          to: ['old.recipient@example.com'],
          subject: 'Subject',
          body: 'Body',
        ),
      },
    );
    final contacts = _FakeContactResolver(
      const GoogleContactRecipientResolution(
        candidates: [
          GoogleContactRecipientCandidate(
            accountId: 1,
            contactItemUuid: 'contact_one',
            displayName: 'Ada Lovelace',
            emailAliases: ['ada.home@example.com', 'ada.work@example.com'],
            phoneCount: 0,
          ),
          GoogleContactRecipientCandidate(
            accountId: 1,
            contactItemUuid: 'contact_two',
            displayName: 'Ada Team',
            emailAliases: ['team@example.com'],
            phoneCount: 0,
          ),
        ],
        hasMore: false,
        searchedAccountCount: 1,
        selectionRequired: true,
      ),
    );
    addTearDown(fake.dispose);

    await tester.pumpWidget(_app(fake, contacts: contacts));
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.6')),
    );
    await _pumpFrames(tester);
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentEmailDraftToContactButton)),
    );
    await _pumpFrames(tester);

    expect(
      find.byKey(const ValueKey(ScenarioKeys.agentContactPickerSheet)),
      findsOneWidget,
    );
    await tester.enterText(
      find.byKey(const ValueKey(ScenarioKeys.agentContactPickerSearchField)),
      'ada',
    );
    await tester.tap(
      find.byKey(const ValueKey(ScenarioKeys.agentContactPickerSearchButton)),
    );
    await _pumpFrames(tester);

    expect(find.text('Ada Lovelace'), findsOneWidget);
    expect(find.text('Ada Team'), findsOneWidget);
    await tester.tap(
      find.byKey(
        const ValueKey('${ScenarioKeys.agentContactPickerEmailPrefix}.0.1'),
      ),
    );
    await _pumpFrames(tester);

    final toField = tester.widget<TextField>(
      find.byKey(const ValueKey(ScenarioKeys.agentEmailDraftToField)),
    );
    expect(
      toField.controller!.text,
      'old.recipient@example.com, ada.work@example.com',
    );
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('artifacts ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        final entries = [
          _entry(id: 1, fileName: 'report.md', isGenerated: true),
          _entry(
            id: 2,
            fileName: 'data.csv',
            previewKind: AgentArtifactPreviewKind.csv,
          ),
          _entry(
            id: 3,
            fileName: 'draft.json',
            mimeType: agentEmailDraftMimeType,
            previewKind: AgentArtifactPreviewKind.emailDraft,
            artifactType: agentEmailDraftArtifactType,
          ),
        ];
        final fake = _FakeArtifactActions(entries);
        addTearDown(fake.dispose);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            agentArtifactEntriesProvider(
              1,
            ).overrideWithValue(AsyncData(entries)),
            agentArtifactsControllerProvider.overrideWithValue(fake),
          ],
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: formFactor.isDesktop ? 600 : 412,
                child: RepaintBoundary(
                  key: const ValueKey('artifact-browser-golden'),
                  child: Builder(
                    builder: (context) => Material(
                      color: context.chroma.surface,
                      child: AgentArtifactBrowserSheet(run: _run()),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(find.text('report.md'), findsOneWidget);
        await expectLater(
          find.byKey(const ValueKey('artifact-browser-golden')),
          matchesGoldenFile(
            'goldens/artifact_browser_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }

  for (final kind in ['table', 'mail', 'cal']) {
    testWidgets('artifact preview $kind light', (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      final entry = switch (kind) {
        'table' => _entry(
          id: 31,
          fileName: 'flat-shortlist.csv',
          previewKind: AgentArtifactPreviewKind.csv,
          mimeType: 'text/csv',
        ),
        'mail' => _entry(
          id: 31,
          fileName: 'email_draft.json',
          mimeType: agentEmailDraftMimeType,
          previewKind: AgentArtifactPreviewKind.emailDraft,
          artifactType: agentEmailDraftArtifactType,
          draftStatus: AgentEmailDraftStatus.editing.jsonName,
        ),
        _ => _entry(
          id: 31,
          fileName: 'calendar_event_draft.json',
          mimeType: agentCalendarEventDraftMimeType,
          previewKind: AgentArtifactPreviewKind.calendarEventDraft,
          artifactType: agentCalendarEventDraftArtifactType,
          draftStatus: AgentCalendarEventDraftStatus.editing.jsonName,
        ),
      };
      final fake = _FakeArtifactActions(
        [entry],
        previews: kind == 'table'
            ? {
                31: _preview(
                  entry,
                  text: 'Name,Price,Area\nFlat A,850,55\nFlat B,720,40',
                  rawText: 'Name,Price,Area\nFlat A,850,55\nFlat B,720,40',
                ),
              }
            : const {},
        drafts: kind == 'mail'
            ? {
                31: const AgentEmailDraft(
                  to: ['ana@example.com'],
                  subject: 'Viewing the flat',
                  body: 'I would like to see the flat this week.',
                ),
              }
            : const {},
        calendarDrafts: kind == 'cal'
            ? {
                31: const AgentCalendarEventDraft(
                  title: 'Flat viewing',
                  startTime: '2026-09-30T09:00:00+02:00',
                  endTime: '2026-09-30T09:30:00+02:00',
                  timeZone: 'Europe/Zagreb',
                  attendees: ['ana@example.com'],
                ),
              }
            : const {},
      );
      addTearDown(fake.dispose);
      await pumpDesignGolden(
        tester,
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        overrides: [
          agentArtifactEntriesProvider(1).overrideWithValue(AsyncData([entry])),
          agentArtifactsControllerProvider.overrideWithValue(fake),
        ],
        home: Scaffold(body: AgentArtifactBrowserSheet(run: _run())),
      );
      await tester.tap(
        find.byKey(
          const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.31'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(entry.fileName), findsWidgets);
      await expectLater(
        find.byType(Overlay).first,
        matchesGoldenFile('goldens/artifact_preview_${kind}_light.png'),
      );
    });
  }
}

Widget _app(
  _FakeArtifactActions fake, {
  GoogleContactRecipientResolver? contacts,
}) {
  return createTestApp(
    overrides: _overrides(fake, contacts: contacts),
    child: Scaffold(body: AgentArtifactBrowserSheet(run: _run())),
  );
}

List<Override> _overrides(
  _FakeArtifactActions fake, {
  GoogleContactRecipientResolver? contacts,
}) {
  return [
    agentArtifactEntriesProvider.overrideWith((_, _) => fake.watch()),
    agentArtifactsControllerProvider.overrideWithValue(fake),
    if (contacts != null)
      googleContactRecipientResolverProvider.overrideWithValue(contacts),
  ];
}

AgentRun _run() {
  final now = DateTime(2026, 6, 8, 12);
  return AgentRun(
    id: 1,
    title: 'Run',
    query: 'query',
    runType: 'agent_orchestrator',
    status: AgentRunStatus.completed,
    createdAt: now,
    updatedAt: now,
    completedAt: now,
    syncId: 'run-1',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

AgentArtifactEntry _entry({
  required int id,
  String fileName = 'artifact.md',
  String? mimeType = 'text/markdown',
  int fileSize = 2048,
  bool isGenerated = false,
  bool canPreview = true,
  AgentArtifactPreviewKind previewKind = AgentArtifactPreviewKind.markdown,
  String? artifactType,
  int? recipientCount,
  int? attachmentCount,
  int? attendeeCount,
  bool? hasCalendarTarget,
  bool? hasSourceContext,
  String? draftStatus,
}) {
  return AgentArtifactEntry(
    id: id,
    fileName: fileName,
    mimeType: mimeType,
    fileSize: fileSize,
    createdAt: DateTime(2026, 6, 8, 12),
    extractionStatus: AgentWorkspaceExtractionStatus.extracted,
    previewKind: previewKind,
    isGenerated: isGenerated,
    canPreview: canPreview,
    artifactType: artifactType,
    recipientCount: recipientCount,
    attachmentCount: attachmentCount,
    attendeeCount: attendeeCount,
    hasCalendarTarget: hasCalendarTarget,
    hasSourceContext: hasSourceContext,
    draftStatus: draftStatus,
  );
}

AgentArtifactPreview _preview(
  AgentArtifactEntry entry, {
  String? text,
  String? rawText,
  bool? isTruncated,
}) {
  return AgentArtifactPreview(
    entry: entry,
    previewKind: entry.previewKind,
    text: text,
    isTruncated: isTruncated ?? (text != null && text.length > 12),
    rawText: rawText,
  );
}

class _FakeArtifactActions implements AgentArtifactActions {
  _FakeArtifactActions(
    List<AgentArtifactEntry> entries, {
    Map<int, AgentArtifactPreview> previews = const {},
    Map<int, AgentEmailDraft> drafts = const {},
    Map<int, AgentCalendarEventDraft> calendarDrafts = const {},
    this.exportResult,
    this.saveSettlement,
    this.refuseSave = false,
  }) : _entries = entries,
       _previews = previews,
       _drafts = Map<int, AgentEmailDraft>.from(drafts),
       _calendarDrafts = Map<int, AgentCalendarEventDraft>.from(calendarDrafts);

  final _controller = StreamController<List<AgentArtifactEntry>>();
  final List<AgentArtifactEntry> _entries;
  final Map<int, AgentArtifactPreview> _previews;
  final Map<int, AgentEmailDraft> _drafts;
  final Map<int, AgentCalendarEventDraft> _calendarDrafts;
  final Future<AgentArtifactTransferResult>? exportResult;
  final Future<void>? saveSettlement;
  final bool refuseSave;
  int saveCalls = 0;
  void Function()? onRevisionRead;
  final expectedRevisions = <int>[];
  final revisions = <int, int>{};
  final copiedIds = <int>[];
  final exportedIds = <int>[];
  final exportOrigins = <Rect?>[];
  final savedDrafts = <int, AgentEmailDraft>{};
  final savedCalendarDrafts = <int, AgentCalendarEventDraft>{};

  Stream<List<AgentArtifactEntry>> watch() async* {
    yield List<AgentArtifactEntry>.unmodifiable(_entries);
    yield* _controller.stream;
  }

  void dispose() {
    _controller.close();
  }

  @override
  Future<AgentWorkspaceFile?> artifactFile({
    required int runId,
    required int fileId,
  }) async {
    onRevisionRead?.call();
    return _RevisionFile(revisions[fileId] ?? 1);
  }

  @override
  Future<AgentArtifactDraft<AgentEmailDraft>?> emailDraft({
    required int runId,
    required int fileId,
  }) async {
    final draft = _drafts[fileId];
    return draft == null
        ? null
        : AgentArtifactDraft(draft: draft, revision: revisions[fileId] ?? 1);
  }

  @override
  Future<AgentArtifactDraft<AgentCalendarEventDraft>?> calendarEventDraft({
    required int runId,
    required int fileId,
  }) async {
    final draft = _calendarDrafts[fileId];
    return draft == null
        ? null
        : AgentArtifactDraft(draft: draft, revision: revisions[fileId] ?? 1);
  }

  @override
  Future<AgentEmailDraftSaveResult> saveEmailDraft({
    required int runId,
    required int fileId,
    required AgentEmailDraft draft,
    required int expectedRevision,
  }) async {
    saveCalls++;
    expectedRevisions.add(expectedRevision);
    await saveSettlement;
    if (expectedRevision != (revisions[fileId] ?? 1)) {
      return const AgentEmailDraftSaveResult(
        status: AgentEmailDraftSaveStatus.unavailable,
      );
    }
    if (refuseSave) {
      return const AgentEmailDraftSaveResult(
        status: AgentEmailDraftSaveStatus.failed,
      );
    }
    final validation = draft.validate();
    if (!validation.isValid) {
      return AgentEmailDraftSaveResult.validationFailed(validation);
    }
    revisions[fileId] = expectedRevision + 1;
    final normalized = draft.normalizedForSave();
    _drafts[fileId] = normalized;
    savedDrafts[fileId] = normalized;
    return const AgentEmailDraftSaveResult(
      status: AgentEmailDraftSaveStatus.saved,
    );
  }

  @override
  Future<AgentCalendarEventDraftSaveResult> saveCalendarEventDraft({
    required int runId,
    required int fileId,
    required AgentCalendarEventDraft draft,
    required int expectedRevision,
  }) async {
    saveCalls++;
    expectedRevisions.add(expectedRevision);
    await saveSettlement;
    if (expectedRevision != (revisions[fileId] ?? 1)) {
      return const AgentCalendarEventDraftSaveResult(
        status: AgentCalendarEventDraftSaveStatus.unavailable,
      );
    }
    if (refuseSave) {
      return const AgentCalendarEventDraftSaveResult(
        status: AgentCalendarEventDraftSaveStatus.failed,
      );
    }
    final validation = draft.validate();
    if (!validation.isValid) {
      return AgentCalendarEventDraftSaveResult.validationFailed(validation);
    }
    revisions[fileId] = expectedRevision + 1;
    final normalized = draft.normalizedForSave();
    _calendarDrafts[fileId] = normalized;
    savedCalendarDrafts[fileId] = normalized;
    return const AgentCalendarEventDraftSaveResult(
      status: AgentCalendarEventDraftSaveStatus.saved,
    );
  }

  @override
  Future<bool> copyPreviewText({
    required int runId,
    required int fileId,
    int maxChars = AgentArtifactsController.previewMaxChars,
  }) async {
    copiedIds.add(fileId);
    return true;
  }

  @override
  Future<AgentArtifactTransferResult> exportArtifact({
    required int runId,
    required int fileId,
    required String dialogTitle,
    Rect? sharePositionOrigin,
  }) async {
    exportedIds.add(fileId);
    exportOrigins.add(sharePositionOrigin);
    return exportResult ??
        const AgentArtifactTransferResult(
          status: AgentArtifactTransferStatus.completed,
        );
  }

  @override
  Future<AgentArtifactPreview?> preview({
    required int runId,
    required int fileId,
    int maxChars = AgentArtifactsController.previewMaxChars,
  }) async {
    return _previews[fileId];
  }
}

class _FakeContactResolver implements GoogleContactRecipientResolver {
  _FakeContactResolver(this.result);

  final GoogleContactRecipientResolution result;
  final requests = <GoogleContactRecipientResolutionRequest>[];

  @override
  Future<GoogleContactRecipientResolution> resolve(
    GoogleContactRecipientResolutionRequest request,
  ) async {
    requests.add(request);
    request.cancellationToken.throwIfCancelled();
    return result;
  }
}

Future<void> _pumpFrames(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

_FakeArtifactActions _draftActions(
  bool calendar, {
  Future<void>? settlement,
  bool refused = false,
}) {
  return _FakeArtifactActions(
    [
      _entry(
        id: 4,
        fileName: 'draft.json',
        mimeType: calendar
            ? agentCalendarEventDraftMimeType
            : agentEmailDraftMimeType,
        previewKind: calendar
            ? AgentArtifactPreviewKind.calendarEventDraft
            : AgentArtifactPreviewKind.emailDraft,
        artifactType: calendar
            ? agentCalendarEventDraftArtifactType
            : agentEmailDraftArtifactType,
      ),
    ],
    drafts: calendar
        ? const {}
        : {
            4: const AgentEmailDraft(
              to: ['a@example.com'],
              subject: 'Subject',
              body: 'Body',
            ),
          },
    calendarDrafts: calendar
        ? {4: const AgentCalendarEventDraft(title: 'Event')}
        : const {},
    saveSettlement: settlement,
    refuseSave: refused,
  );
}

Future<void> _openDraft(
  WidgetTester tester,
  _FakeArtifactActions fake, {
  GoogleContactRecipientResolver? contacts,
}) async {
  await tester.pumpWidget(_app(fake, contacts: contacts));
  await _pumpFrames(tester);
  await tester.tap(
    find.byKey(const ValueKey('${ScenarioKeys.agentArtifactOpenPrefix}.4')),
  );
  await _pumpFrames(tester);
}

class _PendingContactResolver implements GoogleContactRecipientResolver {
  final requests = <GoogleContactRecipientResolutionRequest>[];
  final pending = <Completer<GoogleContactRecipientResolution>>[];
  @override
  Future<GoogleContactRecipientResolution> resolve(
    GoogleContactRecipientResolutionRequest request,
  ) {
    requests.add(request);
    final completer = Completer<GoogleContactRecipientResolution>();
    pending.add(completer);
    return completer.future;
  }
}

GoogleContactRecipientResolution _contactResult(String name) =>
    GoogleContactRecipientResolution(
      candidates: [
        GoogleContactRecipientCandidate(
          accountId: 1,
          contactItemUuid: name,
          displayName: name,
          emailAliases: ['$name@example.com'],
          phoneCount: 0,
        ),
      ],
      hasMore: false,
      searchedAccountCount: 1,
      selectionRequired: true,
    );

class _RevisionFile implements AgentWorkspaceFile {
  _RevisionFile(this.localRevision);
  @override
  final int localRevision;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
