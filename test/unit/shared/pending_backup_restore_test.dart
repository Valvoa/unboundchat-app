// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/shared/providers/pending_backup_restore.dart';

void main() {
  late ProviderContainer container;
  late PendingBackupRestoreNotifier owner;
  setUp(() {
    container = ProviderContainer();
    owner = container.read(pendingBackupRestoreProvider.notifier);
  });
  tearDown(() => container.dispose());

  test(
    'waits for both presentation disposal and partition readiness',
    () async {
      final operation = Completer<RestoreResult>();
      final future = owner.run(() => operation.future);
      final original = container.read(pendingBackupRestoreProvider)!;
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      owner.presentationClosed(original);
      operation.complete(RestoreResult.success());
      await future;
      final completed = container.read(pendingBackupRestoreProvider)!;
      expect(completed.result!.success, isTrue);
      expect(owner.takeForResume(completed), isNull);
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      expect(owner.takeForResume(completed), same(completed));
      expect(owner.takeForResume(completed), isNull);
      completed.release();
      completed.release();
      expect(
        container.read(syncUnlockPromptCoordinatorProvider).suppressionCount,
        0,
      );
    },
  );

  test('partial completion retains only the accepted row counts', () async {
    const summary = RestorePartialSummary(
      restoredAttachmentCount: 1,
      omittedSharedBasenameCount: 2,
      omittedMissingPayloadCount: 1,
    );
    final operation = Completer<RestoreResult>();
    final future = owner.run(() => operation.future);
    final original = container.read(pendingBackupRestoreProvider)!;
    owner.presentationClosed(original);
    operation.complete(RestoreResult.partial(summary: summary));
    await future;
    final pending = container.read(pendingBackupRestoreProvider)!;
    final completed = owner.takeForResume(pending)!;
    expect(completed.result!.success, isTrue);
    expect(completed.result!.isPartial, isTrue);
    expect(completed.result!.partialSummary, same(summary));
    completed.release();
  });

  test('fast result cannot overtake its progress dialog', () async {
    await owner.run(() async => RestoreResult.success());
    final completed = container.read(pendingBackupRestoreProvider)!;
    expect(owner.takeForResume(completed), isNull);
    owner.presentationClosed(completed);
    final ready = container.read(pendingBackupRestoreProvider)!;
    expect(owner.takeForResume(ready), same(ready));
    ready.release();
  });

  test('rejects another restore without executing it', () async {
    final operation = Completer<RestoreResult>();
    final future = owner.run(() => operation.future);
    var calls = 0;
    await expectLater(
      owner.run(() async {
        calls++;
        return RestoreResult.success();
      }),
      throwsStateError,
    );
    expect(calls, 0);
    operation.complete(RestoreResult.success());
    await future;
    container.read(pendingBackupRestoreProvider)!.release();
  });

  test('identity change drops completion and releases suppression', () async {
    final operation = Completer<RestoreResult>();
    final future = owner.run(() => operation.future);
    final original = container.read(pendingBackupRestoreProvider)!;
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('another-test-account'));
    await container.pump();
    expect(container.read(pendingBackupRestoreProvider), isNull);
    expect(
      container.read(syncUnlockPromptCoordinatorProvider).suppressionCount,
      0,
    );
    operation.complete(RestoreResult.success());
    await future;
    owner.presentationClosed(original);
    expect(container.read(pendingBackupRestoreProvider), isNull);
    expect(owner.takeForResume(original), isNull);
  });

  test(
    'a failed result keeps its category without service error content',
    () async {
      await owner.run(
        () async => RestoreResult.failure(
          'synthetic private path',
          BackupErrorType.checksumMismatch,
        ),
      );
      final completed = container.read(pendingBackupRestoreProvider)!;
      expect(completed.result!.success, isFalse);
      expect(completed.result!.errorType, BackupErrorType.checksumMismatch);
      expect(completed.result!.error, isNot(contains('private path')));
      completed.release();
    },
  );

  test('cancelled restore never becomes a success completion', () async {
    final operation = Completer<RestoreResult>();
    final future = owner.run(() => operation.future);
    final original = container.read(pendingBackupRestoreProvider)!;
    owner.presentationClosed(original);
    operation.complete(
      RestoreResult.failure('Cancelled', BackupErrorType.cancelled),
    );
    await future;
    final completed = container.read(pendingBackupRestoreProvider)!;
    expect(completed.result!.success, isFalse);
    expect(completed.result!.errorType, BackupErrorType.cancelled);
    expect(owner.takeForResume(completed), same(completed));
    expect(owner.takeForResume(completed), isNull);
    completed.release();
  });

  test('operation exception becomes a visible failure completion', () async {
    final result = await owner.run(() async => throw StateError('injected'));
    expect(result.success, isFalse);
    final completed = container.read(pendingBackupRestoreProvider)!;
    expect(completed.result!.errorType, BackupErrorType.unknown);
    owner.presentationClosed(completed);
    final ready = container.read(pendingBackupRestoreProvider)!;
    expect(owner.takeForResume(ready), same(ready));
    ready.release();
  });
}
