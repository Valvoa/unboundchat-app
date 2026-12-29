// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

void main() {
  test(
    'foreground sync lock publishes synchronously and survives engine invalidation',
    () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final changes = <bool>[];
      final subscription = container.listen(
        globalSyncLockProvider,
        (_, next) => changes.add(next),
      );
      final lock = container.read(globalSyncLockProvider.notifier);
      expect(container.read(globalSyncLockProvider), isFalse);
      lock.state = true;
      expect(changes, [true]);
      container.invalidate(syncServiceProvider);
      expect(container.read(globalSyncLockProvider), isTrue);
      expect(container.read(globalSyncLockProvider.notifier), same(lock));
      subscription.close();
      expect(container.read(globalSyncLockProvider), isTrue);
      lock.state = false;
      expect(container.read(globalSyncLockProvider), isFalse);
    },
  );

  test(
    'prompt and attachment choices survive leaving their observing route',
    () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final prompt = container.listen(passphrasePromptShownProvider, (_, _) {});
      final attachments = container.listen(
        attachmentSyncEnabledProvider,
        (_, _) {},
      );
      expect(container.read(passphrasePromptShownProvider), isFalse);
      expect(container.read(attachmentSyncEnabledProvider), isFalse);
      container.read(passphrasePromptShownProvider.notifier).state = true;
      container.read(attachmentSyncEnabledProvider.notifier).state = true;
      prompt.close();
      attachments.close();
      expect(container.read(passphrasePromptShownProvider), isTrue);
      expect(container.read(attachmentSyncEnabledProvider), isTrue);
      container.invalidate(passphrasePromptShownProvider);
      container.invalidate(attachmentSyncEnabledProvider);
      expect(container.read(passphrasePromptShownProvider), isFalse);
      expect(container.read(attachmentSyncEnabledProvider), isFalse);
    },
  );
}
