// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/helpers/helper_model_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('only choosing the default pins it across sync and restart', () async {
    final initial = ProviderContainer();
    final notifier = initial.read(helperModelSettingsProvider.notifier);
    await notifier.waitForLoad();
    await notifier.fromJson(const HelperModelSettings().toJson());
    expect(initial.read(helperModelSettingsProvider).followsChat, isTrue);
    await notifier.setChatNamingModelKey(HelperModelSettings.defaultNamingKey);
    await notifier.setAudioPlaybackModelKey('google:other');
    expect(
      HelperModelSettings.fromJson(notifier.toJson()).followsChat,
      isFalse,
    );
    initial.dispose();
    final restored = ProviderContainer();
    addTearDown(restored.dispose);
    await restored.read(helperModelSettingsProvider.notifier).waitForLoad();
    final settings = restored.read(helperModelSettingsProvider);
    expect(settings.chatNamingModelKey, HelperModelSettings.defaultNamingKey);
    expect(settings.followsChat, isFalse);
  });

  for (final imported in [false, true]) {
    test('explicit unset survives restart (sync: $imported)', () async {
      var container = ProviderContainer();
      final notifier = container.read(helperModelSettingsProvider.notifier);
      await notifier.waitForLoad();
      expect(
        container.read(helperModelSettingsProvider).chatNamingModelKey,
        const HelperModelSettings().chatNamingModelKey,
      );
      if (imported) {
        await notifier.fromJson({
          'chatNamingEnabled': true,
          'audioTranscriptionEnabled': true,
          'audioPlaybackEnabled': false,
        });
      } else {
        await notifier.setChatNamingModelKey(null);
        await notifier.setAudioTranscriptionModelKey(null);
        await notifier.setAudioPlaybackModelKey(null);
        await notifier.setAudioPlaybackEnabled(false);
      }
      container.dispose();
      container = ProviderContainer();
      addTearDown(container.dispose);
      await container.read(helperModelSettingsProvider.notifier).waitForLoad();
      final settings = container.read(helperModelSettingsProvider);
      expect(settings.chatNamingModelKey, isNull);
      expect(settings.audioTranscriptionModelKey, isNull);
      expect(settings.audioPlaybackModelKey, isNull);
      expect(settings.chatNamingEnabled, true);
      expect(settings.audioTranscriptionEnabled, true);
      expect(settings.audioPlaybackEnabled, false);
    });
  }
}
