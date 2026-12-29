// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';
import 'package:unboundchat/services/hermes/hermes_preview_veto.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';

import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'unavailable preferences keep notification content private and log',
    () async {
      final logs = captureServiceFailureLogs();
      final container = ProviderContainer(
        overrides: [
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWith(
            (_) => Future.error(MissingPluginException('unavailable')),
          ),
        ],
      );
      addTearDown(container.dispose);
      final settings = container.read(
        notificationContentVisibilityProvider.notifier,
      );
      expect(await settings.current(), NotificationContentVisibility.anonymous);
      expect(
        logs.any(
          (line) =>
              line.contains(
                'event=agent.run_notification_initialization.degraded',
              ) &&
              line.contains('operation=content_settings_load'),
        ),
        isTrue,
      );
    },
  );

  for (final throwsError in [false, true]) {
    test(
      'failed write preserves saved state and logs ($throwsError)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final previous = SharedPreferencesStorePlatform.instance;
        final store = _HeldWriteStore();
        SharedPreferencesStorePlatform.instance = store;
        addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
        final logs = captureServiceFailureLogs();
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final settings = container.read(
          notificationContentVisibilityProvider.notifier,
        );
        expect(
          await settings.current(),
          NotificationContentVisibility.showContent,
        );
        final write = settings.setVisibility(
          NotificationContentVisibility.anonymous,
        );
        final result = expectLater(write, throwsA(isA<StateError>()));
        await store.entered.future;
        final pending = container.read(notificationContentVisibilityProvider);
        if (throwsError) {
          store.write.completeError(StateError('private-failure-content'));
        } else {
          store.write.complete(false);
        }
        await result;
        expect(pending, NotificationContentVisibility.showContent);
        expect(
          await settings.current(),
          NotificationContentVisibility.showContent,
        );
        expect(
          logs.any(
            (line) =>
                line.contains(
                  'event=agent.run_notification_initialization.failed',
                ) &&
                line.contains('operation=content_settings_save') &&
                line.contains('errorCode=') &&
                line.contains('errorRuntimeType='),
          ),
          isTrue,
        );
      },
    );
  }

  test('publishes the choice only after persistence succeeds', () async {
    SharedPreferences.setMockInitialValues({});
    final previous = SharedPreferencesStorePlatform.instance;
    final store = _HeldWriteStore();
    SharedPreferencesStorePlatform.instance = store;
    addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final settings = container.read(
      notificationContentVisibilityProvider.notifier,
    );
    await settings.current();
    final write = settings.setVisibility(
      NotificationContentVisibility.anonymous,
    );
    await Future<void>.delayed(Duration.zero);
    final pending = container.read(notificationContentVisibilityProvider);
    store.write.complete(true);
    await write;
    expect(pending, NotificationContentVisibility.showContent);
    expect(await settings.current(), NotificationContentVisibility.anonymous);
  });

  test('Android previews close durably before the preference write', () async {
    final root = await Directory.systemTemp.createTemp('preview-choice-');
    final previousPaths = PathProviderPlatform.instance;
    final previousStore = SharedPreferencesStorePlatform.instance;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    PathProviderPlatform.instance = _PreviewChoicePaths(root.path);
    AppDirectories.clearCache();
    addTearDown(() async {
      AppDirectories.clearCache();
      debugDefaultTargetPlatformOverride = null;
      PathProviderPlatform.instance = previousPaths;
      SharedPreferencesStorePlatform.instance = previousStore;
      await root.delete(recursive: true);
    });
    await AppDirectories.getAppDataDirectory();
    final marker = File('${root.path}/hermes_preview_veto');
    await marker.writeAsString('on\nnone\n', flush: true);
    SharedPreferences.setMockInitialValues({});
    final store = _HeldWriteStore();
    SharedPreferencesStorePlatform.instance = store;
    final container = ProviderContainer(
      overrides: [
        hermesPreviewVetoProvider.overrideWithValue(HermesPreviewVeto()),
      ],
    );
    addTearDown(container.dispose);
    final settings = container.read(
      notificationContentVisibilityProvider.notifier,
    );
    await settings.current();
    final preferenceSave = settings.setVisibility(
      NotificationContentVisibility.anonymous,
    );
    await store.entered.future;
    final atPreferenceWrite = await marker.readAsString();
    store.write.complete(true);
    await preferenceSave;
    expect(atPreferenceWrite, 'off\nnone\n');
  });

  test('late veto acknowledgement does not hold the preference save', () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('preview-budget-');
    addTearDown(() => root.delete(recursive: true));
    final entered = Completer<void>();
    final release = Completer<void>();
    final settled = Completer<void>();
    final logs = captureServiceFailureLogs();
    final veto = HermesPreviewVeto(
      resolveRoot: () async => root.path,
      replace: (_, _) async {
        entered.complete();
        await release.future;
        settled.complete();
      },
    );
    final container = ProviderContainer(
      overrides: [hermesPreviewVetoProvider.overrideWithValue(veto)],
    );
    addTearDown(container.dispose);
    final settings = container.read(
      notificationContentVisibilityProvider.notifier,
    );
    final save = settings.setVisibility(
      NotificationContentVisibility.anonymous,
    );
    await entered.future;
    try {
      await save.timeout(const Duration(seconds: 2));
      expect(settled.isCompleted, isFalse);
      expect(await settings.current(), NotificationContentVisibility.anonymous);
      expect(logs.join(), contains('event=api.hermes_preview.degraded'));
    } finally {
      release.complete();
      await settled.future;
    }
  });

  test('durable off repairs an older saved choice after restart', () async {
    SharedPreferences.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('preview-repair-');
    addTearDown(() => root.delete(recursive: true));
    final marker = File('${root.path}/hermes_preview_veto');
    await marker.writeAsString('off\nnone\n');
    final container = ProviderContainer(
      overrides: [
        hermesPreviewVetoProvider.overrideWithValue(
          HermesPreviewVeto(resolveRoot: () async => root.path),
        ),
      ],
    );
    addTearDown(container.dispose);
    expect(
      await container
          .read(notificationContentVisibilityProvider.notifier)
          .current(),
      NotificationContentVisibility.anonymous,
    );
    expect(
      (await SharedPreferences.getInstance()).getString(
        'notification_content_visibility',
      ),
      'anonymous',
    );
  });

  test('an unpersisted enable cannot reopen a saved off choice', () async {
    final root = await Directory.systemTemp.createTemp('preview-enable-save-');
    addTearDown(() => root.delete(recursive: true));
    final marker = File('${root.path}/hermes_preview_veto');
    await marker.writeAsString('off\nnone\n');
    final veto = HermesPreviewVeto(
      resolveRoot: () async => root.path,
      replace: (_, text) async {
        await marker.writeAsString(text);
      },
    );
    await veto.choose(true);
    expect(await marker.readAsString(), 'enablePending\nnone\n');
    await veto.reconcile(
      savedOn: false,
      isCurrent: () => true,
      admit: (enabled, terminal, revision) async {
        expect(enabled, isFalse);
        return true;
      },
    );
    expect(await marker.readAsString(), 'off\nnone\n');
  });

  test('failed terminal write keeps the cutover latched', () async {
    final root = await Directory.systemTemp.createTemp(
      'preview-cutover-write-',
    );
    addTearDown(() => root.delete(recursive: true));
    final marker = File('${root.path}/hermes_preview_veto');
    await marker.writeAsString('on\nnone\n');
    var failWrite = true;
    final veto = HermesPreviewVeto(
      resolveRoot: () async => root.path,
      replace: (_, text) async {
        if (text == 'on\nterminal\n' && failWrite) throw StateError('write');
        await marker.writeAsString(text);
      },
    );
    veto.completedCutover();
    await veto.reconcile(
      savedOn: true,
      isCurrent: () => true,
      admit: (_, _, _) async => fail('admission before terminal durability'),
    );
    failWrite = false;
    await veto.reconcile(
      savedOn: true,
      isCurrent: () => true,
      admit: (enabled, terminal, _) async {
        expect(enabled && terminal, isTrue);
        expect(await marker.readAsString(), 'on\nterminal\n');
        return true;
      },
    );
    expect(await marker.readAsString(), 'on\nnone\n');
  });

  for (final off in [false, true]) {
    test(
      'late success after newer durable ${off ? 'off' : 'cutover'} stays closed',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'preview-late-reply-',
        );
        addTearDown(() => root.delete(recursive: true));
        final marker = File('${root.path}/hermes_preview_veto');
        await marker.writeAsString('on\nterminal\n');
        final entered = Completer<void>();
        final reply = Completer<bool>();
        final durable = Completer<void>();
        final veto = HermesPreviewVeto(
          resolveRoot: () async => root.path,
          replace: (_, text) async {
            await marker.writeAsString(text);
            if (off ? text == 'off\nterminal\n' : text == 'on\nterminal\n') {
              if (!durable.isCompleted) durable.complete();
            }
          },
        );
        final old = veto.reconcile(
          savedOn: true,
          isCurrent: () => true,
          admit: (_, _, _) {
            entered.complete();
            return reply.future;
          },
        );
        await entered.future;
        if (off) {
          await veto.choose(false);
          await durable.future;
        } else {
          veto.completedCutover();
          await veto.reconcile(
            savedOn: true,
            isCurrent: () => true,
            admit: (_, terminal, _) async {
              expect(terminal, isTrue);
              return false;
            },
          );
        }
        reply.complete(true);
        await old;
        expect(
          await marker.readAsString(),
          off ? 'off\nterminal\n' : 'on\nterminal\n',
        );
      },
    );
  }

  test('device preferences seam supplies the saved choice', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final saved = Completer<SharedPreferences>();
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWithValue(saved.future),
      ],
    );
    addTearDown(container.dispose);
    final settings = container.read(
      notificationContentVisibilityProvider.notifier,
    );
    var resolved = false;
    final current = settings.current().then((value) {
      resolved = true;
      return value;
    });
    await Future<void>.delayed(Duration.zero);
    expect(resolved, isFalse);
    await preferences.setString('notification_content_visibility', 'anonymous');
    saved.complete(preferences);
    expect(await current, NotificationContentVisibility.anonymous);
  });

  test('current waits for the saved anonymous choice', () async {
    SharedPreferences.setMockInitialValues({
      'notification_content_visibility': 'anonymous',
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final settings = container.read(
      notificationContentVisibilityProvider.notifier,
    );
    expect(await settings.current(), NotificationContentVisibility.anonymous);
  });

  test('a choice made during load wins and survives restart', () async {
    SharedPreferences.setMockInitialValues({
      'notification_content_visibility': 'showContent',
    });
    final container = ProviderContainer();
    final settings = container.read(
      notificationContentVisibilityProvider.notifier,
    );
    await settings.setVisibility(NotificationContentVisibility.anonymous);
    expect(await settings.current(), NotificationContentVisibility.anonymous);
    container.dispose();
    final restarted = ProviderContainer();
    addTearDown(restarted.dispose);
    expect(
      await restarted
          .read(notificationContentVisibilityProvider.notifier)
          .current(),
      NotificationContentVisibility.anonymous,
    );
    await restarted
        .read(notificationContentVisibilityProvider.notifier)
        .setVisibility(NotificationContentVisibility.showContent);
    expect(
      restarted.read(notificationContentVisibilityProvider),
      NotificationContentVisibility.showContent,
    );
  });
}

class _HeldWriteStore extends InMemorySharedPreferencesStore {
  _HeldWriteStore() : super.empty();
  final write = Completer<bool>();
  final entered = Completer<void>();

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (!entered.isCompleted) entered.complete();
    final accepted = await write.future;
    if (accepted) await super.setValue(valueType, key, value);
    return accepted;
  }
}

class _PreviewChoicePaths extends PathProviderPlatform {
  _PreviewChoicePaths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}
