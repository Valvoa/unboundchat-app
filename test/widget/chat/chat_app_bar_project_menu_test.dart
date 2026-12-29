// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/projects/presentation/providers/project_providers.dart';
import 'package:unboundchat/features/projects/presentation/widgets/project_picker_sheet.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

Future<void> Function()? _closeDatabaseOwner;

void _projectWidgets(String name, WidgetTesterCallback body) {
  testWidgets(name, (tester) async {
    try {
      await body(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      final close = _closeDatabaseOwner;
      _closeDatabaseOwner = null;
      if (close != null) await tester.runAsync(close);
    }
  });
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  _projectWidgets(
    'inherited project is visible, can be cleared, and leaves model room',
    (tester) async {
      _viewport(tester, false);
      final setup = createTestOverrides();
      _closeDatabaseOwner = setup.db.close;
      addTearDown(setup.db.close);
      final project = await insertTestProject(
        setup.db,
        name: 'Стройка дома and a long project name',
      );
      const model = UnifiedModel(
        id: 'gpt-4o',
        name: 'OpenAI: GPT-4o',
        provider: ApiProviderType.openRouter,
        contextLength: 128000,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides,
            ...streamOverrides(projects: [project]),
            selectedModelProvider.overrideWithValue(model),
          ],
          child: ChatScreen(initialProjectId: project.id),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text(project.name), findsOneWidget);
      expect(
        tester
            .getSize(
              find
                  .ancestor(
                    of: find.text(project.name),
                    matching: find.byType(Interactive),
                  )
                  .first,
            )
            .height,
        greaterThanOrEqualTo(44),
      );
      final rich = find.descendant(
        of: find.byKey(const ValueKey('chat-model-label')),
        matching: find.byType(RichText),
      );
      final paragraph = tester.renderObject<RenderParagraph>(rich);
      expect(paragraph.didExceedMaxLines, isFalse);
      await tester.tap(find.text(project.name));
      await tester.pumpAndSettle();
      expect(find.byType(ProjectPickerSheet), findsOneWidget);
      await tester.tap(find.text('Detach project'));
      await tester.pumpAndSettle();
      expect(find.text(project.name), findsNothing);
      final bar = tester.widget<ChatAppBar>(find.byType(ChatAppBar));
      expect(bar.pendingProjectId, isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  for (final desktop in [false, true]) {
    _projectWidgets('new chat screen keeps the project pick desktop=$desktop', (
      tester,
    ) async {
      _viewport(tester, desktop);
      final setup = createTestOverrides();
      _closeDatabaseOwner = setup.db.close;
      addTearDown(setup.db.close);
      final project = await insertTestProject(setup.db, name: 'Client Launch');
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides,
            projectRepositoryProvider.overrideWith(
              (ref) => ProjectRepository(
                setup.db,
                workspaceStorage: () async => WorkspaceStoragePaths(
                  Directory.systemTemp,
                  identity: setup.db.localDataIdentity,
                  admission: ref.read(localDataWorkAdmissionBarrierProvider),
                ),
              ),
            ),
            ...streamOverrides(projects: [project]),
          ],
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: Scaffold(body: ChatScreen(desktopEmbedded: desktop)),
            ),
          ),
        ),
      );
      await _openMenu(tester);
      await tester.tap(find.text('Attach to project'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Client Launch'));
      await tester.pumpAndSettle();
      expect(find.byType(ProjectPickerSheet), findsNothing);
      expect(find.text('Client Launch'), findsOneWidget);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatAppBar)),
      );
      expect(
        await container
            .read(conversationRepositoryProvider)
            .getAllConversations(),
        isEmpty,
      );
      await _openMenu(tester);
      expect(find.text('Change project'), findsOneWidget);
      expect(find.text('Project files'), findsOneWidget);
      expect(find.text('Projects'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    for (final saved in [false, true]) {
      for (final attached in [false, true]) {
        _projectWidgets(
          'project menu desktop=$desktop saved=$saved attached=$attached',
          (tester) async {
            _viewport(tester, desktop);
            final setup = createTestOverrides();
            _closeDatabaseOwner = setup.db.close;
            addTearDown(setup.db.close);
            final project = buildTestProject(id: 9, name: 'Client Launch');
            final conversation = buildTestConversation(
              id: 7,
            ).copyWith(projectId: Value(attached ? project.id : null));
            await tester.pumpWidget(
              createTestApp(
                overrides: [
                  ...setup.overrides,
                  projectRepositoryProvider.overrideWith(
                    (ref) => ProjectRepository(
                      setup.db,
                      workspaceStorage: () async => WorkspaceStoragePaths(
                        Directory.systemTemp,
                        identity: setup.db.localDataIdentity,
                        admission: ref.read(
                          localDataWorkAdmissionBarrierProvider,
                        ),
                      ),
                    ),
                  ),
                  ...streamOverrides(),
                  conversationProvider.overrideWith(
                    (_, _) async => conversation,
                  ),
                  projectByIdProvider.overrideWith(
                    (_, _) => Stream.value(project),
                  ),
                ],
                child: Scaffold(
                  body: ChatAppBar(
                    onSearchPressed: () {},
                    onMenuPressed: desktop ? null : () {},
                    conversationId: saved ? conversation.id : null,
                    pendingProjectId: !saved && attached ? project.id : null,
                    onPendingProjectChanged: (_) {},
                  ),
                ),
              ),
            );
            await _openMenu(tester);
            expect(find.text('Projects'), findsNothing);
            expect(
              find.text(attached ? 'Change project' : 'Attach to project'),
              findsOneWidget,
            );
            expect(find.text('Attach project'), findsNothing);
            expect(
              find.text('Project files'),
              attached ? findsOneWidget : findsNothing,
            );
            expect(tester.takeException(), isNull);
          },
        );
      }

      _projectWidgets(
        'attach and detach via menu desktop=$desktop saved=$saved',
        (tester) async {
          _viewport(tester, desktop);
          final setup = createTestOverrides();
          _closeDatabaseOwner = setup.db.close;
          addTearDown(setup.db.close);
          final project = await insertTestProject(
            setup.db,
            name: 'Client Launch',
          );
          final conversation = saved
              ? await insertTestConversation(setup.db)
              : null;
          int? pendingProjectId;
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...setup.overrides,
                projectRepositoryProvider.overrideWith(
                  (ref) => ProjectRepository(
                    setup.db,
                    workspaceStorage: () async => WorkspaceStoragePaths(
                      Directory.systemTemp,
                      identity: setup.db.localDataIdentity,
                      admission: ref.read(
                        localDataWorkAdmissionBarrierProvider,
                      ),
                    ),
                  ),
                ),
                ...streamOverrides(projects: [project]),
              ],
              child: StatefulBuilder(
                builder: (context, setState) => Scaffold(
                  body: ChatAppBar(
                    onSearchPressed: () {},
                    onMenuPressed: desktop ? null : () {},
                    conversationId: conversation?.id,
                    pendingProjectId: pendingProjectId,
                    onPendingProjectChanged: (id) =>
                        setState(() => pendingProjectId = id),
                  ),
                ),
              ),
            ),
          );
          await _openMenu(tester);
          await tester.tap(find.text('Attach to project'));
          await tester.pumpAndSettle();
          expect(find.byType(ProjectPickerSheet), findsOneWidget);
          expect(find.text('Attach to project'), findsOneWidget);
          await tester.tap(find.text('Client Launch'));
          await tester.pumpAndSettle();
          expect(find.byType(ProjectPickerSheet), findsNothing);
          expect(find.text('Client Launch'), findsOneWidget);
          if (!saved) expect(pendingProjectId, project.id);

          await _openMenu(tester);
          await tester.tap(find.text('Change project'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Detach project'));
          await tester.pumpAndSettle();
          expect(find.text('Client Launch'), findsNothing);
          if (!saved) expect(pendingProjectId, isNull);
          await _openMenu(tester);
          expect(find.text('Attach to project'), findsOneWidget);
          expect(find.text('Project files'), findsNothing);
          expect(tester.takeException(), isNull);
        },
      );
    }

    for (final brightness in Brightness.values) {
      _projectWidgets('new chat menu golden desktop=$desktop $brightness', (
        tester,
      ) async {
        _viewport(tester, desktop);
        final setup = createTestOverrides();
        _closeDatabaseOwner = setup.db.close;
        addTearDown(setup.db.close);
        await tester.pumpWidget(
          createTestApp(
            theme: AppTheme.fromSeed(
              brightness == Brightness.light
                  ? AccentPresets.defaultSeed
                  : AccentPresets.all[6].color,
              brightness,
            ),
            overrides: [
              ...setup.overrides,
              projectRepositoryProvider.overrideWith(
                (ref) => ProjectRepository(
                  setup.db,
                  workspaceStorage: () async => WorkspaceStoragePaths(
                    Directory.systemTemp,
                    identity: setup.db.localDataIdentity,
                    admission: ref.read(localDataWorkAdmissionBarrierProvider),
                  ),
                ),
              ),
              ...streamOverrides(),
            ],
            child: Scaffold(
              body: ChatAppBar(
                onSearchPressed: () {},
                onMenuPressed: desktop ? null : () {},
                onPendingProjectChanged: (_) {},
              ),
            ),
          ),
        );
        await _openMenu(tester);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/new_chat_menu_${brightness.name}_${desktop ? 'desktop' : 'phone'}.png',
          ),
        );
      });
    }
  }

  _projectWidgets(
    'new chat attachment opens with keyboard and reduced motion',
    (tester) async {
      _viewport(tester, true);
      final setup = createTestOverrides();
      _closeDatabaseOwner = setup.db.close;
      addTearDown(setup.db.close);
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides,
            projectRepositoryProvider.overrideWith(
              (ref) => ProjectRepository(
                setup.db,
                workspaceStorage: () async => WorkspaceStoragePaths(
                  Directory.systemTemp,
                  identity: setup.db.localDataIdentity,
                  admission: ref.read(localDataWorkAdmissionBarrierProvider),
                ),
              ),
            ),
            ...streamOverrides(),
          ],
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                disableAnimations: true,
                textScaler: const TextScaler.linear(2),
              ),
              child: Scaffold(
                body: ChatAppBar(
                  onSearchPressed: () {},
                  onPendingProjectChanged: (_) {},
                ),
              ),
            ),
          ),
        ),
      );
      await _openMenu(tester);
      expect(find.bySemanticsLabel('Attach to project'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(ProjectPickerSheet), findsOneWidget);
      expect(tester.takeException(), isNull);
      handle.dispose();
    },
  );

  _projectWidgets('German menu and picker describe attaching to a project', (
    tester,
  ) async {
    final setup = createTestOverrides();
    _closeDatabaseOwner = setup.db.close;
    addTearDown(setup.db.close);
    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: [
          ...setup.overrides,
          projectRepositoryProvider.overrideWith(
            (ref) => ProjectRepository(
              setup.db,
              workspaceStorage: () async => WorkspaceStoragePaths(
                Directory.systemTemp,
                identity: setup.db.localDataIdentity,
                admission: ref.read(localDataWorkAdmissionBarrierProvider),
              ),
            ),
          ),
          ...streamOverrides(),
        ],
        child: Scaffold(
          body: ChatAppBar(
            onSearchPressed: () {},
            onPendingProjectChanged: (_) {},
          ),
        ),
      ),
    );
    await _openMenu(tester);
    expect(find.text('An Projekt anhängen'), findsOneWidget);
    await tester.tap(find.text('An Projekt anhängen'));
    await tester.pumpAndSettle();
    expect(find.byType(ProjectPickerSheet), findsOneWidget);
    expect(find.text('An Projekt anhängen'), findsOneWidget);
  });

  test('all locales provide the attachment action', () {
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = lookupAppLocalizations(locale);
      expect(l10n.attachProject, isNotEmpty, reason: '$locale');
      if (locale.languageCode != 'en') {
        expect(
          l10n.attachProject,
          isNot('Attach to project'),
          reason: '$locale',
        );
      }
    }
  });
}

Future<void> _openMenu(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.tap(find.byIcon(AppIcons.moreVert));
  await tester.pumpAndSettle();
}

void _viewport(WidgetTester tester, bool desktop) {
  PlatformUI.debugIsDesktopOverride = desktop;
  addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
  tester.view.physicalSize = desktop
      ? const Size(1280, 800)
      : const Size(412, 892);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}
