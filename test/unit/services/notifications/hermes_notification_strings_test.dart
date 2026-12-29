// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(hermesAndroidFcmMethodChannelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> send() => setHermesNotificationStrings(
    newMessage: 'Nouvelle réponse',
    needsInput: 'Votre aide',
    channelName: 'Messages Hermes',
    channelDescription: 'Vos agents',
    mediaLabels: const HermesNotificationMediaLabels(
      image: 'Image',
      video: 'Vidéo',
      audio: 'Audio',
      voice: 'Message vocal',
      document: 'Document',
    ),
  );

  test('Android sends only static copy, media labels included', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    await send();
    expect(calls, hasLength(1));
    expect(calls.single.method, 'setNotificationStrings');
    expect(calls.single.arguments, {
      'new_message': 'Nouvelle réponse',
      'needs_input': 'Votre aide',
      'channel_name': 'Messages Hermes',
      'channel_description': 'Vos agents',
      // A media-only reply shows its translated kind instead of generic text.
      'media_image': 'Image',
      'media_video': 'Vidéo',
      'media_audio': 'Audio',
      'media_voice': 'Message vocal',
      'media_document': 'Document',
    });
  });

  test('older Android builds can omit the method', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await send();
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw PlatformException(code: 'notImplemented'),
    );
    await send();
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw PlatformException(code: 'broken'),
    );
    await expectLater(send(), throwsA(isA<PlatformException>()));
  });

  test('all other platforms skip the native call', () async {
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (_) async {
      calls++;
      return null;
    });
    for (final target in TargetPlatform.values.where(
      (p) => p != TargetPlatform.android,
    )) {
      debugDefaultTargetPlatformOverride = target;
      await send();
    }
    expect(calls, 0);
  });

  test('all translated native strings fit the native limit', () async {
    for (final locale in AppLocalizations.supportedLocales) {
      final strings = await AppLocalizations.delegate.load(locale);
      for (final text in [
        strings.hermesNotificationNewMessage,
        strings.agentRunNotificationNeedsInput,
        strings.hermesNotificationChannelName,
        strings.hermesNotificationChannelDescription,
        strings.hermesNotificationMediaImage,
        strings.hermesNotificationMediaVideo,
        strings.hermesNotificationMediaAudio,
        strings.hermesNotificationMediaVoice,
        strings.hermesNotificationMediaDocument,
      ]) {
        expect(text.length, lessThanOrEqualTo(120), reason: '$locale');
        expect(text, isNotEmpty);
      }
    }
  });
}
