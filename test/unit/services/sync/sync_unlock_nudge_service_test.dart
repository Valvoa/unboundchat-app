// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/sync/sync_unlock_nudge_service.dart';

void main() {
  test(
    'skip waits for both launch and time thresholds before re-prompting',
    () async {
      var now = DateTime.utc(2026, 8, 5);
      SharedPreferences.setMockInitialValues({});
      final service = SyncUnlockNudgeService(now: () => now);

      await service.recordAppOpen();
      expect(await service.shouldShowPrompt(), isTrue);
      await service.recordPromptShown();
      await service.recordDismissed();

      for (var i = 1; i < SyncUnlockNudgeService.repromptLaunchInterval; i++) {
        now = now.add(const Duration(days: 1));
        await service.recordAppOpen();
        expect(await service.shouldShowPrompt(), isFalse);
      }

      now = now.add(const Duration(days: 1));
      await service.recordAppOpen();
      expect(await service.shouldShowPrompt(), isTrue);

      // Launch threshold alone: time is already met with a margin.
      await service.recordPromptShown();
      await service.recordDismissed();
      now = now
          .add(SyncUnlockNudgeService.minimumPromptInterval)
          .add(const Duration(days: 1));
      for (var i = 1; i < SyncUnlockNudgeService.repromptLaunchInterval; i++) {
        await service.recordAppOpen();
      }
      expect(await service.shouldShowPrompt(), isFalse);
      await service.recordAppOpen();
      expect(await service.shouldShowPrompt(), isTrue);

      // Time threshold alone: launches are already met with a margin.
      await service.recordPromptShown();
      await service.recordDismissed();
      for (var i = 0; i <= SyncUnlockNudgeService.repromptLaunchInterval; i++) {
        await service.recordAppOpen();
      }
      now = now
          .add(SyncUnlockNudgeService.minimumPromptInterval)
          .subtract(const Duration(seconds: 1));
      expect(await service.shouldShowPrompt(), isFalse);
      now = now.add(const Duration(seconds: 1));
      expect(await service.shouldShowPrompt(), isTrue);
    },
  );

  test(
    'dismissal cap stops automatic prompts until the lock resolves',
    () async {
      var now = DateTime.utc(2026, 1, 1);
      SharedPreferences.setMockInitialValues({});
      final service = SyncUnlockNudgeService(now: () => now);

      for (var i = 0; i < SyncUnlockNudgeService.maxDismissals; i++) {
        await service.recordAppOpen();
        expect(await service.shouldShowPrompt(), isTrue);
        await service.recordPromptShown();
        await service.recordDismissed();
        now = now.add(SyncUnlockNudgeService.minimumPromptInterval);
        for (
          var launch = 1;
          launch < SyncUnlockNudgeService.repromptLaunchInterval;
          launch++
        ) {
          await service.recordAppOpen();
        }
      }

      // Launch and time thresholds are both met here; only the cap refuses.
      await service.recordAppOpen();
      expect(await service.shouldShowPrompt(), isFalse);
      await service.recordResolved();
      expect(await service.shouldShowPrompt(), isTrue);
    },
  );
}
