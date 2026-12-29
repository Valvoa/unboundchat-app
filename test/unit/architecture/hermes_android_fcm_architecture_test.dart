// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../helpers/deployment_fixtures.dart';

void main() {
  test(
    'Play initializes the default Firebase app before acquiring SDK singletons',
    () {
      final source = File(
        'android/app/src/play/kotlin/com/marko/unboundchat/hermes/HermesPushRegistration.kt',
      ).readAsStringSync();
      expect(
        source,
        contains('FirebaseApp.initializeApp(context.applicationContext)'),
      );
      expect(
        source.indexOf('FirebaseApp.initializeApp'),
        lessThan(source.indexOf('FirebaseMessaging.getInstance()')),
      );
      expect(source, contains('result.error("fcm_bad_config", null, null)'));
    },
  );

  test(
    'Play owns mailbox wake dispatch and shared notifications stay SDK-free',
    () {
      const nativeRoot = 'android/app/src';
      final play = File(
        '$nativeRoot/play/kotlin/com/marko/unboundchat/hermes/'
        'HermesFirebaseMessagingService.kt',
      ).readAsStringSync();
      final shared = File(
        '$nativeRoot/main/kotlin/com/marko/unboundchat/hermes/'
        'HermesGenericNotification.kt',
      ).readAsStringSync();
      expect(play, contains('HermesE2eWake.parse(message.data)'));
      expect(play, contains('if (!state.isE2e(mailboxWake.binding)) return'));
      expect(play, contains('HermesGenericNotification(this).show(local)'));
      expect(
        play.indexOf('val mailboxWake'),
        lessThan(play.indexOf('HermesSignalParser.parseData')),
      );
      expect(shared, isNot(contains('FirebaseMessagingService')));
      expect(shared, isNot(contains('com.google.firebase')));
      expect(shared, contains('HermesE2eWake.INTENT_MARKER'));
    },
  );

  test('Hermes FCM stays Android-only, generic, and outside presentation', () {
    final dartSource = [
      File('lib/services/hermes/hermes_android_fcm.dart').readAsStringSync(),
      File(
        'lib/services/hermes/hermes_android_fcm_coordinator.dart',
      ).readAsStringSync(),
    ].join('\n');
    final relaySource = [
      File('relay/src/fcm.ts').readAsStringSync(),
      File('relay/src/push.ts').readAsStringSync(),
      File('relay/src/gateway-relay.ts').readAsStringSync(),
    ].join('\n');
    final sessionSource = [
      'lib/services/hermes/hermes_relay_session.dart',
      'lib/services/hermes/relay_session/hermes_relay_interactions.dart',
      'lib/services/hermes/relay_session/src/gateway_session.dart',
      'lib/services/hermes/relay_session/src/hermes_push_registrar.dart',
      'lib/services/hermes/relay_session/src/hermes_outbox_trace.dart',
    ].map((path) => File(path).readAsStringSync()).join('\n');
    final manifest =
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync() +
        File('android/app/src/play/AndroidManifest.xml').readAsStringSync();
    final nativeBridge =
        File(
          'android/app/src/main/kotlin/com/marko/unboundchat/hermes/'
          'HermesAndroidFcmNative.kt',
        ).readAsStringSync() +
        File(
          'android/app/src/play/kotlin/com/marko/unboundchat/hermes/HermesPushRegistration.kt',
        ).readAsStringSync();
    final nativeService =
        File(
          'android/app/src/play/kotlin/com/marko/unboundchat/hermes/'
          'HermesFirebaseMessagingService.kt',
        ).readAsStringSync() +
        File(
          'android/app/src/main/kotlin/com/marko/unboundchat/hermes/'
          'HermesGenericNotification.kt',
        ).readAsStringSync();
    final nativeSignal = File(
      'android/app/src/main/kotlin/com/marko/unboundchat/hermes/'
      'HermesSignal.kt',
    ).readAsStringSync();
    final androidBuild = File('android/app/build.gradle').readAsStringSync();
    final backupRules = File(
      'android/app/src/main/res/xml/backup_rules.xml',
    ).readAsStringSync();
    final extractionRules = File(
      'android/app/src/main/res/xml/data_extraction_rules.xml',
    ).readAsStringSync();
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final fcmSource = File('relay/src/fcm.ts').readAsStringSync();
    final providers = File(
      'lib/services/hermes/hermes_relay_providers.dart',
    ).readAsStringSync();
    final homeShell = File('lib/home_shell_gate.dart').readAsStringSync();
    final notificationNavigation = File(
      'lib/core/navigation/chat_notification_navigation.dart',
    ).readAsStringSync();
    final gitignore = File('.gitignore').readAsStringSync();

    expect(dartSource, isNot(contains('/presentation/')));
    expect(dartSource, isNot(contains('/models/')));
    expect(dartSource, isNot(contains('firebase_core')));
    expect(dartSource, isNot(contains('firebase_messaging')));
    expect(relaySource, isNot(contains('notification:')));
    expect(relaySource, isNot(contains('message.data.content')));
    expect(relaySource, isNot(contains('message.data.text')));
    expect(sessionSource, isNot(contains('HermesAndroidFcm')));
    expect(manifest, contains('firebase_messaging_installation_id_enabled'));
    expect(manifest, contains('.hermes.HermesFirebaseMessagingService'));
    final tapAlias = RegExp(
      r'<activity-alias\b[^>]*android:name="\.HermesNotificationTap"[^>]*/>',
      dotAll: true,
    ).firstMatch(manifest)?.group(0);
    expect(tapAlias, isNotNull);
    expect(tapAlias, contains('android:targetActivity=".MainActivity"'));
    expect(tapAlias, contains('android:exported="false"'));
    expect(nativeBridge, contains('FirebaseMessaging.getInstance()'));
    expect(nativeBridge, contains('messaging.register()'));
    expect(nativeService, contains('HermesAppVisibility.isForeground()'));
    expect(nativeService, contains('setContentText('));
    expect(nativeService, contains('notificationIdFor(signal)'));
    expect(
      nativeSignal,
      contains('fun notificationIdFor(signal: HermesSignal)'),
    );
    expect(
      nativeService,
      isNot(contains('manager.notify(signal.eventKey().hashCode()')),
    );
    expect(nativeSignal, contains('data.keys != allowedKeys + "event_class"'));
    expect(
      nativeSignal,
      contains('eventClass !in setOf("final", "needs_input")'),
    );
    expect(nativeService, contains('setGroup(GROUP_KEY)'));
    expect(nativeService, contains('setGroupSummary(true)'));
    expect(
      nativeService,
      contains('HermesNotificationIntent.TRUSTED_ACTIVITY_ALIAS'),
    );
    expect(androidBuild, contains('com.google.firebase:firebase-messaging'));
    // Native HTTP is preview-only. FCM data and relay-session boundaries stay pinned.
    final previewWorker = File(
      'android/app/src/main/kotlin/com/marko/unboundchat/hermes/'
      'HermesPreviewWorker.kt',
    ).readAsStringSync();
    final previewHttp = File(
      'android/app/src/main/kotlin/com/marko/unboundchat/hermes/'
      'HermesPreviewHttpClient.kt',
    ).readAsStringSync();
    final previewNotifier = File(
      'android/app/src/main/kotlin/com/marko/unboundchat/hermes/'
      'HermesPreviewNotifier.kt',
    ).readAsStringSync();
    for (final method in [
      'showPreview',
      'setPreviewCredential',
      'clearPreviewCredential',
      'setPreviewEnabled',
    ]) {
      expect(nativeBridge, contains(method));
    }
    // Catch-up can ACK/delete the relay event before the HTTP worker fetches.
    // Only showPreview carries local saved message content; FCM signal maps
    // and the relay payload remain content-free under the pins below.
    final bridgeSource = File(
      'lib/services/hermes/hermes_android_fcm.dart',
    ).readAsStringSync();
    final localPreview = bridgeSource.substring(
      bridgeSource.indexOf('Future<void> showPreview('),
      bridgeSource.indexOf('Future<void> setPreviewCredential('),
    );
    expect(localPreview, contains("_previewMethod('showPreview'"));
    for (final key in ['title', 'sender', 'text', 'mediaKind']) {
      expect(localPreview, contains("'$key'"));
    }
    expect(
      bridgeSource,
      contains('typedef HermesAndroidFcmSignal = HermesPushSignal;'),
    );
    final signalSource = File(
      'lib/services/hermes/hermes_push_signal.dart',
    ).readAsStringSync();
    for (final key in ['title', 'sender', 'text', 'mediaKind', 'prompt']) {
      expect(signalSource, isNot(contains("'$key'")));
    }
    expect(previewWorker, isNot(contains('FlutterEngine')));
    expect(previewWorker, isNot(contains('Supabase')));
    expect(previewHttp, contains('instanceFollowRedirects = false'));
    expect(previewHttp, contains('"Authorization", "HermesPreview '));
    expect(previewNotifier, contains('setOnlyAlertOnce(true)'));
    expect(previewNotifier, contains('Notification.VISIBILITY_PRIVATE'));
    expect(previewNotifier, contains('setPublicVersion(generic)'));
    expect(backupRules, contains('hermes_notification_preview.xml'));
    expect(extractionRules, contains('hermes_notification_preview.xml'));
    expect(backupRules, contains('androidx.work.workdb'));
    expect(extractionRules, contains('androidx.work.workdb'));
    expect(backupRules, contains('hermes_fcm_signals.xml'));
    expect(extractionRules, contains('hermes_fcm_signals.xml'));
    expect(pubspec, isNot(contains('firebase_core:')));
    expect(pubspec, isNot(contains('firebase_messaging:')));
    expect(providers, contains('hermesAndroidFcmBridgeProvider'));
    expect(providers, contains('HermesAndroidFcmPushTokenSource'));
    expect(homeShell, contains('HermesPushCoordinator'));
    expect(homeShell, contains('coordinator.retryPending()'));
    expect(
      homeShell,
      contains('openConversation: (conversationId) => openNotificationChat('),
    );
    expect(
      homeShell,
      contains(
        'openMessage: (conversationId, messageId) => openNotificationChat(',
      ),
    );
    expect(notificationNavigation, contains('final route = ChatRoute('));
    expect(
      notificationNavigation,
      contains('searchNavigationTarget: _NotificationMessageTarget(resolved)'),
    );
    expect(notificationNavigation, contains('admission.go('));
    expect(gitignore, contains('android/app/google-services.json'));
    expect(
      gitignore,
      contains('android/app/src/internalStaging/google-services.json'),
    );
    expect(
      gitignore,
      contains('android/app/android-internal-staging.defines.json'),
    );
    expect(androidBuild, contains('internalStaging'));
    expect(
      androidBuild,
      contains(
        "applicationId = internalStagingDefines['UNBOUND_ANDROID_PACKAGE_NAME']",
      ),
    );
    final production = DeploymentFixtures.values('production');
    final staging = DeploymentFixtures.values('staging');
    expect(
      staging['UNBOUND_ANDROID_PACKAGE_NAME'],
      isNot(production['UNBOUND_ANDROID_PACKAGE_NAME']),
    );

    // Alerts, mailbox wakes and legacy wakes each have a strict,
    // content-free shape. Pin every branch so none can hide added content.
    final data = RegExp(
      r'data:\s*"event" in payload\s*\?\s*\{([^{}]+)\}\s*:\s*"v" in payload\s*\?\s*\{([^{}]+)\}\s*:\s*\{([^{}]+)\}',
    ).firstMatch(fcmSource);
    expect(data, isNotNull);
    final allowedKeys = [
      {'binding', 'event', 'time'},
      {'v', 'binding', 'device', 'epoch', 'cursor'},
      {'event_type', 'gateway_id', 'channel_id', 'event_id', 'cursor'},
    ];
    for (var branch = 0; branch < allowedKeys.length; branch++) {
      final dataBlock = data!.group(branch + 1)!;
      final keys = RegExp(
        r'(?:^|,)\s*([a-z_]+)\s*:',
      ).allMatches(dataBlock).map((match) => match.group(1)!).toList();
      expect(keys, unorderedEquals(allowedKeys[branch]));
      for (final forbidden in [
        'content',
        'text',
        'message',
        'body',
        'title',
        'prompt',
        'token',
        'credential',
      ]) {
        expect(dataBlock, isNot(contains(forbidden)));
      }
    }

    final appleSource = Directory('ios')
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => !file.path.contains('/Pods/'))
        .where(
          (file) => RegExp(
            r'\.(dart|swift|m|mm|h|plist|pbxproj)$',
          ).hasMatch(file.path),
        )
        .map((file) => file.readAsStringSync())
        .join('\n');
    expect(appleSource, isNot(contains('HermesAndroidFcm')));
    expect(appleSource, isNot(contains('FirebaseMessagingService')));
  });
}
