// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/byoc/byoc_models.dart';
import 'package:unboundchat/services/byoc/durable_journal_io.dart';
import 'package:unboundchat/services/byoc/file_provisioning_store.dart';
import 'package:unboundchat/services/byoc/provisioning_state.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _ControlledSync extends DurableJournalIo {
  _ControlledSync(this.sync);
  final Future<void> Function(Directory) sync;

  @override
  Future<void> syncParent(Directory parent) => sync(parent);
}

class _CorruptPublication extends DurableJournalIo {
  @override
  Future<void> publish(File source, File destination) async {
    await super.publish(source, destination);
    await destination.writeAsString('PRIVATE_CORRUPT_CONTENT');
  }
}

ProvisioningState _state() => ProvisioningState(
  plan: ProvisioningPlan(
    operationId: '0123456789abcdef',
    provider: ByocProvider.hetzner,
    location: 'fsn1',
    serverType: 'cx23',
    image: 'ubuntu-24.04',
  ),
);

void main() {
  late Directory root;
  late File file;
  setUp(() async {
    root = await Directory('build').createTemp('durable-journal-');
    file = File('${root.path}/journal.json');
  });
  tearDown(() => root.delete(recursive: true));

  test('save cannot acknowledge before parent sync settles', () async {
    final release = Completer<void>();
    final synced = Completer<void>();
    var acknowledged = false;
    final store = FileProvisioningStore(
      file,
      io: _ControlledSync((parent) async {
        expect(parent.path, file.parent.path);
        expect(await file.readAsString(), jsonEncode(_state().toJson()));
        expect(await File('${file.path}.next').exists(), isFalse);
        synced.complete();
        await release.future;
      }),
    );
    final saving = store.exclusive(() => store.save(_state())).then((_) {
      acknowledged = true;
    });
    try {
      await Future.any([synced.future, saving]);
      expect(
        synced.isCompleted,
        isTrue,
        reason: 'Publication must sync the parent',
      );
      expect(acknowledged, isFalse);
    } finally {
      release.complete();
      await saving;
    }
    expect(acknowledged, isTrue);
  });

  test('parent sync failure refuses acknowledgement and logs a code', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final store = FileProvisioningStore(
      file,
      io: _ControlledSync((_) async {
        throw const FileSystemException('PRIVATE_DISK_SENTINEL');
      }),
    );
    await expectLater(
      store.exclusive(() => store.save(_state())),
      throwsA(
        isA<ByocException>()
            .having((e) => e.failure, 'outcome', ByocFailure.unknown)
            .having((e) => e.errorCode, 'code', AppErrorCode.byocJournalFailed),
      ),
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.provider.failed'),
          contains('operation=byoc_journal_save'),
          contains('errorCode=byoc_journal_failed'),
          contains('causeType=FileSystemException'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_DISK_SENTINEL')));
    expect(logs.join(), isNot(contains('state=ok')));
  });

  test('readback mismatch retains its diagnosis and logs no content', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final store = FileProvisioningStore(file, io: _CorruptPublication());
    await expectLater(
      store.exclusive(() => store.save(_state())),
      throwsA(
        isA<ByocException>().having(
          (e) => e.reason,
          'reason',
          'journal_readback_mismatch',
        ),
      ),
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.provider.failed'),
          contains('stage=readback'),
          contains('errorCode=byoc_journal_failed'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_CORRUPT_CONTENT')));
  });

  test(
    'native publication creates and replaces a readable checkpoint',
    () async {
      final store = FileProvisioningStore(file);
      await store.exclusive(() async {
        await store.save(_state());
        expect((await store.read())!.phase, ProvisioningPhase.planned);
        await store.save(_state().advance(ProvisioningPhase.creatingFirewall));
        expect((await store.read())!.phase, ProvisioningPhase.creatingFirewall);
      });
      expect(await File('${file.path}.next').exists(), isFalse);
    },
  );
}
