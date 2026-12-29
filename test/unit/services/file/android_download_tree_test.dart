// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/download_location_provider.dart';
import 'package:unboundchat/services/file/android_download_tree.dart';
import 'package:unboundchat/services/file/download_destination_service.dart';

import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.marko.unboundchat/download_tree');
  const tree = 'content://provider/tree/private-sentinel';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  ProviderContainer container() {
    final value = ProviderContainer();
    addTearDown(value.dispose);
    return value;
  }

  test(
    'native choice is persisted as an opaque tree and survives restart',
    () async {
      final logs = captureServiceFailureLogs();
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'choose');
        return tree;
      });
      final first = container();
      await first.read(downloadLocationProvider.future);
      await first.read(downloadLocationProvider.notifier).chooseFolder();
      final persisted = await readDownloadLocation(
        const LocalDataIdentity.guest(),
      );
      expect(persisted.androidTreeUri, tree);
      expect(persisted.customPath, isNull);
      expect(
        (await container().read(
          downloadLocationProvider.future,
        )).androidTreeUri,
        tree,
      );
      await first.read(downloadLocationProvider.notifier).setAskEveryTime(true);
      expect(
        (await first.read(downloadLocationProvider.future)).androidTreeUri,
        tree,
      );
      await first.read(downloadLocationProvider.notifier).resetFolder();
      expect(
        (await first.read(downloadLocationProvider.future)).androidTreeUri,
        isNull,
      );
      expect(logs.join(), contains('storage.download_preference.ok'));
      expect(logs.join(), isNot(contains('private-sentinel')));
    },
  );

  test(
    'cancelled native choice leaves persisted authority untouched',
    () async {
      final logs = captureServiceFailureLogs();
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      final scope = container();
      await scope.read(downloadLocationProvider.future);
      await scope.read(downloadLocationProvider.notifier).chooseFolder();
      expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
      expect(logs.join(), contains('storage.download.cancelled'));
    },
  );

  test('failed permission retention logs a preference failure', () async {
    final logs = captureServiceFailureLogs();
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(
        code: AppErrorCode.downloadPreferenceFailed,
        message: tree,
      );
    });
    final scope = container();
    await scope.read(downloadLocationProvider.future);
    await expectLater(
      scope.read(downloadLocationProvider.notifier).chooseFolder(),
      throwsA(isA<PlatformException>()),
    );
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
    expect(logs.join(), contains('storage.download_preference.failed'));
    expect(logs.join(), contains('errorCode=download_preference_failed'));
    expect(logs.join(), isNot(contains('private-sentinel')));
  });

  DownloadDestinationService saver({
    DownloadLocation location = const DownloadLocation(androidTreeUri: tree),
    Future<String?> Function(String, Uint8List?)? dialog,
  }) => DownloadDestinationService(
    platform: TargetPlatform.android,
    location: () async => location,
    androidTree: const AndroidDownloadTree(channel: channel),
    unavailableNotice: () => 'localized-notice',
    saveDialog: dialog ?? (_, _) async => throw StateError('Unexpected dialog'),
    writeBytes: (_, _) async =>
        throw StateError('Never use Dart File for a URI'),
  );

  test(
    'remembered tree writes sanitized name and bytes through channel',
    () async {
      final logs = captureServiceFailureLogs();
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'write');
        expect(call.arguments, {
          'tree': tree,
          'name': 'report.pdf',
          'bytes': Uint8List.fromList([1, 2]),
        });
        return 'content://provider/document/receipt';
      });
      expect(
        await saver().saveBytes(
          Uint8List.fromList([1, 2]),
          name: '../../report.pdf',
        ),
        'content://provider/document/receipt',
      );
      expect(logs.join(), contains('storage.download.started'));
      expect(logs.join(), contains('storage.download.ok'));
      expect(logs.join(), isNot(contains('private-sentinel')));
    },
  );

  test('zero byte save is still dispatched and acknowledged', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect((call.arguments as Map)['bytes'], isEmpty);
      return 'content://provider/document/empty';
    });
    expect(await saver().saveBytes(Uint8List(0), name: 'empty'), isNotNull);
  });

  test(
    'revoked permission shows notice before using the default dialog',
    () async {
      final logs = captureServiceFailureLogs();
      final operations = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        operations.add(call.method);
        if (call.method == 'write') {
          throw PlatformException(
            code: AppErrorCode.downloadTreePermissionRevoked,
            message: tree,
          );
        }
        expect(call.method, 'notice');
        expect(call.arguments, {'message': 'localized-notice'});
        return null;
      });
      final bytes = Uint8List.fromList([7]);
      final output = await saver(
        dialog: (name, data) async {
          operations.add('default');
          expect(data, bytes);
          return 'default-receipt';
        },
      ).saveBytes(bytes, name: 'private-sentinel.txt');
      expect(output, 'default-receipt');
      expect(operations, ['write', 'notice', 'default']);
      expect(logs.join(), contains('storage.download.degraded'));
      expect(
        logs.join(),
        contains('errorCode=download_tree_permission_revoked'),
      );
      expect(logs.join(), contains('storage.download.ok'));
      expect(logs.join(), isNot(contains('private-sentinel')));
    },
  );

  for (final code in [
    AppErrorCode.downloadLocationUnavailable,
    AppErrorCode.fileSaveDestinationOutcomeUnknown,
  ]) {
    test('$code never redirects a failed or uncertain tree write', () async {
      final logs = captureServiceFailureLogs();
      var dialogCalls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'write');
        throw PlatformException(code: code, message: tree);
      });
      await expectLater(
        saver(
          dialog: (_, _) async {
            dialogCalls++;
            return 'unexpected-second-save';
          },
        ).saveBytes(Uint8List(0), name: 'private-sentinel'),
        throwsA(
          isA<DownloadDestinationException>().having(
            (e) => e.unknown,
            'unknown',
            code == AppErrorCode.fileSaveDestinationOutcomeUnknown,
          ),
        ),
      );
      expect(
        logs.join(),
        contains(
          code == AppErrorCode.downloadLocationUnavailable
              ? 'storage.download.failed'
              : 'storage.download.degraded',
        ),
      );
      expect(dialogCalls, 0);
      expect(logs.join(), isNot(contains('storage.download.ok')));
      expect(logs.join(), contains('errorCode=$code'));
      expect(logs.join(), isNot(contains('private-sentinel')));
    });
  }

  test(
    'ask mode bypasses remembered grant and cancellation writes nothing',
    () async {
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => fail('Must not use tree'),
      );
      expect(
        await saver(
          location: const DownloadLocation(
            androidTreeUri: tree,
            askEveryTime: true,
          ),
          dialog: (_, _) async => null,
        ).saveBytes(Uint8List(0)),
        isNull,
      );
    },
  );

  test(
    'missing native receipt is unknown and never opens a second save',
    () async {
      final logs = captureServiceFailureLogs();
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'write');
        return null;
      });
      await expectLater(
        saver().saveBytes(Uint8List(0)),
        throwsA(
          isA<DownloadDestinationException>().having(
            (e) => e.unknown,
            'unknown',
            true,
          ),
        ),
      );
      expect(logs.join(), contains('storage.download.degraded'));
      expect(
        logs.join(),
        contains('errorCode=file_save_destination_outcome_unknown'),
      );
    },
  );

  test('notice failure is diagnosed before any fallback save', () async {
    final logs = captureServiceFailureLogs();
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(
        code: call.method == 'write'
            ? AppErrorCode.downloadTreePermissionRevoked
            : AppErrorCode.downloadLocationUnavailable,
        message: tree,
      );
    });
    await expectLater(
      saver().saveBytes(Uint8List(0)),
      throwsA(
        isA<DownloadDestinationException>().having(
          (e) => e.unknown,
          'unknown',
          false,
        ),
      ),
    );
    expect(logs.join(), contains('storage.download.failed'));
    expect(logs.join(), contains('errorCode=download_location_unavailable'));
    expect(logs.join(), isNot(contains('private-sentinel')));
  });

  test(
    'cancelling the revoked-grant fallback is not a successful save',
    () async {
      final logs = captureServiceFailureLogs();
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'write') {
          throw PlatformException(
            code: AppErrorCode.downloadTreePermissionRevoked,
          );
        }
        return null;
      });
      expect(
        await saver(dialog: (_, _) async => null).saveBytes(Uint8List(0)),
        isNull,
      );
      expect(logs.join(), contains('storage.download.degraded'));
      expect(logs.join(), contains('storage.download.cancelled'));
      expect(logs.join(), isNot(contains('storage.download.ok')));
    },
  );

  test('desktop normalization ignores the Android tree authority', () {
    const choice = DownloadLocation(
      androidTreeUri: tree,
      customPath: '/desktop',
    );
    expect(choice.forPlatform(TargetPlatform.linux).androidTreeUri, isNull);
    expect(choice.forPlatform(TargetPlatform.linux).customPath, '/desktop');
    expect(choice.forPlatform(TargetPlatform.android).customPath, isNull);
    final old = DownloadLocation.decode(
      '{"customPath":"/legacy","askEveryTime":false}',
    );
    expect(old.forPlatform(TargetPlatform.android).modeToken, 'default');
  });
}
