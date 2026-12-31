// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final identity in [
    const LocalDataIdentity.guest(),
    LocalDataIdentity.authenticated('first'),
  ]) {
    ProviderContainer open() {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(identity);
      return container;
    }

    test(
      'lost settings guard ZDR for ${identity.kind.name} until chosen',
      () async {
        SharedPreferences.setMockInitialValues({
          'desktop_settings_lost_v1': true,
        });
        final container = open();
        final notifier = container.read(privacySettingsProvider.notifier);
        await notifier.waitForLoad();
        expect(container.read(zdrEnabledProvider), isTrue);
        await notifier.setZdrEnabled(false);
        final prefs = await LocalDataPreferences.getInstance(identity);
        expect(prefs.getBool('privacy_zdr_enabled'), isFalse);
        expect(
          (await open().read(privacySettingsProvider.notifier).waitForLoad())
              .zdrEnabled,
          isFalse,
        );
      },
    );
    test(
      'lost settings disable remote audio for ${identity.kind.name} until chosen',
      () async {
        SharedPreferences.setMockInitialValues({
          'desktop_settings_lost_v1': true,
        });
        final container = open();
        final notifier = container.read(helperModelSettingsProvider.notifier);
        await notifier.waitForLoad();
        final settings = container.read(helperModelSettingsProvider);
        expect(settings.chatNamingEnabled, isTrue);
        expect(settings.audioPlaybackEnabled, isFalse);
        expect(settings.audioTranscriptionEnabled, isFalse);
        await notifier.setAudioTranscriptionEnabled(true);
        await notifier.setAudioPlaybackEnabled(true);
        final prefs = await LocalDataPreferences.getInstance(identity);
        expect(prefs.getBool('helper_transcription_enabled'), isTrue);
        expect(prefs.getBool('helper_playback_enabled'), isTrue);
        final reopened = open();
        await reopened.read(helperModelSettingsProvider.notifier).waitForLoad();
        expect(
          reopened.read(helperModelSettingsProvider).audioPlaybackEnabled,
          isTrue,
        );
        expect(
          reopened.read(helperModelSettingsProvider).audioTranscriptionEnabled,
          isTrue,
        );
      },
    );
  }
  for (final decision in EntitlementDecision.values) {
    test(
      'saved ZDR stays restrictive while loading for ${decision.name}',
      () async {
        SharedPreferences.setMockInitialValues({'privacy_zdr_enabled': true});
        final preferences = await SharedPreferences.getInstance();
        final gate = Completer<SharedPreferences>();
        final container = ProviderContainer(
          overrides: [
            entitlementAccessProvider.overrideWithValue(
              EntitlementAccessState(pro: decision, sync: decision),
            ),
            localDataSharedPreferencesProvider(
              const LocalDataIdentity.guest(),
            ).overrideWithValue(gate.future),
          ],
        );
        addTearDown(container.dispose);
        final subscription = container.listen(zdrEnabledProvider, (_, _) {});
        addTearDown(subscription.close);
        expect(container.read(zdrEnabledProvider), isTrue);
        gate.complete(preferences);
        final snapshot = await container
            .read(privacySettingsProvider.notifier)
            .waitForLoad();
        expect(snapshot.zdrEnabled, isTrue);
        expect(container.read(zdrEnabledProvider), isTrue);
      },
    );

    test('${decision.name} can enable ZDR and keep it after restart', () async {
      final logs = captureServiceFailureLogs();
      SharedPreferences.setMockInitialValues({});
      ProviderContainer open() => ProviderContainer(
        overrides: [
          entitlementAccessProvider.overrideWithValue(
            EntitlementAccessState(pro: decision, sync: decision),
          ),
        ],
      );
      final first = open();
      try {
        final settings = first.read(privacySettingsProvider.notifier);
        await settings.waitForLoad();
        expect(first.read(zdrEnabledProvider), isFalse);
        await settings.setZdrEnabled(true);
        expect(first.read(zdrEnabledProvider), isTrue);
        final preferences = await SharedPreferences.getInstance();
        expect(preferences.getBool('privacy_zdr_enabled'), isTrue);
      } finally {
        first.dispose();
      }
      SharedPreferences.resetStatic();
      final restarted = open();
      addTearDown(restarted.dispose);
      final policy = await waitForPrivacyPolicy(
        settings: restarted.read(privacySettingsProvider.notifier),
        readProDecision: () => restarted.read(entitlementAccessProvider).pro,
        ownerIsCurrent: () => true,
      );
      expect(policy.zdrEnabled, isTrue);
      expect(policy.isCurrent, isTrue);
      expect(restarted.read(zdrEnabledProvider), isTrue);
      policy.requireRecipient(zeroRetentionQualified: true);
      expect(
        () => policy.requireRecipient(zeroRetentionQualified: false),
        throwsA(
          isA<AiTransferAdmissionException>().having(
            (error) => error.reason,
            'retention refusal',
            AiTransferAdmissionFailure.retentionUnavailable,
          ),
        ),
      );
      for (final source in ['user', 'load']) {
        expect(
          logs,
          contains(
            allOf(
              contains('event=ui.privacy_settings.observed'),
              contains('enabled=true'),
              contains('source=$source'),
            ),
          ),
        );
      }
    });
  }

  ProviderContainer create(Future<SharedPreferences> preferences) {
    final container = ProviderContainer(
      overrides: [
        effectiveProProvider.overrideWithValue(true),
        entitlementAccessProvider.overrideWithValue(
          const EntitlementAccessState(
            pro: EntitlementDecision.granted,
            sync: EntitlementDecision.granted,
          ),
        ),
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWithValue(preferences),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('billing changes never revoke the saved request policy', () async {
    final prefs = _Preferences()..value = true;
    final decision = StateProvider<EntitlementDecision>(
      (_) => EntitlementDecision.granted,
    );
    final container = ProviderContainer(
      overrides: [
        entitlementAccessProvider.overrideWith(
          (ref) => EntitlementAccessState(
            pro: ref.watch(decision),
            sync: EntitlementDecision.denied,
          ),
        ),
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWithValue(Future.value(prefs)),
      ],
    );
    addTearDown(container.dispose);
    final policy = await waitForPrivacyPolicy(
      settings: container.read(privacySettingsProvider.notifier),
      readProDecision: () => container.read(entitlementAccessProvider).pro,
      ownerIsCurrent: () => true,
    );
    for (final next in EntitlementDecision.values) {
      container.read(decision.notifier).state = next;
      expect(container.read(entitlementAccessProvider).pro, next);
      expect(policy.isCurrent, isTrue);
      expect(policy.zdrEnabled, isTrue);
      expect(container.read(zdrEnabledProvider), isTrue);
      expect(prefs.writes, 0);
    }
  });

  test(
    'request policy needs no billing read and still fences its owner',
    () async {
      final prefs = _Preferences()..value = true;
      final container = create(Future.value(prefs));
      var owner = true;
      var reads = 0;
      final policy = await waitForPrivacyPolicy(
        settings: container.read(privacySettingsProvider.notifier),
        readProDecision: () {
          reads++;
          throw StateError('Billing must not control privacy');
        },
        ownerIsCurrent: () => owner,
      );
      expect(policy.zdrEnabled, isTrue);
      expect(policy.isCurrent, isTrue);
      owner = false;
      expect(policy.isCurrent, isFalse);
      expect(
        policy.requireCurrent,
        throwsA(isA<AiTransferAdmissionException>()),
      );
      expect(reads, 0);
    },
  );

  test('request readiness maps load failure to typed unsent refusal', () async {
    final gate = Completer<SharedPreferences>();
    final container = create(gate.future);
    final refused = expectLater(
      waitForPrivacyPolicy(
        settings: container.read(privacySettingsProvider.notifier),
        readProDecision: () => EntitlementDecision.granted,
        ownerIsCurrent: () => true,
      ),
      throwsA(
        isA<AiTransferAdmissionException>().having(
          (error) => error.reason,
          'known unsent reason',
          AiTransferAdmissionFailure.contextChanged,
        ),
      ),
    );
    gate.completeError(StateError('synthetic policy loading failure'));
    await refused;
  });

  test(
    'snapshot awaits authoritative saved value and fences later edits',
    () async {
      final prefs = _Preferences()..value = true;
      final gate = Completer<SharedPreferences>();
      final container = create(gate.future);
      final notifier = container.read(privacySettingsProvider.notifier);
      var done = false;
      final pending = notifier.waitForLoad().then((value) {
        done = true;
        return value;
      });
      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse);
      gate.complete(prefs);
      final old = await pending;
      expect(old.zdrEnabled, isTrue);
      expect(old.isCurrent, isTrue);
      await notifier.setZdrEnabled(false);
      expect(old.isCurrent, isFalse);
      final current = await notifier.waitForLoad();
      expect(current.zdrEnabled, isFalse);
      expect(current.isCurrent, isTrue);
      expect(prefs.reloadCalls, 1);
    },
  );

  test(
    'read failure stays explicit and cannot return a permissive policy',
    () async {
      final gate = Completer<SharedPreferences>();
      final container = create(gate.future);
      final notifier = container.read(privacySettingsProvider.notifier);
      final refused = expectLater(
        notifier.waitForLoad(),
        throwsA(isA<PrivacyPolicyUnavailableException>()),
      );
      gate.completeError(StateError('Synthetic policy storage failure'));
      await refused;
      expect(
        container.read(privacySettingsProvider).resolution,
        PrivacyPolicyResolution.failed,
      );
      expect(container.read(zdrEnabledProvider), isTrue);
      await expectLater(
        notifier.waitForLoad(),
        throwsA(isA<PrivacyPolicyUnavailableException>()),
      );
    },
  );

  test(
    'disposed waiter settles before held preferences and observes late failure',
    () async {
      final gate = Completer<SharedPreferences>();
      final container = ProviderContainer(
        overrides: [
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWithValue(gate.future),
        ],
      );
      final notifier = container.read(privacySettingsProvider.notifier);
      final refused = expectLater(
        notifier.waitForLoad(),
        throwsA(isA<PrivacyPolicyUnavailableException>()),
      );
      container.dispose();
      await refused.timeout(const Duration(seconds: 1));
      gate.completeError(StateError('Synthetic retired storage failure'));
      await Future<void>.delayed(Duration.zero);
    },
  );

  for (final restoreAccess in [false, true]) {
    test(
      restoreAccess
          ? 'held ZDR enable survives billing changes and restoration'
          : 'held ZDR enable survives loss of Pro access',
      () async {
        final prefs = _Preferences();
        final gate = Completer<SharedPreferences>();
        final decision = StateProvider<EntitlementDecision>(
          (_) => EntitlementDecision.granted,
        );
        final container = ProviderContainer(
          overrides: [
            entitlementAccessProvider.overrideWith(
              (ref) => EntitlementAccessState(
                pro: ref.watch(decision),
                sync: EntitlementDecision.denied,
              ),
            ),
            localDataSharedPreferencesProvider(
              const LocalDataIdentity.guest(),
            ).overrideWithValue(gate.future),
          ],
        );
        addTearDown(container.dispose);
        final notifier = container.read(privacySettingsProvider.notifier);
        final save = notifier.setZdrEnabled(true);
        await Future<void>.delayed(Duration.zero);
        expect(prefs.writes, 0);
        container.read(decision.notifier).state = EntitlementDecision.denied;
        expect(container.read(effectiveProProvider), isFalse);
        if (restoreAccess) {
          container.read(decision.notifier).state = EntitlementDecision.granted;
          expect(container.read(effectiveProProvider), isTrue);
        }
        gate.complete(prefs);
        await save;
        expect(prefs.writes, 1);
        expect(prefs.value, isTrue);
        expect(container.read(privacySettingsProvider).zdrEnabled, isTrue);
        expect(container.read(privacySettingsProvider).isResolved, isTrue);
        expect((await notifier.waitForLoad()).zdrEnabled, isTrue);
        await notifier.setZdrEnabled(false);
        expect(prefs.value, isFalse);
      },
    );
  }

  test('held old load cannot overwrite an authoritative user edit', () async {
    final prefs = _Preferences()..value = false;
    final gate = Completer<SharedPreferences>();
    final container = create(gate.future);
    final notifier = container.read(privacySettingsProvider.notifier);
    final oldWaiter = expectLater(
      notifier.waitForLoad(),
      throwsA(isA<PrivacyPolicyUnavailableException>()),
    );
    final save = notifier.setZdrEnabled(true);
    await oldWaiter.timeout(const Duration(seconds: 1));
    gate.complete(prefs);
    await save;
    final current = await notifier.waitForLoad();
    expect(current.zdrEnabled, isTrue);
    expect(container.read(privacySettingsProvider).isResolved, isTrue);
    expect(prefs.writes, 1);
  });

  for (final mode in ['false_ack', 'reload_failure', 'readback_mismatch']) {
    test('$mode is a visible failed save with no policy authority', () async {
      final prefs = _Preferences();
      final container = create(Future.value(prefs));
      final notifier = container.read(privacySettingsProvider.notifier);
      await notifier.waitForLoad();
      prefs.mode = mode;
      await expectLater(
        notifier.setZdrEnabled(true),
        throwsA(isA<PrivacyPolicyUnavailableException>()),
      );
      expect(
        container.read(privacySettingsProvider).resolution,
        PrivacyPolicyResolution.failed,
      );
      expect(container.read(zdrEnabledProvider), isTrue);
      await expectLater(
        notifier.waitForLoad(),
        throwsA(isA<PrivacyPolicyUnavailableException>()),
      );
    });
  }

  test(
    'partition close joins held actual write after registration lease releases',
    () async {
      final prefs = _Preferences()..writeGate = Completer<bool>();
      final container = create(Future.value(prefs));
      final notifier = container.read(privacySettingsProvider.notifier);
      await notifier.waitForLoad();
      final refused = expectLater(
        notifier.setZdrEnabled(true),
        throwsA(isA<PrivacyPolicyUnavailableException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(prefs.writes, 1);
      var closed = false;
      final close = container
          .read(localDataWorkAdmissionBarrierProvider)
          .closeAndWait()
          .then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      prefs.writeGate!.complete(true);
      await refused;
      await close;
      expect(closed, isTrue);
    },
  );

  test(
    'same identity graph replacement and reconstruction fence old snapshots',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = _Preferences()..value = true;
      final container = create(Future.value(prefs));
      var notifier = container.read(privacySettingsProvider.notifier);
      final old = await notifier.waitForLoad();
      final admission = container.read(localDataWorkAdmissionBarrierProvider);
      await admission.closeAndWait();
      admission.open(const LocalDataIdentity.guest());
      expect(old.isCurrent, isFalse);
      container.invalidate(privacySettingsProvider);
      notifier = container.read(privacySettingsProvider.notifier);
      final current = await notifier.waitForLoad();
      expect(current.isCurrent, isTrue);
      expect(old.isCurrent, isFalse);
      container.invalidate(privacySettingsProvider);
      expect(current.isCurrent, isFalse);
    },
  );
}

class _Preferences implements SharedPreferences {
  bool value = false;
  String? mode;
  int writes = 0;
  int reloadCalls = 0;
  Completer<bool>? writeGate;

  @override
  bool? getBool(String key) => value;

  @override
  Future<bool> setBool(String key, bool proposed) async {
    writes++;
    if (mode == 'false_ack') return false;
    final acknowledged = await (writeGate?.future ?? Future.value(true));
    if (acknowledged && mode != 'readback_mismatch') value = proposed;
    return acknowledged;
  }

  @override
  Future<void> reload() async {
    reloadCalls++;
    if (mode == 'reload_failure') {
      throw StateError('Synthetic readback failure');
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
