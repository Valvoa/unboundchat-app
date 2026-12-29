// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/storage/private_file_store.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/storage/private_files/private_file_operations.dart';
import '../../../helpers/private_file_probe_reason.dart';

Future<void> _isolateProbe(List<Object> arguments) async {
  final reply = arguments[0] as SendPort;
  const identity = LocalDataIdentity.guest();
  try {
    final owner = await PrivateFileOperationOwner.acquire(
      identity: identity,
      admission: LocalDataWorkAdmissionBarrier(identity),
      exports: LocalDataExportOperationBarrier(),
      lockDirectory: Directory(arguments[1] as String),
    );
    await owner.close();
    reply.send('acquired');
  } on PrivateFileException {
    reply.send('rejected');
  }
}

void main() {
  const guest = LocalDataIdentity.guest();
  late Directory root;
  late LocalDataWorkAdmissionBarrier admission;
  late LocalDataExportOperationBarrier exports;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('private-owner-');
    admission = LocalDataWorkAdmissionBarrier(guest);
    exports = LocalDataExportOperationBarrier();
  });
  tearDown(() => root.delete(recursive: true));
  Future<PrivateFileOperationOwner> acquire() =>
      PrivateFileOperationOwner.acquire(
        identity: guest,
        admission: admission,
        exports: exports,
        lockDirectory: root,
      );

  test(
    'same-root-isolate duplicate never opens a descriptor that releases the lock',
    () async {
      final owner = await acquire();
      addTearDown(owner.close);
      await expectLater(acquire(), throwsA(isA<PrivateFileException>()));
      final other = await Process.run('dart', [
        'test/fixtures/private_file_lock_child.dart',
        'probe',
        '${root.path}/guest.lock',
      ]);
      expect(other.exitCode, 73, reason: probeReason(other));
      await owner.close();
      await owner.close();
      final after = await Process.run('dart', [
        'test/fixtures/private_file_lock_child.dart',
        'probe',
        '${root.path}/guest.lock',
      ]);
      expect(after.exitCode, 0, reason: probeReason(after));
    },
  );

  test(
    'separate isolate is rejected without releasing original POSIX lock',
    () async {
      final owner = await acquire();
      addTearDown(owner.close);
      final response = ReceivePort();
      addTearDown(response.close);
      await Isolate.spawn(_isolateProbe, <Object>[
        response.sendPort,
        root.path,
      ]);
      expect(await response.first, 'rejected');
      final probe = await Process.run('dart', [
        'test/fixtures/private_file_lock_child.dart',
        'probe',
        '${root.path}/guest.lock',
      ]);
      expect(probe.exitCode, 73, reason: probeReason(probe));
    },
  );

  test('foreign process blocks ownership until actual process death', () async {
    final child = await Process.start('dart', [
      'test/fixtures/private_file_lock_child.dart',
      'hold',
      '${root.path}/guest.lock',
    ]);
    addTearDown(() async {
      child.kill(
        Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
      );
      await child.exitCode;
    });
    expect(
      await child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first,
      'owned',
    );
    await expectLater(acquire(), throwsA(isA<PrivateFileException>()));
    child.kill(
      Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
    );
    await child.exitCode;
    final owner = await acquire();
    await owner.close();
  });

  test(
    'graph A to B to A invalidates old generation after owner drain',
    () async {
      final owner = await acquire();
      var drained = false;
      final wait = exports.waitForIdle().then((_) => drained = true);
      await admission.closeAndWait();
      admission.open(LocalDataIdentity.authenticated('other'));
      await admission.closeAndWait();
      admission.open(guest);
      expect(owner.requireCurrent, throwsA(isA<PrivateFileException>()));
      expect(drained, isTrue);
      await owner.close();
      await wait;
      expect(drained, isTrue);
      final fresh = await acquire();
      expect(fresh.generation, isNot(owner.generation));
      expect(fresh.processNonce, isNot(owner.processNonce));
      await fresh.close();
    },
  );

  test(
    'close waits for real work before releasing OS lock and graph drain',
    () async {
      final owner = await acquire();
      final started = Completer<void>();
      final settled = Completer<void>();
      final work = owner.run(() async {
        started.complete();
        await settled.future;
      });
      await started.future;
      var closed = false;
      final closing = owner.close().then((_) => closed = true);
      try {
        final probe = await Process.run('dart', [
          'test/fixtures/private_file_lock_child.dart',
          'probe',
          '${root.path}/guest.lock',
        ]);
        expect(probe.exitCode, 73, reason: probeReason(probe));
        expect(closed, isFalse);
        settled.complete();
        await work;
        await closing;
        await exports.waitForIdle();
        expect(closed, isTrue);
      } finally {
        if (!settled.isCompleted) settled.complete();
        await work;
        await closing;
      }
    },
  );

  test('closing admission closes an idle owner and drains exports', () async {
    final owner = await acquire();
    addTearDown(owner.close);

    final closing = admission.closeAndWait();
    expect(owner.requireCurrent, throwsA(isA<PrivateFileException>()));
    await closing;
    await exports.waitForIdle();
  });

  test(
    'disposing admission provider invalidates captured file ownership',
    () async {
      final container = ProviderContainer();
      final barrier = container.read(localDataWorkAdmissionBarrierProvider);
      final owner = await PrivateFileOperationOwner.acquire(
        identity: guest,
        admission: barrier,
        exports: exports,
        lockDirectory: root,
      );
      container.dispose();
      expect(owner.requireCurrent, throwsA(isA<PrivateFileException>()));
      await owner.close();
    },
  );

  test('admission close keeps owner locked until work settles', () async {
    final owner = await acquire();
    addTearDown(owner.close);
    final started = Completer<void>();
    final settled = Completer<void>();
    final work = owner.run(() async {
      started.complete();
      await settled.future;
    });
    await started.future;

    final closing = admission.closeAndWait();
    var drained = false;
    final drain = exports.waitForIdle().then((_) => drained = true);
    try {
      final probe = await Process.run('dart', [
        'test/fixtures/private_file_lock_child.dart',
        'probe',
        '${root.path}/guest.lock',
      ]);
      expect(probe.exitCode, 73, reason: probeReason(probe));
      expect(drained, isFalse);

      settled.complete();
      await work;
      await closing;
      await drain;
      expect(drained, isTrue);
    } finally {
      if (!settled.isCompleted) settled.complete();
      await work;
      await closing;
      await drain;
    }
  });

  test(
    'complete invocation reenters SQL without waiting behind itself',
    () async {
      final owner = await acquire();
      addTearDown(owner.close);
      final result = await owner.runOperation(() async {
        return owner.runJournal(() async {
          return owner.runJournal(() async {
            owner.requireCurrent();
            return 17;
          });
        });
      });
      expect(result, 17);
    },
  );

  test('escaped returned invocation cannot admit independent work', () async {
    final owner = await acquire();
    addTearDown(owner.close);
    late Zone escaped;
    await owner.runOperation(() async {
      escaped = Zone.current;
    });
    var effects = 0;
    await expectLater(
      escaped.run(
        () => owner.runOperation(() async {
          effects++;
        }),
      ),
      throwsA(isA<PrivateFileException>()),
    );
    expect(effects, 0);
    await owner.runOperation(() async {
      effects++;
    });
    expect(effects, 1);
  });

  test(
    'parent joins admitted child even when its caller did not await it',
    () async {
      final owner = await acquire();
      addTearDown(owner.close);
      final nativeWritten = Completer<void>();
      final release = Completer<void>();
      final file = File('${root.path}/owned-child');
      late Future<void> child;
      var parentReturned = false;
      final parent = owner
          .runOperation(() async {
            child = owner.runOperation(() async {
              await file.writeAsBytes([4, 5, 6], flush: true);
              nativeWritten.complete();
              await release.future;
              await owner.runJournal(() async {
                owner.requireCurrent();
              });
            });
          })
          .then((_) => parentReturned = true);
      await nativeWritten.future;
      expect(await file.readAsBytes(), [4, 5, 6]);
      expect(parentReturned, isFalse);
      var closed = false;
      final closing = admission.closeAndWait().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(owner.requireCurrent, throwsA(isA<PrivateFileException>()));
      release.complete();
      await child;
      await parent;
      await closing;
      expect(parentReturned, isTrue);
      expect(closed, isTrue);
    },
  );

  test('non-file lock entry is rejected without opening it', () async {
    final target = File('${root.path}/other');
    await target.writeAsString('synthetic');
    await Directory('${root.path}/guest.lock').create();
    await expectLater(acquire(), throwsA(isA<PrivateFileException>()));
    expect(await target.readAsString(), 'synthetic');
  });

  test('headless engine root token does not grant file ownership', () {
    expect(
      PrivateFileOperationOwner.supportsEngine(isRoot: true, hasView: false),
      isFalse,
    );
    expect(
      PrivateFileOperationOwner.supportsEngine(isRoot: false, hasView: true),
      isFalse,
    );
    expect(
      PrivateFileOperationOwner.supportsEngine(isRoot: true, hasView: true),
      isTrue,
    );
  });
  test(
    'target retirement joins held target close and leaves unrelated consumer live',
    () async {
      final owner = await acquire();
      final entered = Completer<void>();
      final release = Completer<void>();
      final target = PrivateFileBinding(
        owner: guest,
        objectId: 'target',
        revision: 3,
        logicalLength: 17,
      );
      final other = PrivateFileBinding(
        owner: guest,
        objectId: 'other',
        revision: 3,
        logicalLength: 17,
      );
      late PrivateFileConsumerRegistration targetConsumer;
      late PrivateFileConsumerRegistration otherConsumer;
      var otherStops = 0;
      await owner.runOperation(() async {
        targetConsumer = owner.retainConsumer(
          binding: target,
          stopAndJoin: () => targetConsumer.settle(() async {
            entered.complete();
            await release.future;
          }),
        );
        otherConsumer = owner.retainConsumer(
          binding: other,
          stopAndJoin: () {
            otherStops++;
            return otherConsumer.settle(() async {});
          },
        );
      });
      var settled = false;
      final joinedTarget = owner.joinTargetConsumers(target);
      expect(
        identical(joinedTarget, owner.joinTargetConsumers(target)),
        isTrue,
      );
      final retirement = joinedTarget.then((_) => settled = true);
      try {
        await entered.future;
        expect(settled, false);
        expect(otherStops, 0);
        expect(otherConsumer.isRevoked, false);
        expect(owner.hasActiveConsumers, true);
        expect(await otherConsumer.run(() async => 19), 19);
        await expectLater(
          owner.runOperation(() async {
            owner.retainConsumer(binding: target, stopAndJoin: () async {});
          }),
          throwsA(isA<PrivateFileException>()),
        );
        release.complete();
        await retirement;
        expect(targetConsumer.isRevoked, true);
        expect(otherStops, 0);
        expect(owner.hasActiveConsumers, true);
        expect(await otherConsumer.run(() async => 23), 23);
      } finally {
        if (!release.isCompleted) release.complete();
        await retirement;
        await otherConsumer.settle(() async {});
        await owner.close();
      }
    },
  );

  for (final ambiguous in ['unbound', 'differentLength']) {
    test(
      'target retirement refuses $ambiguous actual consumer ownership without canceling it',
      () async {
        final owner = await acquire();
        final target = PrivateFileBinding(
          owner: guest,
          objectId: 'target',
          revision: 3,
          logicalLength: 17,
        );
        late PrivateFileConsumerRegistration consumer;
        var stops = 0;
        await owner.runOperation(() async {
          consumer = owner.retainConsumer(
            binding: ambiguous == 'unbound'
                ? null
                : PrivateFileBinding(
                    owner: guest,
                    objectId: 'target',
                    revision: 3,
                    logicalLength: 18,
                  ),
            stopAndJoin: () {
              stops++;
              return consumer.settle(() async {});
            },
          );
        });
        try {
          await expectLater(
            owner.joinTargetConsumers(target),
            throwsA(isA<PrivateFileException>()),
          );
          expect(stops, 0);
          expect(consumer.isRevoked, false);
          expect(owner.hasActiveConsumers, true);
        } finally {
          await consumer.settle(() async {});
          await owner.close();
        }
      },
    );
  }
}
