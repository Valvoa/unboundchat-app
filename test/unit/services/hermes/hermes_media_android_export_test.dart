// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/features/hermes/hermes_media_android_export_port.dart';
import 'package:unboundchat/services/hermes/hermes_media_android_export.dart';

const _channel = MethodChannel('test/hermes_export');
const _session = '11111111-1111-4111-8111-111111111111';
const _asset = HermesStoredMedia(
  version: HermesMediaAssetVersion('22222222-2222-4222-8222-222222222222', 3),
  direction: HermesMessageDirection.inbound,
  kind: HermesMediaKind.document,
  mimeType: 'application/pdf',
  displayName: 'Synthetic.pdf',
  state: HermesMediaAssetState.ready,
  size: 3,
  sha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  ciphertextSize: 99,
  ciphertextSha256: null,
);

final class _Native {
  final entered = Completer<Map<Object?, Object?>>();
  final export = Completer<Object?>();
  Completer<void>? cleanup;
  bool canShare = true;
  bool failBind = false;
  final calls = <String>[];
  Future<Object?> call(MethodCall call) async {
    calls.add(call.method);
    final args = call.arguments as Map<Object?, Object?>;
    if (call.method == 'bindOwner') {
      if (failBind) throw PlatformException(code: 'unavailable');
      return {
        ...args,
        'session': _session,
        'canSave': true,
        'canShare': canShare,
        'canView': canShare,
      };
    }
    if (call.method == 'export') {
      entered.complete(args);
      return export.future;
    }
    await cleanup?.future;
    if (call.method == 'quiescePartition') {
      return {'namespace': args['namespace'], 'settled': true};
    }
    return {
      'session': args['session'],
      'epoch': args['epoch'],
      'namespace': args['namespace'],
      'settled': true,
    };
  }

