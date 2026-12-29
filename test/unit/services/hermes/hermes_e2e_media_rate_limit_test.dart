// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  // Runs on every log line; a test moves its clock here.
  void Function(String line)? onLog;
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    logs = [];
    onLog = null;
    AppLogger.instance.installSessionSink((line) {
      logs.add(line);
      onLog?.call(line);
    });
    addTearDown(AppLogger.instance.clearSessionSink);
  });

  test('a refused download piece commits earlier events, waits without '
      'paging, then restarts the file and completes it', () async {
    final c = await _RefusedFile.open();
    await c.f.mailbox.reply('event', mailboxTextEvent(1));
    await c.sendFile(2);
    await c.f.mailbox.reply('event', mailboxTextEvent(3));

    await c.f.runtime.tick();

    expect(c.fetched, [0, 1]);
    expect(await c.cursor(), 1, reason: 'the event before the file commits');
    expect(c.f.mailbox.closes, 0, reason: 'the reader stays open');
    expect(c.f.connections(), 1);
    expect(c.reachability, isNot(contains(false)));
    expect(logs.join(), contains('stage=media_download'));
    expect(logs.join(), contains('reason=blob_rate_limited'));
    expect(logs.join(), contains('retryAfterMs=20000'));
    expect(logs.join(), isNot(contains('stage=tick ')));

    c.elapsed = const Duration(seconds: 19);
    await c.f.runtime.tick();

    expect(c.fetched, [0, 1], reason: 'no piece is requested before the wait');
    expect(await c.cursor(), 1);
    expect(c.reachability, isNot(contains(false)));

    c.elapsed = const Duration(seconds: 21);
    await c.f.runtime.tick();

    expect(c.fetched, [0, 1, 0, 1], reason: 'the writer restarts at piece 0');
    expect(await c.cursor(), 3);
    await c.expectFileReady();
    expect(c.reachability, isNot(contains(false)));
  });

  test('a refused file first on its page holds the page, not a gap', () async {
    final c = await _RefusedFile.open();
    await c.sendFile(1);
    await c.f.mailbox.reply('event', mailboxTextEvent(2));

    await c.f.runtime.tick();

    expect(c.fetched, [0, 1]);
    expect(await c.cursor(), 0, reason: 'the held file keeps the cursor');
    expect(c.f.mailbox.closes, 0, reason: 'the reader stays open');
    expect(c.f.connections(), 1);
    expect(c.reachability, isNot(contains(false)));
    expect(logs.join(), isNot(contains('sequence_gap')));
    expect(logs.join(), isNot(contains('stage=tick ')));

    c.elapsed = const Duration(seconds: 21);
    await c.f.runtime.tick();

    expect(c.fetched, [0, 1, 0, 1]);
    expect(await c.cursor(), 2);
    await c.expectFileReady();
    expect(c.reachability, isNot(contains(false)));
  });

  test('a page held at its file is no gap when the wait ends before the '
      'page is checked', () async {
    final c = await _RefusedFile.open();
    // Slow page work or a suspended app: the wait is over by the check.
    onLog = (line) {
      if (line.contains('stage=media_download')) {
        c.elapsed = const Duration(seconds: 60);
      }
    };
    await c.sendFile(1);
    await c.f.mailbox.reply('event', mailboxTextEvent(2));

    await c.f.runtime.tick();

    expect(logs.join(), contains('stage=media_download'));
    expect(logs.join(), isNot(contains('sequence_gap')));
    expect(logs.join(), isNot(contains('stage=tick ')));
    expect(c.f.mailbox.closes, 0, reason: 'the reader stays open');
    expect(c.reachability, isNot(contains(false)));

    await c.f.runtime.tick();

    expect(await c.cursor(), 2);
    await c.expectFileReady();
    expect(c.reachability, isNot(contains(false)));
  });

  test('after a held page, a page with nothing new is still a gap', () async {
    final c = await _RefusedFile.open();
    await c.sendFile(1);
    await c.f.runtime.tick();
    expect(await c.cursor(), 0);
    expect(logs.join(), isNot(contains('sequence_gap')));

    // The relay no longer returns the events the reader was promised.
    c.f.mailbox.history.clear();
    c.elapsed = const Duration(seconds: 21);
    await c.f.runtime.tick();

    expect(logs.join(), contains('sequence_gap'));
    expect(await c.cursor(), 0);
  });
}

/// A runtime with a real media vault and a two-piece file whose second piece
/// the relay refuses once with a 20 s Retry-After.
final class _RefusedFile {
  _RefusedFile._();

