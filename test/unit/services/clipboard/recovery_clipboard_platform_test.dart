// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/clipboard/rich_clipboard_service.dart';

const _channel = MethodChannel('com.marko.unboundchat/recovery_clipboard');
const _epoch = '0123456789abcdef0123456789abcdef';
const _copy = 'fedcba9876543210fedcba9876543210';
Map<String, Object> _capability(String kind) => {
  'version': 1,
  'epoch': _epoch,
  'expiry': kind,
  'seconds': 60,
};
Map<String, Object> _written(String kind) => {
  ..._capability(kind),
  'copy': _copy,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(() {
    messenger.setMockMethodCallHandler(_channel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  test(
    'default service resolves installed Windows native capability before copy',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final calls = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        if (call.method == 'capabilities') {
          return _capability('nativeConditionalTimer');
        }
        return _written('nativeConditionalTimer');
      });
      final owner = await RichClipboardService().copyRecoveryPhrase(
        'Synthetic phrase',
      );
      expect(
        owner?.expiryKind,
        RecoveryClipboardExpiryKind.nativeConditionalTimer,
      );
      owner!.retire();
      expect(calls, ['capabilities', 'writeRecovery']);
    },
  );

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.macOS,
    TargetPlatform.linux,
    TargetPlatform.fuchsia,
  ]) {
    test(
      'unsupported $platform performs no native compare/read/clear',
      () async {
        var nativeCalls = 0;
        messenger.setMockMethodCallHandler(_channel, (_) async {
          nativeCalls++;
          return null;
        });
        final receipt = await RecoveryClipboardPlatformBackend(
          platform: platform,
        ).writeOwnedText('Synthetic phrase');
        expect(receipt.expiryKind, RecoveryClipboardExpiryKind.unsupported);
        expect(receipt.ownership, isNull);
        expect(nativeCalls, 0);
      },
    );
  }

  test(
    'missing native capability is unsupported before sensitive dispatch',
    () async {
      final receipt = await RecoveryClipboardPlatformBackend(
        platform: TargetPlatform.windows,
      ).writeOwnedText('Synthetic phrase');
      expect(receipt.expiryKind, RecoveryClipboardExpiryKind.unsupported);
    },
  );

  for (final entry in [
    (
      TargetPlatform.windows,
      'nativeConditionalTimer',
      RecoveryClipboardExpiryKind.nativeConditionalTimer,
    ),
    (
      TargetPlatform.iOS,
      'systemItemExpiry',
      RecoveryClipboardExpiryKind.systemItemExpiry,
    ),
  ]) {
    test(
      'actual channel $entry receipt retires without caller erase or timer',
      () async {
        final calls = <String>[];
        messenger.setMockMethodCallHandler(_channel, (call) async {
          calls.add(call.method);
          if (call.method == 'capabilities') return _capability(entry.$2);
          expect(call.method, 'writeRecovery');
          expect(call.arguments, {
            'phrase': 'Synthetic phrase',
            'epoch': _epoch,
          });
          return _written(entry.$2);
        });
        final owner = await RichClipboardService(
          recoveryClipboard: RecoveryClipboardPlatformBackend(
            platform: entry.$1,
          ),
        ).copyRecoveryPhrase('Synthetic phrase');
        expect(owner, isNotNull);
        expect(owner!.expiryKind, entry.$3);
        owner.retire();
        owner.retire();
        expect(calls, ['capabilities', 'writeRecovery']);
      },
    );
  }

  for (final (index, malformed) in [
    <String, Object>{},
    {..._capability('nativeConditionalTimer'), 'version': 2},
    {..._capability('nativeConditionalTimer'), 'version': 1.0},
    {..._capability('nativeConditionalTimer'), 'seconds': 60.0},
    {..._capability('nativeConditionalTimer'), 'epoch': 'invalid'},
    {..._capability('nativeConditionalTimer'), 'seconds': 61},
    {..._capability('systemItemExpiry')},
    {..._capability('nativeConditionalTimer'), 'extra': 'foreign'},
  ].indexed) {
    test(
      'invalid native capability variant $index refuses zero sensitive writes',
      () async {
        var writes = 0;
        messenger.setMockMethodCallHandler(_channel, (call) async {
          if (call.method == 'capabilities') return malformed;
          writes++;
          return _written('nativeConditionalTimer');
        });
        await expectLater(
          RecoveryClipboardPlatformBackend(
            platform: TargetPlatform.windows,
          ).writeOwnedText('Synthetic phrase'),
          throwsA(isA<Exception>()),
        );
        expect(writes, 0);
      },
    );
  }

  for (final failure in [
    'throw',
    'missing',
    'foreign_epoch',
    'foreign_copy',
    'extra',
  ]) {
    test(
      'unknown $failure write retains debt and never falls back or retries',
      () async {
        final nativeCalls = <String>[];
        var plainWrites = 0;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') plainWrites++;
          return null;
        });
        messenger.setMockMethodCallHandler(_channel, (call) async {
          nativeCalls.add(call.method);
          if (call.method == 'capabilities') {
            return _capability('nativeConditionalTimer');
          }
          switch (failure) {
            case 'throw':
              throw PlatformException(code: 'clipboard_write_unknown');
            case 'missing':
              return null;
            case 'foreign_epoch':
              return {..._written('nativeConditionalTimer'), 'epoch': _copy};
            case 'foreign_copy':
              return {..._written('nativeConditionalTimer'), 'copy': 'invalid'};
            default:
              return {..._written('nativeConditionalTimer'), 'extra': true};
          }
        });
        final service = RichClipboardService(
          recoveryClipboard: RecoveryClipboardPlatformBackend(
            platform: TargetPlatform.windows,
          ),
        );
        expect(await service.copyRecoveryPhrase('Synthetic first'), isNull);
        expect(await service.copyRecoveryPhrase('Synthetic second'), isNull);
        expect(nativeCalls, ['capabilities', 'writeRecovery']);
        expect(plainWrites, 0);
      },
    );
  }

  for (final phase in ['capabilities', 'writeRecovery']) {
    test('native $phase failure reports transport without payload', () async {
      const sensitiveDetail = 'Synthetic private clipboard payload';
      final calls = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        calls.add(call.method);
        if (call.method == phase) {
          throw PlatformException(
            code: 'native_failure',
            message: sensitiveDetail,
            details: sensitiveDetail,
          );
        }
        return _capability('nativeConditionalTimer');
      });
      final backend = RecoveryClipboardPlatformBackend(
        platform: TargetPlatform.windows,
      );
      await expectLater(
        backend.writeOwnedText('Synthetic phrase'),
        throwsA(
          predicate<Object>((error) {
            final diagnostic = error.toString();
            return diagnostic.contains('platform_channel') &&
                !diagnostic.contains(sensitiveDetail) &&
                diagnostic.contains(
                  phase == 'capabilities'
                      ? 'capability_unavailable'
                      : 'native_write_unknown',
                );
          }),
        ),
      );
      if (phase == 'writeRecovery') {
        await expectLater(
          backend.writeOwnedText('Synthetic second'),
          throwsA(isA<Exception>()),
        );
      }
      expect(
        calls,
        phase == 'capabilities' ? [phase] : ['capabilities', phase],
      );
    });
  }

  test(
    'slow actual native channel reply joins before newer sensitive dispatch',
    () async {
      final entered = Completer<void>();
      final original = Completer<Object?>();
      final writes = <String>[];
      messenger.setMockMethodCallHandler(_channel, (call) async {
        if (call.method == 'capabilities') {
          return _capability('nativeConditionalTimer');
        }
        writes.add((call.arguments as Map)['phrase'] as String);
        if (writes.length == 1) {
          entered.complete();
          return original.future;
        }
        return {..._written('nativeConditionalTimer'), 'copy': _epoch};
      });
      final service = RichClipboardService(
        recoveryClipboard: RecoveryClipboardPlatformBackend(
          platform: TargetPlatform.windows,
        ),
      );
      final first = service.copyRecoveryPhrase('Synthetic first');
      await entered.future;
      final second = service.copyRecoveryPhrase('Synthetic second');
      expect(writes, ['Synthetic first']);
      original.complete(_written('nativeConditionalTimer'));
      final a = await first, b = await second;
      expect(a, isNotNull);
      expect(b, isNotNull);
      a!.retire();
      b!.retire();
      expect(writes, ['Synthetic first', 'Synthetic second']);
    },
  );

  for (final (index, invalid) in [
    '',
    'Synthetic\nphrase',
    'Synthetic\u0000phrase',
    'x' * 8193,
  ].indexed) {
    test(
      'invalid phrase variant $index refuses before any native dispatch',
      () async {
        var calls = 0;
        messenger.setMockMethodCallHandler(_channel, (_) async {
          calls++;
          return null;
        });
        await expectLater(
          RecoveryClipboardPlatformBackend(
            platform: TargetPlatform.iOS,
          ).writeOwnedText(invalid),
          throwsA(isA<Exception>()),
        );
        expect(calls, 0);
      },
    );
  }
}