  Map<String, Object?> result(Map<Object?, Object?> args, String status) => {
    for (final key in [
      'session',
      'epoch',
      'namespace',
      'id',
      'route',
      'asset',
      'generation',
    ])
      key: args[key],
    'status': status,
    'settled': true,
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Native native;
  late HermesMediaAndroidExport exporter;
  setUp(() async {
    native = _Native();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, native.call);
    exporter = HermesMediaAndroidExport(
      namespace: 'a' * 64,
      channel: _channel,
      uiDeadline: const Duration(seconds: 5),
    );
    await exporter.ready;
  });
  tearDown(() async {
    if (native.cleanup case final cleanup? when !cleanup.isCompleted) {
      cleanup.complete();
    }
    await exporter.quiesce();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  test(
    'exact verified save preserves all owner route and asset fields',
    () async {
      final scope = HermesMediaExportScope();
      final operation = exporter.start(
        asset: _asset,
        source: '/synthetic/held.bin',
        mode: HermesMediaExportMode.save,
        scope: scope,
      );
      final args = await native.entered.future;
      expect(args['route'], scope.id);
      expect(args['asset'], _asset.version.assetId);
      expect(args['generation'], 3);
      expect(args['namespace'], 'a' * 64);
      expect(args['source'], '/synthetic/held.bin');
      native.export.complete(native.result(args, 'saved'));
      expect(await operation.result, HermesMediaExportResult.saved);
      await operation.settled;
      expect(native.calls, ['bindOwner', 'export']);
    },
  );

  test(
    'bad identity never proves source settlement until cancel joins',
    () async {
      native.cleanup = Completer<void>();
      final operation = exporter.start(
        asset: _asset,
        source: '/synthetic/held.bin',
        mode: HermesMediaExportMode.save,
        scope: HermesMediaExportScope(),
      );
      final args = await native.entered.future;
      native.export.complete({
        ...native.result(args, 'saved'),
        'generation': 4,
      });
      expect(await operation.result, HermesMediaExportResult.unconfirmed);
      var settled = false;
      unawaited(operation.settled.then((_) => settled = true));
      await Future<void>.delayed(Duration.zero);
      expect(settled, isFalse);
      expect(native.calls, contains('cancel'));
      native.cleanup!.complete();
      await operation.settled;
    },
  );

  test(
    'route cancellation joins native I/O even without an export reply',
    () async {
      native.cleanup = Completer<void>();
      final scope = HermesMediaExportScope();
      final operation = exporter.start(
        asset: _asset,
        source: '/synthetic/held.bin',
        mode: HermesMediaExportMode.save,
        scope: scope,
      );
      await native.entered.future;
      scope.close();
      var settled = false;
      unawaited(operation.settled.then((_) => settled = true));
      await Future<void>.delayed(Duration.zero);
      expect(settled, isFalse);
      native.cleanup!.complete();
      await operation.settled;
      expect(await operation.result, HermesMediaExportResult.unconfirmed);
    },
  );

  test(
    'share source settles but route keeps access revocation ownership',
    () async {
      final scope = HermesMediaExportScope();
      final operation = exporter.start(
        asset: _asset,
        source: '/synthetic/held.bin',
        mode: HermesMediaExportMode.share,
        scope: scope,
      );
      final args = await native.entered.future;
      native.export.complete(native.result(args, 'shared'));
      expect(await operation.result, HermesMediaExportResult.shared);
      await operation.settled;
      expect(native.calls, isNot(contains('cancel')));
      scope.close();
      await Future<void>.delayed(Duration.zero);
      expect(native.calls, contains('cancel'));
    },
  );

  test(
    'quiescence closes admission immediately and waits for native cleanup',
    () async {
      native.cleanup = Completer<void>();
      final operation = exporter.start(
        asset: _asset,
        source: '/synthetic/held.bin',
        mode: HermesMediaExportMode.save,
        scope: HermesMediaExportScope(),
      );
      await native.entered.future;
      final closing = exporter.quiesce();
      expect(exporter.canSave, isFalse);
      expect(exporter.canShare, isFalse);
      var closed = false;
      unawaited(closing.then((_) => closed = true));
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      native.cleanup!.complete();
      await closing;
      await operation.settled;
    },
  );

  test(
    'native API level can deny share while leaving verified save enabled',
    () async {
      await exporter.quiesce();
      native.canShare = false;
      exporter = HermesMediaAndroidExport(
        namespace: 'a' * 64,
        channel: _channel,
      );
      await exporter.ready;
      expect(exporter.canSave, isTrue);
      expect(exporter.canShare, isFalse);
      final operation = exporter.start(
        asset: _asset,
        source: '/synthetic/held.bin',
        mode: HermesMediaExportMode.share,
        scope: HermesMediaExportScope(),
      );
      expect(await operation.result, HermesMediaExportResult.cancelled);
      await operation.settled;
      expect(native.calls, isNot(contains('export')));
    },
  );
  test(
    'failed bind keeps cleanup debt retryable before the next owner',
    () async {
      await exporter.quiesce();
      native.failBind = true;
      exporter = HermesMediaAndroidExport(
        namespace: 'a' * 64,
        channel: _channel,
      );
      await expectLater(
        exporter.ready,
        throwsA(isA<HermesMediaUnavailableException>()),
      );
      native.cleanup = Completer<void>();
      var closed = false;
      final closing = exporter.quiesce().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(native.calls.last, 'quiescePartition');
      native.cleanup!.complete();
      await closing;
      native.failBind = false;
      exporter = HermesMediaAndroidExport(
        namespace: 'a' * 64,
        channel: _channel,
      );
      await exporter.ready;
      expect(exporter.canSave, isTrue);
    },
  );

  test('view mode sends the exact key set and keeps route ownership', () async {
    final scope = HermesMediaExportScope();
    final operation = exporter.start(
      asset: _asset,
      source: '/synthetic/held.bin',
      mode: HermesMediaExportMode.view,
      scope: scope,
    );
    final args = await native.entered.future;
    expect(args.keys.toSet(), {
      'session',
      'epoch',
      'namespace',
      'id',
      'route',
      'asset',
      'generation',
      'source',
      'size',
      'hash',
      'name',
      'mime',
      'mode',
    });
    expect(args['mode'], 'view');
    expect(args['mime'], 'application/pdf');
    native.export.complete(native.result(args, 'viewed'));
    expect(await operation.result, HermesMediaExportResult.viewed);
    await operation.settled;
    // The viewer reads after its chooser returned, so only the route revokes.
    expect(native.calls, isNot(contains('cancel')));
    scope.close();
    await Future<void>.delayed(Duration.zero);
    expect(native.calls, contains('cancel'));
  });

  test('a type no installed app opens reports noHandler', () async {
    final operation = exporter.start(
      asset: _asset,
      source: '/synthetic/held.bin',
      mode: HermesMediaExportMode.view,
      scope: HermesMediaExportScope(),
    );
    final args = await native.entered.future;
    native.export.complete(native.result(args, 'no_handler'));
    expect(await operation.result, HermesMediaExportResult.noHandler);
    await operation.settled;
  });

  test('a viewed status is refused for a save', () async {
    final operation = exporter.start(
      asset: _asset,
      source: '/synthetic/held.bin',
      mode: HermesMediaExportMode.save,
      scope: HermesMediaExportScope(),
    );
    final args = await native.entered.future;
    native.cleanup = Completer<void>()..complete();
    native.export.complete(native.result(args, 'viewed'));
    expect(await operation.result, HermesMediaExportResult.unconfirmed);
    await operation.settled;
  });

  test('UI deadline does not release the file before native cleanup', () async {
    await exporter.quiesce();
    exporter = HermesMediaAndroidExport(
      namespace: 'a' * 64,
      channel: _channel,
      uiDeadline: const Duration(milliseconds: 20),
    );
    await exporter.ready;
    native.cleanup = Completer<void>();
    final operation = exporter.start(
      asset: _asset,
      source: '/synthetic/held.bin',
      mode: HermesMediaExportMode.save,
      scope: HermesMediaExportScope(),
    );
    await native.entered.future;
    expect(await operation.result, HermesMediaExportResult.unconfirmed);
    var settled = false;
    unawaited(operation.settled.then((_) => settled = true));
    await Future<void>.delayed(Duration.zero);
    expect(settled, isFalse);
    native.cleanup!.complete();
    await operation.settled;
  });
}
