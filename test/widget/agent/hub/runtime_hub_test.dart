// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/providers/runtime_hub_providers.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/memory_store/legacy_archive_reader.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_assistant_hub.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_keys.dart';
import 'package:unboundchat/features/agent/presentation/hub/runtime_hub_memory_tab.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_soul_store.dart';
import 'package:unboundchat/features/assistant_hub/presentation/screens/assistant_hub_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';
import '../../../helpers/service_failure_logs.dart';
import 'runtime_hub_test_support.dart';

/// Records every repository call the hub makes; nothing else is real.
class _FakeSkills implements SkillRepository {
  _FakeSkills(this.skills);

  final List<SkillPackage> skills;
  final calls = <String>[];

  @override
  Future<SkillRepository> snapshotForScope({int? projectId}) async => this;

  @override
  Future<List<SkillPackage>> all({
    bool includeArchived = false,
    int? projectId,
  }) async => skills;

  @override
  Future<void> setPinned(String name, bool pinned) async =>
      calls.add('pin $name $pinned');

  @override
  Future<void> setState(String name, SkillState state) async =>
      calls.add('state $name ${state.name}');

  @override
  Future<SkillPackage> adopt(String name) async {
    calls.add('adopt $name');
    return skills.firstWhere((skill) => skill.name == name);
  }

  @override
  Future<List<SkillVersionInfo>> versions(String name) async => hubVersions;

  @override
  Future<SkillPackage?> versionSnapshot(String name, int versionNumber) async =>
      hubSkill(name, 'Version $versionNumber of the skill.');

  @override
  Future<SkillCommitResult> rollback(
    String name,
    int versionNumber, {
    required SkillActor actor,
  }) async {
    calls.add('rollback $name $versionNumber ${actor.name}');
    return SkillCommitResult(
      changedNames: [name],
      versions: {name: hubVersions.first.versionNumber + 1},
    );
  }

