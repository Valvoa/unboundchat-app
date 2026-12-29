// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/restore_open_guard.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// What a restore in this process asks of everyone else's connection.
void main() {
  const identity = LocalDataIdentity.guest();
  late AppDatabase database;
  late int opened;
  late Completer<void> waiting;

  setUp(() async {
    final app = await Directory('build').createTemp('restore-guard-');
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(app.absolute.path);
    RestoreGuard.restoring.add(identity);
    opened = 0;
    waiting = Completer<void>();
    AppLogger.instance.installSessionSink((line) {
      if (line.contains('phase=database_open_waiting') &&
          !waiting.isCompleted) {
        waiting.complete();
      }
    });
    addTearDown(AppLogger.instance.clearSessionSink);
    database = AppDatabase.forTesting(
      RestoreGuard(
        identity,
        LazyDatabase(() {
          opened++;
          return NativeDatabase.memory();
        }),
      ),
    );
    addTearDown(() async {
      await database.close();
      RestoreGuard.restoring.remove(identity);
      PathProviderPlatform.instance = previousPaths;
      await app.delete(recursive: true);
    });
  });

  Future<void> query() => database.customSelect('SELECT 1').get();

  for (final first in [0, 1]) {
    test('overlapping checks each keep the database closed, '
        'number $first ends first', () async {
      final ends = [Completer<void>(), Completer<void>()];
      final checks = [
        for (final end in ends) RestoreGuard.hold(identity, () => end.future),
      ];
      final screen = query();
      await waiting.future;

      ends[first].complete();
      await checks[first];
      await pumpEventQueue();
      expect(opened, 0, reason: 'the other check still reads the file');

      ends[1 - first].complete();
      await screen;
      expect(opened, 1);
    });
  }

  test('a failed check refuses who waited, and the next query opens', () async {
    final end = Completer<void>();
    final check = RestoreGuard.hold(identity, () => end.future);
    final checkFails = expectLater(check, throwsStateError);
    final screen = expectLater(
      query(),
      throwsA(_admission(LocalDataWorkAdmissionReason.restoreUnfinished)),
    );
    await waiting.future;

    end.completeError(StateError('synthetic check failure'));

    await checkFails;
    await screen;
    expect(opened, 0);
    await query();
    expect(opened, 1);
  });

  test('closing the app ends a waiting query while the check runs', () async {
    final end = Completer<void>();
    final check = RestoreGuard.hold(identity, () => end.future);
    final app = ProviderContainer();
    final file = await AppDatabase.getDatabaseFile();
    final screen = expectLater(
      app.read(databaseProvider).customSelect('SELECT 1').get(),
      throwsA(_admission(LocalDataWorkAdmissionReason.closed)),
    );
    await waiting.future;

    app.dispose();

    await screen;
    expect(file.existsSync(), isFalse, reason: 'opened after closing');
    end.complete();
    await check;
  });

  test('only a query with a pass gets through, also once open', () async {
    final end = Completer<void>();
    final check = RestoreGuard.hold(identity, () => end.future);
    late Future<void> leftBehind;
    final leftAsks = Completer<void>();
    var leftDone = false;
    await RestoreGuard.pass(() async {
      leftBehind = leftAsks.future.then((_) => query());
      await query();
    });
    expect(opened, 1);

    // An open connection also waits: its write would change the file. So does
    // what a passed query left running.
    var screenDone = false;
    final screen = query().then((_) => screenDone = true);
    leftAsks.complete();
    final left = leftBehind.then((_) => leftDone = true);
    await waiting.future;
    await AppDatabase.getDatabaseFile();
    await pumpEventQueue();
    expect((screenDone, leftDone), (false, false));

    end.complete();
    await Future.wait([check, screen, left]);
  });

  test('a step that forgot its pass fails instead of waiting for itself', () {
    return _withFastTimers(() async {
      final stepEnded = Completer<void>();
      late final Future<void> service;
      final check = RestoreGuard.hold(identity, () async {
        await RestoreGuard.hold(identity, () async {
          // What a finished step left running waits like everyone else.
          service = expectLater(
            stepEnded.future.then((_) => query()),
            throwsA(_admission(LocalDataWorkAdmissionReason.restoreUnfinished)),
          );
        });
        stepEnded.complete();
        await query();
      });

      await expectLater(
        check,
        throwsA(_admission(LocalDataWorkAdmissionReason.restoreUnfinished)),
      );
      await service;
      expect(opened, 0);
    });
  });
}

/// Ten seconds pass in a tenth of one.
Future<void> _withFastTimers(Future<void> Function() body) => runZoned(
  body,
  zoneSpecification: ZoneSpecification(
    createTimer: (_, parent, zone, duration, run) =>
        parent.createTimer(zone, duration ~/ 100, run),
  ),
);

Matcher _admission(LocalDataWorkAdmissionReason reason) =>
    isA<LocalDataWorkAdmissionException>().having(
      (error) => error.reason,
      'reason',
      reason,
    );