  late final ({
    HermesE2eRuntime runtime,
    RuntimeTestMailbox mailbox,
    AppDatabase db,
    int Function() connections,
  })
  f;
  var elapsed = Duration.zero;
  final reachability = <bool?>[];
  final fetched = <int>[];
  late final Map<String, dynamic> _manifest;

  static Future<_RefusedFile> open() async {
    final c = _RefusedFile._();
    final parent = Directory('build/hermes-rate-limit/media')
      ..createSync(recursive: true);
    final root = parent.createTempSync('case-');
    final oldPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.absolute.path);
    AppDirectories.clearCache();
    const identity = LocalDataIdentity.guest();
    final start = DateTime.now();
    late HermesMediaVaultPort vault;
    c.f = await runtimeTestFixture(
      now: () => start.add(c.elapsed),
      mailboxBackoffElapsed: () => c.elapsed,
      onConnectivity: (_, reachable) => c.reachability.add(reachable),
      createMediaVault: (repository) => vault = repository.createMediaVault(
        identity: identity,
        allowGuestE2e: true,
        admission: LocalDataWorkAdmissionBarrier(identity),
        exports: LocalDataExportOperationBarrier(),
        isCurrent: () => true,
      ),
    );
    addTearDown(() async {
      await c.f.runtime.close();
      await vault.quiesce();
      await HermesMediaVault.quiescePartition(identity);
      await c.f.db.close();
      await HermesMediaVault.releaseClosedPartition(identity);
      PathProviderPlatform.instance = oldPaths;
      AppDirectories.clearCache();
      await root.delete(recursive: true);
    });
    await SecureDatabaseEncryptionKeyStore().write(identity, '12' * 32);
    await _startManually(c.f.runtime);

    final bytes = List<int>.generate(65536 + 3, (i) => i % 251);
    c._manifest = <String, dynamic>{
      'v': 1,
      'binding': 'gw-vector',
      'epoch': 1,
      'file_id': 'ab' * 16,
      'key': 'cd' * 32,
      'nonce_prefix': 'ef' * 8,
      'size': bytes.length,
      'chunk_size': 65536,
      'chunks': 2,
      'sha256': hex(await sha256(bytes)),
      'filename': 'synthetic.bin',
      'mime': 'application/octet-stream',
    };
    final pieces = [
      await mediaSeal(c._manifest, 0, bytes.sublist(0, 65536)),
      await mediaSeal(c._manifest, 1, bytes.sublist(65536)),
    ];
    var refusals = 1;
    c.f.mailbox.fetchBlob = (file, index) async {
      c.fetched.add(index);
      if (index == 1 && refusals-- > 0) {
        throw const HermesBlobRateLimited(retryAfter: Duration(seconds: 20));
      }
      return pieces[index];
    };
    return c;
  }

  /// Sends the file as the agent's event at [sequence].
  Future<void> sendFile(int sequence) async {
    final media = mailboxTextEvent(sequence);
    media['metadata'] = {
      'version': 3,
      'contentKind': 'media',
      'textFormat': 'plain',
      'media': {
        'mediaId': _manifest['file_id'],
        'kind': 'document',
        'mime': _manifest['mime'],
        'filename': _manifest['filename'],
        'size': _manifest['size'],
        'sha256': _manifest['sha256'],
      },
      'recipient': {
        'deviceId': mailboxRoot,
        'deviceGeneration': mailboxGeneration,
        'capabilityRevisionAtEvent': 1,
        'responsibility': 'media_required',
      },
      'replyToMessageId': null,
      'reactions': <Object?>[],
    };
    await f.mailbox.reply('media_manifest', {
      'eventId': media['eventId'],
      'manifest': _manifest,
    });
    await f.mailbox.reply('event', media);
  }

  Future<int> cursor() async => (await f.runtime.repository.loadGatewayRecovery(
    'gw-vector',
  ))!.receiveCursor;

  Future<void> expectFileReady() async {
    final assets = await f.db.select(f.db.hermesMediaAssets).get();
    expect(assets.single.state, HermesMediaAssetState.ready);
  }
}

/// Starts without the periodic poll, so only the test's ticks run.
Future<void> _startManually(HermesE2eRuntime runtime) => runZoned(
  () => runtime.start(runtimeTestRoutes),
  zoneSpecification: ZoneSpecification(
    createPeriodicTimer: (self, parent, zone, duration, callback) =>
        _IdleTimer(),
  ),
);

class _IdleTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}