  @override
  Future<SkillPackage> importPackage(
    SkillPackage package, {
    required SkillProvenance provenance,
  }) async {
    calls.add('import ${package.name} ${provenance.name}');
    return package;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Returns a parsed package for any address, without the network.
class _FakeTransfer extends RuntimeHubSkillTransfer {
  _FakeTransfer(this.package);

  final SkillPackage package;
  final fetched = <String>[];

  @override
  Future<SkillPackage> fetch(String address) async {
    fetched.add(address);
    return package;
  }
}

/// Deletes from a live archive stream the way the real eraser rewrites the
/// file, and records what the hub asked for.
class _FakeEraser implements RuntimeHubArchiveEraser {
  _FakeEraser(this._text);

  String? _text;
  final archive = StreamController<String?>.broadcast(sync: true);
  final deleted = <String>[];
  var deletedAll = 0;

  Stream<String?> get stream async* {
    yield _text;
    yield* archive.stream;
  }

  @override
  Future<int> deleteFact(RuntimeArchivedFact fact) async {
    deleted.add(fact.title);
    _text = removeRuntimeArchivedFacts(_text!, (other) => other == fact);
    archive.add(_text);
    return 1;
  }

  @override
  Future<int> deleteAll() async {
    deletedAll++;
    _text = null;
    archive.add(null);
    return 3;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A widget test that unmounts the hub before it ends, so the timers that
/// toasts and Drift stream closes leave behind fire inside the test.
void hubWidgets(String description, Future<void> Function(WidgetTester) body) {
  testWidgets(description, (tester) async {
    await body(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
  });
}

void main() {
  late AppDatabase db;
  late List<Override> base;

  setUp(() async {
    await initTestPreferences();
    final result = createTestOverrides();
    db = result.db;
    base = result.overrides;
  });

  tearDown(() => db.close());

  Future<void> pumpHub(
    WidgetTester tester, {
    required List<Override> overrides,
    Widget? child,
    RuntimeHubTab tab = RuntimeHubTab.identity,
  }) async {
    tester.view.physicalSize = const Size(900, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: child ?? RuntimeAssistantHubScreen(initialTab: tab),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> settleFrames(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  group('entry point', () {
    hubWidgets('the entry point opens the runtime hub on the matching tab', (
      tester,
    ) async {
      await pumpHub(
        tester,
        overrides: runtimeHubFixtureOverrides(base),
        child: const AssistantHubScreen(initialTab: AssistantHubTab.memories),
      );

      expect(find.byType(RuntimeAssistantHubScreen), findsOneWidget);
      expect(
        tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
        RuntimeHubTab.memory.index,
      );
      expect(
        find.byKey(const ValueKey('assistant-hub-tabs-surface')),
        findsNothing,
      );
    });
  });

  group('identity and personalities', () {
    hubWidgets('shows the built-in identity when there is no SOUL.md', (
      tester,
    ) async {
      await pumpHub(
        tester,
        overrides: runtimeHubFixtureOverrides(
          base,
          soul: RuntimeSoulDocument.missing,
        ),
      );

      expect(find.textContaining('built-in identity'), findsOneWidget);
      // Tags render upper-case; the spoken label keeps the source casing.
      expect(find.text('BUILT-IN'), findsOneWidget);
    });

    hubWidgets('tapping a personality makes it the default for new chats', (
      tester,
    ) async {
      for (final prompt in hubPersonalities) {
        await db
            .into(db.systemPrompts)
            .insert(
              SystemPromptsCompanion.insert(
                name: prompt.name,
                content: prompt.content,
                isDefault: Value(prompt.isDefault),
                isBuiltIn: Value(prompt.isBuiltIn),
                builtInKey: Value(prompt.builtInKey),
              ),
            );
      }
      await pumpHub(tester, overrides: runtimeHubFixtureOverrides(base));

      await tester.tap(find.byKey(ValueKey(RuntimeHubKeys.personality(3))));
      await settleFrames(tester);

      expect(find.text('New chats start as Coach'), findsOneWidget);
      final coach = await (db.select(
        db.systemPrompts,
      )..where((t) => t.id.equals(3))).getSingle();
      expect(coach.isDefault, isTrue);
    });

    hubWidgets('the retired-personas note opens the Skills tab', (
      tester,
    ) async {
      await pumpHub(tester, overrides: runtimeHubFixtureOverrides(base));

      expect(find.byKey(const ValueKey(RuntimeHubKeys.retiredNote)), findsOne);
      await tester.tap(
        find.byKey(const ValueKey(RuntimeHubKeys.retiredOpenSkills)),
      );
      await tester.pump();

      expect(
        tester.widget<IndexedStack>(find.byType(IndexedStack)).index,
        RuntimeHubTab.skills.index,
      );
    });
  });

  group('skills library', () {
    hubWidgets('search and the Archived filter narrow the list', (
      tester,
    ) async {
      await pumpHub(
        tester,
        overrides: runtimeHubFixtureOverrides(base),
        tab: RuntimeHubTab.skills,
      );

      expect(find.byKey(ValueKey(RuntimeHubKeys.skill('tracker'))), findsOne);
      expect(
        find.byKey(ValueKey(RuntimeHubKeys.skill('old-sync-debugging'))),
        findsNothing,
      );

      await tester.enterText(
        find.byKey(const ValueKey(RuntimeHubKeys.skillSearch)),
        'invoice',
      );
      await tester.pump();
      expect(
        find.byKey(ValueKey(RuntimeHubKeys.skill('invoice-follow-up'))),
        findsOne,
      );
      expect(
        find.byKey(ValueKey(RuntimeHubKeys.skill('tracker'))),
        findsNothing,
      );

      await tester.enterText(
        find.byKey(const ValueKey(RuntimeHubKeys.skillSearch)),
        '',
      );
      await tester.pump();
      await tester.ensureVisible(
        find.byKey(ValueKey(RuntimeHubKeys.skillFilter('archived'))),
      );
      await tester.pump();
      await tester.tap(
        find.byKey(ValueKey(RuntimeHubKeys.skillFilter('archived'))),
      );
      await tester.pump();
      expect(
        find.byKey(ValueKey(RuntimeHubKeys.skill('old-sync-debugging'))),
        findsOne,
      );
      expect(
        find.byKey(ValueKey(RuntimeHubKeys.skill('tracker'))),
        findsNothing,
      );
    });

    hubWidgets('detail: pin, adopt, archive with undo, restore a version', (
      tester,
    ) async {
      final repo = _FakeSkills(hubSkills);
      await pumpHub(
        tester,
        overrides: [
          ...runtimeHubFixtureOverrides(base),
          runtimeHubSkillRepositoryProvider.overrideWith((_) async => repo),
        ],
        tab: RuntimeHubTab.skills,
      );

      await tester.tap(
        find.byKey(ValueKey(RuntimeHubKeys.skill('split-flat-hunt'))),
      );
      await settleFrames(tester);
      expect(find.byKey(const ValueKey(RuntimeHubKeys.skillDetail)), findsOne);
      expect(find.textContaining('The agent wrote this skill'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.skillPin)));
      await settleFrames(tester);
      expect(repo.calls, contains('pin split-flat-hunt true'));

      await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.skillAdopt)));
      await settleFrames(tester);
      await tester.tap(find.text('Adopt').last);
      await settleFrames(tester);
      expect(repo.calls, contains('adopt split-flat-hunt'));

      await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.skillArchive)));
      await settleFrames(tester);
      expect(repo.calls, contains('state split-flat-hunt archived'));
      await tester.tap(find.text('Undo'));
      await settleFrames(tester);
      expect(repo.calls.last, 'state split-flat-hunt active');

      await tester.tap(find.byKey(ValueKey(RuntimeHubKeys.skillVersion(2))));
      await settleFrames(tester);
      expect(find.text('Changes since version 1'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey(RuntimeHubKeys.skillVersionRestore)),
      );
      await settleFrames(tester);
      expect(repo.calls, contains('rollback split-flat-hunt 2 user'));
      // The archive toast is still leaving; the next one queues behind it.
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Restored version 2'), findsOneWidget);
    });

    hubWidgets('import from an address is reviewed before it installs', (
      tester,
    ) async {
      final repo = _FakeSkills(hubSkills);
      final transfer = _FakeTransfer(
        hubSkill('meeting-notes', 'Turns a transcript into action items.'),
      );
      await pumpHub(
        tester,
        overrides: [
          ...runtimeHubFixtureOverrides(base),
          runtimeHubSkillRepositoryProvider.overrideWith((_) async => repo),
          runtimeHubSkillTransferProvider.overrideWithValue(transfer),
        ],
        tab: RuntimeHubTab.skills,
      );

      await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.skillImport)));
      await settleFrames(tester);
      await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.importUrl)));
      await settleFrames(tester);

      await tester.enterText(
        find.byKey(const ValueKey(RuntimeHubKeys.importUrlField)),
        'http://example.com/skill.zip',
      );
      await tester.tap(find.text('Download'));
      await settleFrames(tester);
      expect(find.text('Enter a full https:// address.'), findsOneWidget);
      expect(transfer.fetched, isEmpty);

      await tester.enterText(
        find.byKey(const ValueKey(RuntimeHubKeys.importUrlField)),
        'https://example.com/skill.zip',
      );
      await tester.tap(find.text('Download'));
      await settleFrames(tester);

      expect(find.text('Review before importing'), findsOneWidget);
      expect(find.text('meeting-notes'), findsOneWidget);
      expect(repo.calls, isEmpty);
      await tester.tap(
        find.byKey(const ValueKey(RuntimeHubKeys.importConfirm)),
      );
      await settleFrames(tester);
      expect(repo.calls, ['import meeting-notes imported']);
      expect(find.text('Imported meeting-notes'), findsOneWidget);
    });

    hubWidgets('an import whose name is taken cannot be confirmed', (
      tester,
    ) async {
      final repo = _FakeSkills(hubSkills);
      await pumpHub(
        tester,
        overrides: [
          ...runtimeHubFixtureOverrides(base),
          runtimeHubSkillRepositoryProvider.overrideWith((_) async => repo),
          runtimeHubSkillTransferProvider.overrideWithValue(
            _FakeTransfer(hubSkill('tracker', 'A different tracker.')),
          ),
        ],
        tab: RuntimeHubTab.skills,
      );

      await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.skillImport)));
      await settleFrames(tester);
      await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.importUrl)));
      await settleFrames(tester);
      await tester.enterText(
        find.byKey(const ValueKey(RuntimeHubKeys.importUrlField)),
        'https://example.com/tracker.zip',
      );
      await tester.tap(find.text('Download'));
      await settleFrames(tester);

      expect(
        find.textContaining('You already have a skill named tracker'),
        findsOne,
      );
      await tester.tap(
        find.byKey(const ValueKey(RuntimeHubKeys.importConfirm)),
      );
      await settleFrames(tester);
      expect(repo.calls, isEmpty);
    });
  });

  group('memory', () {
    late DriftMemoryRepository memory;

    setUp(() => memory = DriftMemoryRepository(db));

    List<Override> memoryOverrides({FakeProposalSource? proposals}) =>
        runtimeHubFixtureOverrides(
          base,
          memoryRepository: memory,
          proposals: proposals,
        );

    Future<void> seed(HermesMemoryTarget target, List<String> entries) async {
      for (final entry in entries) {
        await memory.addFromArchive(entry, target: target);
      }
    }

    hubWidgets('adds an entry and shows the new budget', (tester) async {
      await pumpHub(
        tester,
        overrides: memoryOverrides(),
        tab: RuntimeHubTab.memory,
      );

      await tester.tap(find.byKey(ValueKey(RuntimeHubKeys.storeAdd('memory'))));
      await settleFrames(tester);
      await tester.enterText(
        find.byKey(const ValueKey(RuntimeHubKeys.entryField)),
        'Invoices go out on the 1st.',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey(RuntimeHubKeys.entrySave)));
      await settleFrames(tester);

      expect((await memory.loadState()).memoryEntries, [
        'Invoices go out on the 1st.',
      ]);
      expect(find.text('Invoices go out on the 1st.'), findsOneWidget);
      expect(find.text('27 / 2,200 characters'), findsOneWidget);
    });

    hubWidgets('an entry over the store limit cannot be saved', (tester) async {
      await seed(HermesMemoryTarget.user, ['x' * 1300]);
      await pumpHub(
        tester,
        overrides: memoryOverrides(),
        tab: RuntimeHubTab.memory,
      );

      await tester.tap(find.byKey(ValueKey(RuntimeHubKeys.storeAdd('user'))));
      await settleFrames(tester);
      await tester.enterText(
        find.byKey(const ValueKey(RuntimeHubKeys.entryField)),
        'y' * 100,
      );
      await tester.pump();

      expect(find.textContaining('characters over the limit'), findsOneWidget);
      final save = tester.widget<Widget>(
        find.byKey(const ValueKey(RuntimeHubKeys.entrySave)),
      );
      expect((save as dynamic).onPressed, isNull);
    });

    hubWidgets('forgetting an entry offers Undo', (tester) async {
      await seed(HermesMemoryTarget.memory, ['Keep me.', 'Forget me.']);
      await pumpHub(
        tester,
        overrides: memoryOverrides(),
        tab: RuntimeHubTab.memory,
      );

      await tester.tap(
        find.byKey(ValueKey(RuntimeHubKeys.entryRemove('memory', 1))),
      );
      await settleFrames(tester);
      expect((await memory.loadState()).memoryEntries, ['Keep me.']);
      expect(find.text('Forgotten'), findsOneWidget);

      await tester.tap(find.text('Undo'));
      await settleFrames(tester);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect((await memory.loadState()).memoryEntries, [
        'Keep me.',
        'Forget me.',
      ]);
    });

    hubWidgets('Add to memory appends an archived fact deterministically', (
      tester,
    ) async {
      await pumpHub(
        tester,
        overrides: memoryOverrides(),
        tab: RuntimeHubTab.memory,
      );

      await tester.tap(find.byKey(ValueKey(RuntimeHubKeys.archivedAdd(0))));
      await settleFrames(tester);

      expect((await memory.loadState()).memoryEntries, [
        'Takes coffee black, no sugar.',
      ]);
      expect(find.text('Added to memory'), findsOneWidget);
      expect(find.text('IN MEMORY'), findsOneWidget);
    });

    hubWidgets('Add to memory explains a full store and writes nothing', (
      tester,
    ) async {
      await seed(HermesMemoryTarget.memory, ['a' * 1900, 'b' * 280]);
      await pumpHub(
        tester,
        overrides: memoryOverrides(),
        tab: RuntimeHubTab.memory,
      );

      await tester.tap(find.byKey(ValueKey(RuntimeHubKeys.archivedAdd(0))));
      await settleFrames(tester);

      expect(find.text('Memory is full'), findsOneWidget);
      expect(find.textContaining('This needs 32 characters'), findsOneWidget);
      expect((await memory.loadState()).memoryEntries, hasLength(2));
    });

    hubWidgets(
      'archive errors retain the logged retry panel inside the sliver',
      (tester) async {
        final logs = captureServiceFailureLogs();
        await pumpHub(
          tester,
          overrides: runtimeHubFixtureOverrides(
            base,
            memoryRepository: memory,
            archiveStream: Stream.error(StateError('private-failure-content')),
          ),
          tab: RuntimeHubTab.memory,
        );
        expect(find.text('Retry'), findsOneWidget);
        expect(
          logs,
          contains(
            allOf(
              contains('event=agent.runtime_hub_load.degraded'),
              contains('entityKind=memory_archive'),
              contains('errorCode=async_read_failed'),
              contains('errorRuntimeType='),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('private-failure-content')));
      },
    );

    hubWidgets('expanded archive mounts only nearby rows', (tester) async {
      final archive = List.generate(
        200,
        (i) => '### Fact $i\nSummary:\nSummary $i\nDetails:\nDetail $i\n',
      ).join('\n');
      await pumpHub(
        tester,
        overrides: runtimeHubFixtureOverrides(
          base,
          memoryRepository: memory,
          archive: archive,
        ),
        tab: RuntimeHubTab.memory,
      );
      final toggle = find.byKey(const ValueKey(RuntimeHubKeys.archiveShowAll));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await settleFrames(tester);
      await tester.ensureVisible(find.text('Fact 0'));
      await tester.tap(find.text('Fact 0'));
      await settleFrames(tester);
      expect(find.text('Detail 0'), findsOneWidget);
      // The far end must stay unmounted until it enters the viewport.
      expect(find.byKey(ValueKey(RuntimeHubKeys.archived(199))), findsNothing);
      final scrollable = find
          .descendant(
            of: find.byType(RuntimeHubMemoryTab),
            matching: find.byType(Scrollable),
          )
          .first;
      final position = tester.state<ScrollableState>(scrollable).position;
      for (var i = 0; i < 5; i++) {
        position.jumpTo(position.maxScrollExtent);
        await settleFrames(tester);
      }
      expect(
        find.byKey(ValueKey(RuntimeHubKeys.archived(199))),
        findsOneWidget,
      );
      position.jumpTo(0);
      await settleFrames(tester);
      expect(find.text('Detail 0'), findsOneWidget);
    });

    hubWidgets(
      'duplicate archive rows retain independent expansion after deletion above',
      (tester) async {
        final eraser = _FakeEraser('''### Remove me
Summary:
First
### Same fact
Summary:
Duplicate
Details:
Expanded details
### Same fact
Summary:
Duplicate
Details:
Expanded details
''');
        await pumpHub(
          tester,
          overrides: runtimeHubFixtureOverrides(
            base,
            memoryRepository: memory,
            archiveStream: eraser.stream,
            archiveEraser: eraser,
          ),
          tab: RuntimeHubTab.memory,
        );
        await tester.tap(find.text('Same fact').first);
        await settleFrames(tester);
        expect(find.text('Expanded details'), findsOneWidget);
        await eraser.deleteFact(parseRuntimeMemoryArchive(eraser._text).first);
        await settleFrames(tester);
        final first = find.byKey(ValueKey(RuntimeHubKeys.archived(0)));
        final second = find.byKey(ValueKey(RuntimeHubKeys.archived(1)));
        expect(
          find.descendant(of: first, matching: find.text('Expanded details')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: second, matching: find.text('Expanded details')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    group('deleting archived memories', () {
      late _FakeEraser eraser;

      setUp(() => eraser = _FakeEraser(hubArchive));

      List<Override> archiveOverrides() => runtimeHubFixtureOverrides(
        base,
        memoryRepository: memory,
        archiveStream: eraser.stream,
        archiveEraser: eraser,
      );

      Finder inDialog(String text) => find.descendant(
        of: find.byType(AppDialog),
        matching: find.text(text),
      );

      Future<void> openFactMenu(WidgetTester tester, int index) async {
        await tester.tap(
          find.byKey(ValueKey(RuntimeHubKeys.archivedMenu(index))),
        );
        await settleFrames(tester);
      }

      hubWidgets('one fact is deleted only after the user confirms', (
        tester,
      ) async {
        await pumpHub(
          tester,
          overrides: archiveOverrides(),
          tab: RuntimeHubTab.memory,
        );
        expect(find.text('Coffee order'), findsOneWidget);

        await openFactMenu(tester, 0);
        await tester.tap(find.text('Delete'));
        await settleFrames(tester);

        expect(inDialog('Delete this old memory?'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(AppDialog),
            matching: find.textContaining(
              '“Coffee order” is deleted from this device',
            ),
          ),
          findsOneWidget,
        );
        expect(eraser.deleted, isEmpty);

        await tester.tap(inDialog('Delete'));
        await settleFrames(tester);

        expect(eraser.deleted, ['Coffee order']);
        expect(find.text('Coffee order'), findsNothing);
        expect(find.text('Hosting choice'), findsOneWidget);
        expect(find.text('Old memory deleted'), findsOneWidget);
      });

      hubWidgets('Cancel keeps the fact and the archive', (tester) async {
        await pumpHub(
          tester,
          overrides: archiveOverrides(),
          tab: RuntimeHubTab.memory,
        );

        await openFactMenu(tester, 1);
        await tester.tap(find.text('Delete'));
        await settleFrames(tester);
        await tester.tap(inDialog('Cancel'));
        await settleFrames(tester);

        await tester.tap(
          find.byKey(const ValueKey(RuntimeHubKeys.archiveMenu)),
        );
        await settleFrames(tester);
        await tester.tap(find.text('Delete old memories'));
        await settleFrames(tester);
        await tester.tap(inDialog('Cancel'));
        await settleFrames(tester);

        expect(eraser.deleted, isEmpty);
        expect(eraser.deletedAll, 0);
        expect(find.byType(AppDialog), findsNothing);
        expect(find.text('Hosting choice'), findsOneWidget);
        expect(
          find.byKey(const ValueKey(RuntimeHubKeys.archive)),
          findsOneWidget,
        );
      });

      hubWidgets('Delete old memories removes the whole archive after an '
          'honest warning', (tester) async {
        await pumpHub(
          tester,
          overrides: archiveOverrides(),
          tab: RuntimeHubTab.memory,
        );

        await tester.tap(
          find.byKey(const ValueKey(RuntimeHubKeys.archiveMenu)),
        );
        await settleFrames(tester);
        await tester.tap(find.text('Delete old memories'));
        await settleFrames(tester);

        expect(inDialog('Delete old memories?'), findsOneWidget);
        final body = find.descendant(
          of: find.byType(AppDialog),
          matching: find.textContaining('If you use sync'),
        );
        expect(body, findsOneWidget);
        expect(
          tester.widget<Text>(body).data,
          allOf(
            contains('/home/memory-archive.md'),
            contains('other devices and the cloud'),
            contains('current memory, tasks, trackers and project notes stay'),
          ),
        );

        await tester.tap(inDialog('Delete'));
        await settleFrames(tester);

        expect(eraser.deletedAll, 1);
        expect(
          find.byKey(const ValueKey(RuntimeHubKeys.archive)),
          findsNothing,
        );
        expect(find.text('Old memories deleted'), findsOneWidget);
        // MEMORY and USER are a different store and stay on screen.
        expect(
          find.byKey(ValueKey(RuntimeHubKeys.store('memory'))),
          findsOneWidget,
        );
      });

      hubWidgets('a fact already in memory can still be deleted', (
        tester,
      ) async {
        await seed(HermesMemoryTarget.memory, [
          'Takes coffee black, no sugar.',
        ]);
        await pumpHub(
          tester,
          overrides: archiveOverrides(),
          tab: RuntimeHubTab.memory,
        );
        expect(find.text('IN MEMORY'), findsOneWidget);

        await openFactMenu(tester, 0);

        expect(find.text('Add to your profile'), findsNothing);
        await tester.tap(find.text('Delete'));
        await settleFrames(tester);
        await tester.tap(inDialog('Delete'));
        await settleFrames(tester);

        expect(eraser.deleted, ['Coffee order']);
        // Deleting the old copy does not touch the memory entry made from it.
        expect((await memory.loadState()).memoryEntries, [
          'Takes coffee black, no sugar.',
        ]);
      });
    });

    hubWidgets('a pending proposal can be approved or discarded', (
      tester,
    ) async {
      final proposals = FakeProposalSource([hubReceipt]);
      await pumpHub(
        tester,
        overrides: memoryOverrides(proposals: proposals),
        tab: RuntimeHubTab.memory,
      );

      expect(find.text('1 change needs your OK'), findsOneWidget);
      await tester.tap(
        find.byKey(ValueKey(RuntimeHubKeys.proposalApprove('job-1', 0))),
      );
      await settleFrames(tester);
      expect(proposals.approved, ['job-1']);
      expect(find.text('Change applied'), findsOneWidget);

      await tester.tap(
        find.byKey(ValueKey(RuntimeHubKeys.proposalDiscard('job-1', 0))),
      );
      await settleFrames(tester);
      expect(proposals.discarded, ['job-1']);
    });

    hubWidgets('an approval that no longer applies says so', (tester) async {
      final proposals = FakeProposalSource([
        hubReceipt,
      ], approveError: StateError('changed'));
      await pumpHub(
        tester,
        overrides: memoryOverrides(proposals: proposals),
        tab: RuntimeHubTab.memory,
      );

      await tester.tap(
        find.byKey(ValueKey(RuntimeHubKeys.proposalApprove('job-1', 0))),
      );
      await settleFrames(tester);

      expect(
        find.textContaining('The entry changed since it was suggested'),
        findsOneWidget,
      );
    });
  });

  Future<void> seedPrompts() async {
    for (final prompt in hubPersonalities) {
      await db
          .into(db.systemPrompts)
          .insert(
            SystemPromptsCompanion.insert(
              name: prompt.name,
              content: prompt.content,
              isDefault: Value(prompt.isDefault),
              isBuiltIn: Value(prompt.isBuiltIn),
              builtInKey: Value(prompt.builtInKey),
            ),
          );
    }
  }

  hubWidgets('Tab reaches a personality card and Enter picks it', (
    tester,
  ) async {
    await seedPrompts();
    await pumpHub(tester, overrides: runtimeHubFixtureOverrides(base));
    final coach = ValueKey(RuntimeHubKeys.personality(3));
    bool focusedOnCoach() {
      var inside = false;
      FocusManager.instance.primaryFocus?.context?.visitAncestorElements((
        element,
      ) {
        if (element.widget.key == coach) inside = true;
        return !inside;
      });
      return inside;
    }

    for (var i = 0; i < 60 && !focusedOnCoach(); i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(focusedOnCoach(), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settleFrames(tester);

    expect(find.text('New chats start as Coach'), findsOneWidget);
  });

  hubWidgets('every tab lays out at 2x text on a phone', (tester) async {
    PlatformUI.debugIsDesktopOverride = false;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    tester.view.physicalSize = const Size(412, 892);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final tab in RuntimeHubTab.values) {
      await tester.pumpWidget(
        createTestApp(
          overrides: runtimeHubFixtureOverrides(base),
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(2)),
              child: RuntimeAssistantHubScreen(initialTab: tab),
            ),
          ),
        ),
      );
      await settleFrames(tester);
      expect(tester.takeException(), isNull, reason: tab.name);
    }
  });

  hubWidgets('every control on every tab keeps a 44-pixel target', (
    tester,
  ) async {
    const guideline = MinimumTapTargetGuideline(
      size: Size(44, 44),
      link: 'design_system/open_rail/README.md#6-global-rules',
    );
    final handle = tester.ensureSemantics();
    for (final tab in RuntimeHubTab.values) {
      await pumpHub(
        tester,
        overrides: runtimeHubFixtureOverrides(base),
        tab: tab,
      );
      await expectLater(tester, meetsGuideline(guideline), reason: tab.name);
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    }
    handle.dispose();
  });
}
