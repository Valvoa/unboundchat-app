// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart'
    hide systemPromptByIdProvider;
import 'package:unboundchat/features/settings/presentation/providers/system_prompt_provider.dart';

import '../../../helpers/test_database.dart';

void main() {
  late AppDatabase localDb;
  late AppDatabase remoteDb;
  late SystemPromptRepository local;
  late SystemPromptRepository remote;
  late ProviderContainer container;
  late SystemPrompt remoteA;
  late SystemPrompt remoteB;
  late SystemPrompt localA;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    localDb = createTestDatabase();
    remoteDb = createTestDatabase();
    local = SystemPromptRepository(localDb);
    remote = SystemPromptRepository(remoteDb);
    remoteA = await remote.createPrompt(
      name: 'Persona A',
      content: 'Original instructions',
      isDefault: true,
    );
    remoteB = await remote.createPrompt(name: 'Persona B', content: 'Other');
    await local.importPromptsDocument(await remote.exportPromptsDocument());
    localA = (await local.getAllPrompts()).singleWhere(
      (prompt) => prompt.syncId == remoteA.syncId,
    );
    container = ProviderContainer(
      overrides: [systemPromptRepositoryProvider.overrideWithValue(local)],
    );
  });

  tearDown(() async {
    container.dispose();
    await localDb.close();
    await remoteDb.close();
  });

  test(
    'a synced default change refreshes an already primed provider',
    () async {
      final updated = Completer<SystemPrompt?>();
      container.listen(defaultSystemPromptProvider, (_, value) {
        if (value.asData?.value?.syncId == remoteB.syncId &&
            !updated.isCompleted) {
          updated.complete(value.asData!.value);
        }
      });
      expect(
        (await container.read(defaultSystemPromptProvider.future))?.syncId,
        remoteA.syncId,
      );

      await remote.setDefaultPrompt(remoteB.id);
      await local.importPromptsDocument(await remote.exportPromptsDocument());

      expect(
        (await updated.future.timeout(const Duration(seconds: 3)))?.syncId,
        remoteB.syncId,
      );
      // Changing the default must not remove or replace existing assignments.
      expect((await local.getPromptById(localA.id))?.syncId, remoteA.syncId);
    },
  );

  test('synced edits and deletion refresh an already primed detail', () async {
    final provider = systemPromptByIdProvider(localA.id);
    final edited = Completer<SystemPrompt?>();
    final deleted = Completer<void>();
    container.listen(provider, (_, value) {
      final data = value.asData;
      if (data == null) return;
      if (data.value?.content == 'Remote edit' && !edited.isCompleted) {
        edited.complete(data.value);
      }
      if (data.value == null && !deleted.isCompleted) deleted.complete();
    });
    expect(
      (await container.read(provider.future))?.content,
      'Original instructions',
    );

    await remote.updatePrompt(id: remoteA.id, content: 'Remote edit');
    await local.importPromptsDocument(await remote.exportPromptsDocument());
    expect(
      (await edited.future.timeout(const Duration(seconds: 3)))?.content,
      'Remote edit',
    );

    await remote.deletePrompt(remoteA.id);
    await local.importPromptsDocument(await remote.exportPromptsDocument());
    await deleted.future.timeout(const Duration(seconds: 3));
    expect(await container.read(provider.future), isNull);
  });

  test('repository replacement detaches the previous prompt stream', () async {
    container.listen(defaultSystemPromptProvider, (_, _) {});
    final detail = systemPromptByIdProvider(localA.id);
    container.listen(detail, (_, _) {});
    expect(
      (await container.read(defaultSystemPromptProvider.future))?.syncId,
      remoteA.syncId,
    );
    await container.read(detail.future);

    // The replacement partition has different defaults and row content.
    await remote.setDefaultPrompt(remoteB.id);
    await remote.updatePrompt(id: localA.id, content: 'Other partition');
    container.updateOverrides([
      systemPromptRepositoryProvider.overrideWithValue(remote),
    ]);
    await container.pump();
    expect(
      (await container.read(defaultSystemPromptProvider.future))?.syncId,
      remoteB.syncId,
    );
    expect((await container.read(detail.future))?.content, 'Other partition');

    await local.clearDefaultPrompt();
    await local.updatePrompt(id: localA.id, content: 'Retired partition');
    await container.pump();
    expect(
      (await container.read(defaultSystemPromptProvider.future))?.syncId,
      remoteB.syncId,
    );
    expect((await container.read(detail.future))?.content, 'Other partition');
  });
}
