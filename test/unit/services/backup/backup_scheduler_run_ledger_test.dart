// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_run_ledger.dart';

Future<String> _probeLedgerIsolate(String rootPath, bool scheduled) =>
    Isolate.run(() async {
      final ledger = BackupRunLedger(
        rootDirectory: () async => Directory(rootPath),
      );
      const identity = LocalDataIdentity.guest();
      try {
        if (scheduled) {
          final claim = await ledger.claim(
            identity: identity,
            window: 'cross-isolate',
            targets: {BackupTarget.local},
          );
          await claim?.close();
        } else {
          await ledger.runManualExclusive(identity, () async {});
        }
        return 'admitted';
      } on BackupRunLockBusy {
        return 'busy';
      }
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late DateTime now;
  late BackupRunLedger ledger;
  const identity = LocalDataIdentity.guest();
  const targets = {BackupTarget.local};

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final parent = Directory(
      '${Directory.current.path}/build/backup-core-tests',
    );
    await parent.create(recursive: true);
    root = await parent.createTemp('ledger-');
    now = DateTime.utc(2026, 9, 23);
    ledger = BackupRunLedger(
      clock: () => now,
      leaseDuration: const Duration(minutes: 1),
      rootDirectory: () async => root,
    );
  });

  tearDown(() async => root.delete(recursive: true));

  test('crashed claim expires and the next trigger recovers once', () async {
    final crashed = await ledger.claim(
      identity: identity,
      window: 'window-a',
      targets: targets,
    );
    expect(crashed, isNotNull);
    expect(
      (await ledger.outcomes(identity)).single.state,
      BackupRunState.attempted,
    );
    await crashed!.close(); // Simulate the OS releasing the lock at death.

    expect(
      await ledger.claim(
        identity: identity,
        window: 'window-a',
        targets: targets,
      ),
      isNull,
    );
    now = now.add(const Duration(minutes: 2));
    final recovered = await ledger.claim(
      identity: identity,
      window: 'window-a',
      targets: targets,
    );
    expect(recovered, isNotNull);
    await recovered!.finish(BackupRunState.verified);
    expect(
      await ledger.claim(
        identity: identity,
        window: 'window-a',
        targets: targets,
      ),
      isNull,
    );
    expect(
      (await ledger.outcomes(identity)).single.state,
      BackupRunState.verified,
    );
  });

  test('overlapping triggers admit one run', () async {
    final first = await ledger.claim(
      identity: identity,
      window: 'window-b',
      targets: targets,
    );
    expect(first, isNotNull);
    await expectLater(
      ledger.claim(identity: identity, window: 'window-b', targets: targets),
      throwsA(isA<BackupRunLockBusy>()),
    );
    await first!.finish(BackupRunState.verified);
    expect(
      await ledger.claim(
        identity: identity,
        window: 'window-b',
        targets: targets,
      ),
      isNull,
    );
  });

  test('unknown upload stays unknown and is never auto retried', () async {
    final claim = await ledger.claim(
      identity: identity,
      window: 'window-c',
      targets: targets,
    );
    await claim!.finish(
      BackupRunState.unknown,
      reason: BackupRunReason.uploadOutcomeUnknown,
    );
    final outcome = (await ledger.outcomes(identity)).single;
    expect(outcome.state, BackupRunState.unknown);
    expect(outcome.reason, BackupRunReason.uploadOutcomeUnknown);
    now = now.add(const Duration(hours: 1));
    expect(
      await ledger.claim(
        identity: identity,
        window: 'window-c',
        targets: targets,
      ),
      isNull,
    );
  });

  test(
    'confirmed failure retries the same window after persisted backoff',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      const window = 'monthly-pending-timestamp';
      for (final minutes in [5, 10, 20, 40, 80, 160, 320, 640, 1280, 1440]) {
        final claim = await ledger.claim(
          identity: identity,
          window: window,
          targets: targets,
        );
        expect(claim, isNotNull);
        await claim!.finish(
          BackupRunState.failed,
          reason: BackupRunReason.backupFailed,
        );
        // A reconstructed foreground owner must see the same deadline.
        ledger = BackupRunLedger(
          clock: () => now,
          rootDirectory: () async => root,
        );
        expect(
          await ledger.claim(
            identity: identity,
            window: window,
            targets: targets,
          ),
          isNull,
        );
        now = now.add(
          Duration(minutes: minutes) - const Duration(milliseconds: 1),
        );
        expect(
          await ledger.claim(
            identity: identity,
            window: window,
            targets: targets,
          ),
          isNull,
        );
        now = now.add(const Duration(milliseconds: 1));
      }
      expect(logs.join('\n'), contains('phase=retry_backoff'));
      final repaired = await ledger.claim(
        identity: identity,
        window: window,
        targets: targets,
      );
      expect(repaired, isNotNull);
      await repaired!.finish(BackupRunState.verified);
      now = now.add(const Duration(days: 40));
      expect(
        await ledger.claim(
          identity: identity,
          window: window,
          targets: targets,
        ),
        isNull,
      );
    },
  );

  test('manual and scheduled archive work share the account lock', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final manual = ledger.runManualExclusive(identity, () async {
      await ledger.runManualExclusive(identity, () async {
        entered.complete();
      });
      await release.future;
    });
    await entered.future;
    await expectLater(
      ledger.claim(
        identity: identity,
        window: 'window-manual',
        targets: targets,
      ),
      throwsA(isA<BackupRunLockBusy>()),
    );
    expect(await ledger.outcomes(identity), isEmpty);
    release.complete();
    await manual;
    final claim = await ledger.claim(
      identity: identity,
      window: 'window-manual',
      targets: targets,
    );
    expect(claim, isNotNull);
    await claim!.finish(BackupRunState.verified);
  });

  test(
    'actual manual ownership excludes another isolate manual and scheduled entry',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final owner = ledger.runManualExclusive(identity, () async {
        entered.complete();
        await release.future;
      });
      try {
        await entered.future;
        expect(await _probeLedgerIsolate(root.path, false), 'busy');
        // A busy scheduled trigger must stop before reaching its preference I/O.
        expect(await _probeLedgerIsolate(root.path, true), 'busy');
      } finally {
        release.complete();
        await owner;
      }
      expect(await _probeLedgerIsolate(root.path, false), 'admitted');
    },
  );

  test('scheduled facade call reuses its held claim', () async {
    final claim = await ledger.claim(
      identity: identity,
      window: 'window-nested',
      targets: targets,
    );
    var calls = 0;
    await ledger.runClaimed(
      claim!,
      () => ledger.runManualExclusive(identity, () async {
        calls++;
      }),
    );
    expect(calls, 1);
    await claim.finish(BackupRunState.verified);
  });

  test(
    'reconstructed facade shares only the live account resource scope',
    () async {
      final reconstructed = BackupRunLedger(rootDirectory: () async => root);
      var nestedCalls = 0;
      await ledger.runManualExclusive(identity, () async {
        await reconstructed.runManualExclusive(identity, () async {
          nestedCalls++;
        });
      });
      expect(nestedCalls, 1);
    },
  );

  test('independent facade cannot overlap a held manual action', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final first = ledger.runManualExclusive(identity, () async {
      entered.complete();
      await release.future;
    });
    try {
      await entered.future;
      final independent = BackupRunLedger(rootDirectory: () async => root);
      var calls = 0;
      await expectLater(
        independent.runManualExclusive(identity, () async {
          calls++;
        }),
        throwsA(isA<BackupRunLockBusy>()),
      );
      expect(calls, 0);
    } finally {
      release.complete();
      await first;
    }
  });

  test(
    'nested invocation owns its unresolved resource lookup before parent returns',
    () async {
      final lookupEntered = Completer<void>();
      final releaseLookup = Completer<void>();
      var lookups = 0;
      final heldLookupLedger = BackupRunLedger(
        rootDirectory: () async {
          if (++lookups == 2) {
            lookupEntered.complete();
            await releaseLookup.future;
          }
          return root;
        },
      );
      Future<void>? child;
      Object? childFailure;
      var parentSettled = false;
      var writes = 0;
      final parent = heldLookupLedger
          .runManualExclusive(identity, () async {
            child = heldLookupLedger
                .runManualExclusive(identity, () async {
                  writes++;
                })
                .then<void>(
                  (_) {},
                  onError: (Object error, StackTrace stack) {
                    childFailure = error;
                  },
                );
          })
          .then((_) => parentSettled = true);
      try {
        await lookupEntered.future;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(parentSettled, isFalse);
        await expectLater(
          ledger.runManualExclusive(identity, () async {}),
          throwsA(isA<BackupRunLockBusy>()),
        );
      } finally {
        releaseLookup.complete();
        await child;
        await parent;
      }
      expect(childFailure, isNull);
      expect(writes, 1);
    },
  );

  test(
    'already admitted child retains archive ownership after parent returns',
    () async {
      final childEntered = Completer<void>();
      final releaseChild = Completer<void>();
      Future<void>? child;
      var parentSettled = false;
      final parent = ledger
          .runManualExclusive(identity, () async {
            child = ledger.runManualExclusive(identity, () async {
              childEntered.complete();
              await releaseChild.future;
            });
            await childEntered.future;
          })
          .then((_) => parentSettled = true);
      try {
        await childEntered.future;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(
          parentSettled,
          isFalse,
          reason: 'The operation includes its already admitted child lifetime',
        );
      } finally {
        releaseChild.complete();
        await child;
        await parent;
      }
      expect(parentSettled, isTrue);
    },
  );

  test(
    'closed parent callback cannot borrow an admitted child scope',
    () async {
      final childEntered = Completer<void>();
      final releaseChild = Completer<void>();
      Future<void>? child;
      late Future<void> Function() escaped;
      var writes = 0;
      final parent = ledger.runManualExclusive(identity, () async {
        escaped = Zone.current.bindCallback(
          () => ledger.runManualExclusive(identity, () async {
            writes++;
          }),
        );
        child = ledger.runManualExclusive(identity, () async {
          childEntered.complete();
          await releaseChild.future;
        });
        await childEntered.future;
      });
      try {
        await childEntered.future;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await expectLater(escaped(), throwsStateError);
        expect(writes, 0);
      } finally {
        releaseChild.complete();
        await child;
        await parent;
      }
      await expectLater(escaped(), throwsStateError);
    },
  );

  test('same identity in another root must acquire its own resource', () async {
    final otherRoot = Directory('${root.path}/other-app-root');
    await otherRoot.create();
    final otherLedger = BackupRunLedger(rootDirectory: () async => otherRoot);
    await ledger.runManualExclusive(identity, () async {
      await otherLedger.runManualExclusive(identity, () async {
        expect(
          await File('${otherRoot.path}/backup_run_locks/guest.lock').exists(),
          isTrue,
          reason: 'Identity equality alone is not reentrant authority',
        );
      });
    });
  });

  test(
    'claim close waits for admitted work rather than exposing a live archive',
    () async {
      final claim = (await ledger.claim(
        identity: identity,
        window: 'close-with-child',
        targets: targets,
      ))!;
      final childEntered = Completer<void>();
      final releaseChild = Completer<void>();
      Future<void>? child;
      await ledger.runClaimed(claim, () async {
        child = ledger.runManualExclusive(identity, () async {
          childEntered.complete();
          await releaseChild.future;
        });
        await childEntered.future;
      });
      var closed = false;
      final closing = claim.close().then((_) => closed = true);
      try {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(closed, isFalse);
      } finally {
        releaseChild.complete();
        await child;
        await closing;
      }
      expect(closed, isTrue);
    },
  );
}
