// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/cost/cost_reservation_journal.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/mock_services.dart';

void main() {
  const identity = LocalDataIdentity.guest();
  late MockSecureStorageService storage;
  late Map<String, String> durable;
  late bool failWrite;

  setUp(() {
    durable = {};
    failWrite = false;
    storage = MockSecureStorageService();
    when(() => storage.localDataIdentity).thenReturn(identity);
    when(() => storage.read(any())).thenAnswer(
      (call) async => durable[call.positionalArguments[0] as String],
    );
    when(() => storage.delete(any())).thenAnswer((call) async {
      durable.remove(call.positionalArguments[0] as String);
    });
    when(() => storage.write(any(), any())).thenAnswer((call) async {
      if (failWrite) throw StateError('write failed');
      durable[call.positionalArguments[0] as String] =
          call.positionalArguments[1] as String;
    });
  });

  Future<GenerationAdmissionReservation> dispatch(
    CostReservationLedger ledger,
  ) async {
    ledger.reserve(
      identity: identity,
      generationId: 'operation',
      amount: 2,
      provider: ApiProviderType.openRouter,
      modelId: 'model',
      now: DateTime.utc(2026, 9, 1),
    );
    late GenerationAdmissionReservation admission;
    admission = GenerationAdmissionReservation(
      identity: identity,
      reservationId: 'operation',
      release: () => ledger.reconcile(
        identity: identity,
        generationId: 'operation',
        now: DateTime.utc(2026, 9, 1),
      ),
      dispatch: () => ledger.dispatch(admission),
    );
    await admission.dispatch();
    return admission;
  }

  // A blocked row stays unknown until max hold age, never until reconciliation.
  // Columns are: no pointer, pointer A, pointer B, invalid target. Expectations
  // come from the recovery contract, not from the loader's selection logic.
  const recoveryTable = [
    (
      'absent',
      'absent',
      [(null, false), (null, true), (null, true), (null, true)],
    ),
    (
      'absent',
      'valid',
      [('B', false), ('B', true), ('B', false), ('B', false)],
    ),
    (
      'absent',
      'unreadable',
      [(null, true), (null, true), (null, true), (null, true)],
    ),
    (
      'valid',
      'absent',
      [('A', false), ('A', false), ('A', true), ('A', false)],
    ),
    (
      'valid',
      'valid',
      [('B', false), ('A', false), ('B', false), ('B', false)],
    ),
    (
      'valid',
      'unreadable',
      [('A', true), ('A', true), ('A', true), ('A', true)],
    ),
    (
      'unreadable',
      'absent',
      [(null, true), (null, true), (null, true), (null, true)],
    ),
    (
      'unreadable',
      'valid',
      [('B', true), ('B', true), ('B', true), ('B', true)],
    ),
    (
      'unreadable',
      'unreadable',
      [(null, true), (null, true), (null, true), (null, true)],
    ),
  ];
  const pointers = [null, '0', '1', '2'];
  for (final row in recoveryTable) {
    for (var column = 0; column < pointers.length; column++) {
      test(
        'recovery table A=${row.$1} B=${row.$2} pointer=${pointers[column]}',
        () async {
          // Test a parse failure, an integrity failure, and a storage read failure
          // for every unreadable slot. None supplies a trustworthy old revision.
          for (final damage in ['json', 'checksum', 'read']) {
            durable.clear();
            when(() => storage.read(any())).thenAnswer(
              (call) async => durable[call.positionalArguments[0] as String],
            );
            final writer = CostReservationJournal(storage, identity);
            await writer.read();
            for (final name in ['A', 'B']) {
              await writer.replace([
                CostReservationJournalEntry(
                  operationId: 'hold-$name',
                  provider: ApiProviderType.openRouter,
                  modelId: 'model',
                  createdAt: DateTime.utc(2026, 9, 1),
                  amount: 2,
                ),
              ]);
            }
            final states = [row.$1, row.$2];
            final unreadable = <String>{};
            for (var slot = 0; slot < states.length; slot++) {
              final key = '${CostReservationJournal.storageName}.$slot';
              if (states[slot] == 'absent') {
                durable.remove(key);
              } else if (states[slot] == 'unreadable') {
                unreadable.add(key);
                if (damage == 'json') durable[key] = '{broken';
                if (damage == 'checksum') {
                  durable[key] = durable[key]!.replaceFirst(
                    '"amount":2.0',
                    '"amount":0.0',
                  );
                }
              }
            }
            if (damage == 'read') {
              when(() => storage.read(any())).thenAnswer((call) async {
                final key = call.positionalArguments[0] as String;
                if (unreadable.contains(key)) {
                  throw StateError('slot unreadable');
                }
                return durable[key];
              });
            }
            final pointer = pointers[column];
            if (pointer == null) {
              durable.remove(CostReservationJournal.storageName);
            } else {
              durable[CostReservationJournal.storageName] = pointer;
            }
            final (recovered, blocked) = row.$3[column];
            final expectedIds = recovered == null
                ? <String>[]
                : ['hold-$recovered'];
            final expectedPointer = switch (recovered) {
              'A' => '0',
              'B' => '1',
              _ => pointer,
            };
            final ledger = CostReservationLedger();
            await expectLater(ledger.initialize(identity, storage), completes);
            expect(
              ledger.entries(identity).map((entry) => entry.operationId),
              expectedIds,
              reason: damage,
            );
            expect(
              durable[CostReservationJournal.storageName],
              expectedPointer,
              reason: damage,
            );
            expect(ledger.journalReady(identity), !blocked, reason: damage);
            if (blocked) {
              expect(
                durable['${CostReservationJournal.storageName}.unknown'],
                contains('firstSeenUnreadableAt'),
                reason: damage,
              );
            }
            // Pointer repair must not make a second boot forget unknown bills.
            final restarted = CostReservationLedger();
            await expectLater(
              restarted.initialize(identity, storage),
              completes,
            );
            expect(
              restarted.entries(identity).map((entry) => entry.operationId),
              expectedIds,
              reason: damage,
            );
            expect(restarted.journalReady(identity), !blocked, reason: damage);
            await expectLater(
              dispatch(restarted),
              blocked ? throwsStateError : completes,
            );
          }
        },
      );
    }
  }

  for (final pointer in [null, '2']) {
    test('newest unpointed snapshot can be A: pointer=$pointer', () async {
      final journal = CostReservationJournal(storage, identity);
      await journal.read();
      for (var revision = 1; revision <= 3; revision++) {
        await journal.replace([
          CostReservationJournalEntry(
            operationId: 'operation',
            provider: ApiProviderType.openRouter,
            modelId: 'model',
            createdAt: DateTime.utc(2026, 9, 1),
            amount: revision.toDouble(),
          ),
        ]);
      }
      if (pointer == null) {
        durable.remove(CostReservationJournal.storageName);
      } else {
        durable[CostReservationJournal.storageName] = pointer;
      }
      final restarted = CostReservationLedger();
      await expectLater(restarted.initialize(identity, storage), completes);
      expect(restarted.entries(identity).single.amount, 3);
      expect(durable[CostReservationJournal.storageName], '0');
      await expectLater(dispatch(restarted), completes);
    });
  }

  test(
    'a readable slot on next boot does not erase saved uncertainty',
    () async {
      final ledger = CostReservationLedger();
      await ledger.initialize(identity, storage);
      await dispatch(ledger);
      await ledger.flush(identity);
      when(
        () => storage.read('${CostReservationJournal.storageName}.0'),
      ).thenThrow(StateError('older slot unavailable'));
      final firstRestart = CostReservationLedger();
      await firstRestart.initialize(identity, storage);
      expect(firstRestart.journalReady(identity), isFalse);
      when(
        () => storage.read('${CostReservationJournal.storageName}.0'),
      ).thenAnswer(
        (_) async => durable['${CostReservationJournal.storageName}.0'],
      );
      final secondRestart = CostReservationLedger();
      await secondRestart.initialize(identity, storage);
      expect(secondRestart.entries(identity).single.operationId, 'operation');
      expect(secondRestart.journalReady(identity), isFalse);
      await expectLater(dispatch(secondRestart), throwsStateError);
    },
  );

  for (final fault in [
    'unknown write',
    'unknown readback',
    'pointer write',
    'pointer readback',
  ]) {
    test('recovery $fault failure keeps holds and blocks dispatch', () async {
      final ledger = CostReservationLedger();
      await ledger.initialize(identity, storage);
      await dispatch(ledger);
      durable.remove(CostReservationJournal.storageName);
      durable['${CostReservationJournal.storageName}.1'] = '{broken';
      final key = fault.startsWith('unknown')
          ? '${CostReservationJournal.storageName}.unknown'
          : CostReservationJournal.storageName;
      if (fault.endsWith('write')) {
        when(
          () => storage.write(key, any()),
        ).thenThrow(StateError('repair write failed'));
      } else {
        when(() => storage.read(key)).thenAnswer((_) async => null);
      }
      final restarted = CostReservationLedger();
      await expectLater(restarted.initialize(identity, storage), completes);
      expect(restarted.entries(identity).single.operationId, 'operation');
      expect(restarted.journalReady(identity), isFalse);
      await expectLater(dispatch(restarted), throwsStateError);
      if (fault.startsWith('unknown')) {
        expect(durable[CostReservationJournal.storageName], isNull);
      }
    });
  }

  for (final writes in [1, 4]) {
    for (final crash in [
      'body without pointer',
      'both slots without pointer',
      'invalid pointer',
      'pointer with missing slot',
      'pointer with corrupt slot',
      'pointer with altered valid JSON',
      'only corrupt slots',
    ]) {
      test('$writes writes: $crash recovers without throwing', () async {
        final journal = CostReservationJournal(storage, identity);
        await journal.read();
        for (var write = 1; write <= writes; write++) {
          await journal.replace([
            CostReservationJournalEntry(
              operationId: 'operation',
              provider: ApiProviderType.openRouter,
              modelId: 'model',
              createdAt: DateTime.utc(2026, 9, 1),
              amount: write.toDouble(),
            ),
          ]);
        }
        final pointer = durable[CostReservationJournal.storageName]!;
        final selectedKey = '${CostReservationJournal.storageName}.$pointer';
        final previous =
            '${CostReservationJournal.storageName}.${1 - int.parse(pointer)}';
        final damaged =
            crash.contains('missing') ||
            crash.contains('corrupt') ||
            crash.contains('altered');
        switch (crash) {
          case 'body without pointer':
            durable.remove(CostReservationJournal.storageName);
            durable.remove(previous);
          case 'both slots without pointer':
            durable.remove(CostReservationJournal.storageName);
          case 'invalid pointer':
            durable[CostReservationJournal.storageName] = 'invalid';
          case 'pointer with missing slot':
            durable.remove(selectedKey);
          case 'pointer with corrupt slot':
            durable[selectedKey] = '{broken';
          case 'pointer with altered valid JSON':
            durable[selectedKey] = durable[selectedKey]!.replaceFirst(
              '"amount":$writes.0',
              '"amount":0.0',
            );
          case 'only corrupt slots':
            durable[selectedKey] = '{broken';
            durable[previous] = '{broken';
        }
        final expectedHolds =
            damaged && (writes == 1 || crash == 'only corrupt slots') ? 0 : 1;
        final restarted = CostReservationLedger();
        await expectLater(restarted.initialize(identity, storage), completes);
        expect(restarted.entries(identity), hasLength(expectedHolds));
        if (expectedHolds == 1) {
          expect(
            restarted.entries(identity).single.amount,
            damaged ? writes - 1 : writes,
          );
          expect(
            durable[CostReservationJournal.storageName],
            damaged ? '${1 - int.parse(pointer)}' : pointer,
          );
        }
        expect(restarted.journalReady(identity), !damaged);
        final again = CostReservationLedger();
        await expectLater(again.initialize(identity, storage), completes);
        expect(again.entries(identity), hasLength(expectedHolds));
        expect(again.journalReady(identity), !damaged);
        if (damaged) {
          await expectLater(dispatch(again), throwsStateError);
        } else {
          await expectLater(dispatch(again), completes);
        }
      });
    }
  }

  test(
    'first pointer write failure recovers the saved dispatch intent',
    () async {
      final ledger = CostReservationLedger();
      await ledger.initialize(identity, storage);
      when(
        () => storage.write(CostReservationJournal.storageName, any()),
      ).thenThrow(StateError('pointer not saved'));
      await expectLater(dispatch(ledger), throwsStateError);
      when(
        () => storage.write(CostReservationJournal.storageName, any()),
      ).thenAnswer((call) async {
        durable[CostReservationJournal.storageName] =
            call.positionalArguments[1] as String;
      });
      final restarted = CostReservationLedger();
      await expectLater(restarted.initialize(identity, storage), completes);
      expect(restarted.entries(identity).single.operationId, 'operation');
      expect(durable[CostReservationJournal.storageName], '0');
      expect(restarted.journalReady(identity), isTrue);
    },
  );

  test('fresh ledger restores dispatch intent without a remote ID', () async {
    final first = CostReservationLedger();
    await first.initialize(identity, storage);
    final admission = await dispatch(first);
    admission.release();
    final second = CostReservationLedger();
    await second.initialize(identity, storage);
    expect(second.activeCount(identity, DateTime.utc(2026, 10, 1)), 1);
    expect(second.totals(identity, DateTime.utc(2026, 9, 20)).monthly, 2);
    expect(second.totals(identity, DateTime.utc(2026, 10, 1)).monthly, 0);
    expect(second.entries(identity).single.operationId, 'operation');
  });

  test('mapping retains operation identity and original UTC period', () async {
    final ledger = CostReservationLedger();
    await ledger.initialize(identity, storage);
    await dispatch(ledger);
    ledger.replace(
      identity: identity,
      previousGenerationId: 'operation',
      generationId: 'gen-real',
      amount: 3,
      provider: ApiProviderType.openRouter,
      modelId: 'model',
      now: DateTime.utc(2026, 10, 1),
    );
    await ledger.flush(identity);
    final restarted = CostReservationLedger();
    await restarted.initialize(identity, storage);
    final row = restarted.entries(identity).single;
    expect(row.operationId, 'operation');
    expect(row.generationId, 'gen-real');
    expect(row.createdAt, DateTime.utc(2026, 9, 1));
  });

  test(
    'failed replacement preserves confirmed local hold and blocks dispatch',
    () async {
      final ledger = CostReservationLedger();
      await ledger.initialize(identity, storage);
      await dispatch(ledger);
      ledger.replace(
        identity: identity,
        previousGenerationId: 'operation',
        generationId: 'gen-real',
        amount: 3,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
        now: DateTime.utc(2026, 9, 2),
      );
      failWrite = true;
      await expectLater(ledger.flush(identity), throwsStateError);
      expect(ledger.journalReady(identity), isFalse);
      final restarted = CostReservationLedger();
      await restarted.initialize(identity, storage);
      expect(restarted.entries(identity).single.generationId, 'operation');
    },
  );

  test(
    'interrupted pointer acknowledgement retains the complete ID mapping',
    () async {
      final ledger = CostReservationLedger();
      await ledger.initialize(identity, storage);
      await dispatch(ledger);
      final oldPointer = durable[CostReservationJournal.storageName]!;
      final oldSnapshot =
          durable['${CostReservationJournal.storageName}.$oldPointer'];
      ledger.replace(
        identity: identity,
        previousGenerationId: 'operation',
        generationId: 'gen-real',
        amount: 3,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
        now: DateTime.utc(2026, 9, 2),
      );
      when(
        () => storage.write(CostReservationJournal.storageName, any()),
      ).thenAnswer((call) async {
        durable[CostReservationJournal.storageName] =
            call.positionalArguments[1] as String;
        throw StateError('acknowledgement lost');
      });
      await expectLater(ledger.flush(identity), throwsStateError);
      expect(
        durable['${CostReservationJournal.storageName}.$oldPointer'],
        oldSnapshot,
      );
      final restarted = CostReservationLedger();
      await restarted.initialize(identity, storage);
      expect(restarted.entries(identity).single.operationId, 'operation');
      expect(restarted.entries(identity).single.generationId, 'gen-real');
    },
  );

  test('same ledger reload after body write keeps one operation', () async {
    final ledger = CostReservationLedger();
    await ledger.initialize(identity, storage);
    await dispatch(ledger);
    void mapGeneration() => ledger.replace(
      identity: identity,
      previousGenerationId: 'operation',
      generationId: 'gen-real',
      amount: 3,
      provider: ApiProviderType.openRouter,
      modelId: 'model',
      now: DateTime.utc(2026, 9, 2),
    );
    mapGeneration();
    when(
      () => storage.write(CostReservationJournal.storageName, any()),
    ).thenThrow(StateError('pointer write failed'));
    await expectLater(ledger.flush(identity), throwsStateError);
    await ledger.initialize(identity, storage);
    expect(ledger.entries(identity), hasLength(1));
    mapGeneration();
    when(
      () => storage.write(CostReservationJournal.storageName, any()),
    ).thenAnswer((call) async {
      durable[CostReservationJournal.storageName] =
          call.positionalArguments[1] as String;
    });
    await ledger.flush(identity);
    final restarted = CostReservationLedger();
    await restarted.initialize(identity, storage);
    expect(restarted.entries(identity), hasLength(1));
    expect(restarted.entries(identity).single.generationId, 'gen-real');
  });

  test(
    'corrupt newest slot restores confirmed hold and blocks admission',
    () async {
      final ledger = CostReservationLedger();
      await ledger.initialize(identity, storage);
      await dispatch(ledger);
      await ledger.flush(identity);
      final pointer = durable[CostReservationJournal.storageName]!;
      durable['${CostReservationJournal.storageName}.$pointer'] = '{broken';
      final restarted = CostReservationLedger();
      await restarted.initialize(identity, storage);
      expect(restarted.entries(identity), hasLength(1));
      expect(restarted.totals(identity, DateTime.utc(2026, 9, 1)).monthly, 2);
      expect(restarted.journalReady(identity), isFalse);
      await expectLater(dispatch(restarted), throwsStateError);
    },
  );

  test('corrupt journal never becomes an empty ready ledger', () async {
    durable[CostReservationJournal.storageName] = 'corrupt';
    final ledger = CostReservationLedger();
    await expectLater(ledger.initialize(identity, storage), completes);
    expect(ledger.journalReady(identity), isFalse);
  });

  test(
    'missing nullable fields are malformed rather than an empty journal',
    () {
      expect(
        () => CostReservationJournalEntry.fromJson({
          'operationId': 'op',
          'provider': 'openRouter',
          'modelId': 'model',
          'createdAt': '2026-09-01T00:00:00.000Z',
          'state': 'dispatchedUnresolved',
        }),
        throwsFormatException,
      );
    },
  );

  test('read failure blocks readiness', () async {
    when(() => storage.read(any())).thenThrow(StateError('read failed'));
    final ledger = CostReservationLedger();
    await expectLater(ledger.initialize(identity, storage), completes);
    expect(ledger.journalReady(identity), isFalse);
  });

  test('unconfirmed read-back blocks dispatch', () async {
    final ledger = CostReservationLedger();
    await ledger.initialize(identity, storage);
    when(() => storage.read(any())).thenAnswer((_) async => null);
    await expectLater(dispatch(ledger), throwsStateError);
    expect(ledger.journalReady(identity), isFalse);
    expect(ledger.activeCount(identity, DateTime.utc(2026, 9, 1)), 1);
  });

  test(
    'full journal refuses new records without replacing confirmed state',
    () async {
      final journal = CostReservationJournal(storage, identity);
      await journal.read();
      final rows = List.generate(
        CostReservationJournal.maxRecords,
        (index) => CostReservationJournalEntry(
          operationId: 'operation-$index',
          provider: ApiProviderType.openRouter,
          modelId: 'model',
          createdAt: DateTime.utc(2026, 9, 1),
        ),
      );
      await journal.replace(rows);
      expect(
        (await CostReservationJournal(storage, identity).read()).length,
        CostReservationJournal.maxRecords,
      );
      final confirmed = Map<String, String>.of(durable);
      await expectLater(
        journal.replace([
          ...rows,
          CostReservationJournalEntry(
            operationId: 'overflow',
            provider: ApiProviderType.openRouter,
            modelId: 'model',
            createdAt: DateTime.utc(2026, 9, 1),
          ),
        ]),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            'Cost journal full',
          ),
        ),
      );
      expect(durable, confirmed);
      expect(
        (await CostReservationJournal(storage, identity).read()).length,
        CostReservationJournal.maxRecords,
      );
    },
  );

  test(
    'unknown age clears uncertainty but retains readable holds through reboot',
    () async {
      final t0 = DateTime.utc(2026, 9, 1);
      final bound = CostReservationLedger().maxAge;
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final first = CostReservationLedger();
      await first.initialize(identity, storage, now: t0);
      await dispatch(first);
      await first.flush(identity);
      durable['${CostReservationJournal.storageName}.1'] = '{broken';
      await CostReservationLedger().initialize(identity, storage, now: t0);
      final marker = durable['${CostReservationJournal.storageName}.unknown']!;
      expect(jsonDecode(marker)['firstSeenUnreadableAt'], t0.toIso8601String());
      for (final time in [
        t0.add(bound).subtract(const Duration(seconds: 1)),
        t0.subtract(const Duration(days: 30)),
      ]) {
        final restarted = CostReservationLedger();
        await restarted.initialize(identity, storage, now: time);
        expect(restarted.journalReady(identity), isFalse);
        expect(restarted.entries(identity), hasLength(1));
        expect(
          durable['${CostReservationJournal.storageName}.unknown'],
          marker,
        );
        await expectLater(dispatch(restarted), throwsStateError);
      }
      final expired = CostReservationLedger();
      await expired.initialize(identity, storage, now: t0.add(bound));
      expect(expired.journalReady(identity), isTrue);
      expect(expired.entries(identity).single.operationId, 'operation');
      for (final slot in [0, 1]) {
        expect(
          jsonDecode(
            durable['${CostReservationJournal.storageName}.$slot']!,
          )['records'],
          hasLength(1),
        );
      }
      expect(durable['${CostReservationJournal.storageName}.unknown'], isNull);
      final reboot = CostReservationLedger();
      await reboot.initialize(identity, storage, now: t0.add(bound));
      expect(reboot.entries(identity).single.operationId, 'operation');
      expect(reboot.totals(identity, t0.add(bound)).monthly, 2);
      reboot.reconcile(
        identity: identity,
        generationId: 'operation',
        now: t0.add(bound),
      );
      await reboot.flush(identity);
      final settled = CostReservationLedger();
      await settled.initialize(identity, storage, now: t0.add(bound));
      expect(settled.entries(identity), isEmpty);
      expect(
        lines.where(
          (line) =>
              line.contains('event=analytics.cost_unknown_expiry.observed'),
        ),
        hasLength(1),
      );
    },
  );

  test(
    'expiry keeps the confirmed snapshot instead of resurrecting an older hold',
    () async {
      final t0 = DateTime.utc(2026, 9, 1);
      final ledger = CostReservationLedger();
      await ledger.initialize(identity, storage, now: t0);
      await dispatch(ledger);
      ledger.reconcile(identity: identity, generationId: 'operation', now: t0);
      await ledger.flush(identity);
      // The confirmed snapshot is empty; the inactive snapshot still has the
      // already-settled operation. A persisted uncertainty marker cannot revive it.
      durable['${CostReservationJournal.storageName}.unknown'] = jsonEncode({
        'version': 1,
        'firstSeenUnreadableAt': t0.toIso8601String(),
      });
      final expiredAt = t0.add(CostReservationJournal.maxHoldAge);
      final restarted = CostReservationLedger();
      await restarted.initialize(identity, storage, now: expiredAt);
      expect(restarted.journalReady(identity), isTrue);
      expect(restarted.entries(identity), isEmpty);
      for (final slot in [0, 1]) {
        expect(
          jsonDecode(
            durable['${CostReservationJournal.storageName}.$slot']!,
          )['records'],
          isEmpty,
        );
      }
    },
  );

  test(
    'expiry retains a newer in-memory alias for the readable operation',
    () async {
      final t0 = DateTime.utc(2026, 9, 1);
      final first = CostReservationLedger();
      await first.initialize(identity, storage, now: t0);
      await dispatch(first);
      await first.flush(identity);
      final selected = durable[CostReservationJournal.storageName]!;
      final other = selected == '0' ? '1' : '0';
      durable['${CostReservationJournal.storageName}.$other'] = '{broken';
      final recovering = CostReservationLedger();
      await recovering.initialize(identity, storage, now: t0);
      recovering.replace(
        identity: identity,
        previousGenerationId: 'operation',
        generationId: 'provider-generation',
        amount: 3,
        provider: ApiProviderType.openRouter,
        modelId: 'model',
        now: t0,
      );
      final expiredAt = t0.add(CostReservationJournal.maxHoldAge);
      await recovering.initialize(identity, storage, now: expiredAt);
      expect(recovering.journalReady(identity), isTrue);
      expect(recovering.entries(identity), hasLength(1));
      expect(
        recovering.entries(identity).single.generationId,
        'provider-generation',
      );
      await recovering.flush(identity);
      final reboot = CostReservationLedger();
      await reboot.initialize(identity, storage, now: expiredAt);
      expect(
        reboot.entries(identity).single.generationId,
        'provider-generation',
      );
      expect(reboot.totals(identity, expiredAt).monthly, 3);
    },
  );

  for (final pointerCorrupt in [false, true]) {
    test(
      'mixed corruption expiry interruption retains known debt; pointerCorrupt=$pointerCorrupt',
      () async {
        final t0 = DateTime.utc(2026, 9, 1);
        final first = CostReservationLedger();
        await first.initialize(identity, storage, now: t0);
        await dispatch(first);
        await first.flush(identity);
        final selected = durable[CostReservationJournal.storageName]!;
        final other = selected == '0' ? '1' : '0';
        durable['${CostReservationJournal.storageName}.$other'] = '{broken';
        if (pointerCorrupt) {
          durable[CostReservationJournal.storageName] = 'corrupt';
        }
        final recovering = CostReservationLedger();
        await recovering.initialize(identity, storage, now: t0);
        expect(recovering.journalReady(identity), isFalse);
        expect(recovering.entries(identity).single.operationId, 'operation');
        var slotWrites = 0;
        when(() => storage.write(any(), any())).thenAnswer((call) async {
          final key = call.positionalArguments[0] as String;
          if ((key.endsWith('.0') || key.endsWith('.1')) && ++slotWrites == 2) {
            throw StateError('second recovery snapshot interrupted');
          }
          durable[key] = call.positionalArguments[1] as String;
        });
        final expiredAt = t0.add(CostReservationJournal.maxHoldAge);
        await recovering.initialize(identity, storage, now: expiredAt);
        expect(recovering.journalReady(identity), isFalse);
        expect(recovering.entries(identity).single.operationId, 'operation');
        expect(
          durable['${CostReservationJournal.storageName}.unknown'],
          isNotNull,
        );
        final reboot = CostReservationLedger();
        await reboot.initialize(identity, storage, now: expiredAt);
        expect(reboot.journalReady(identity), isTrue);
        expect(reboot.entries(identity).single.operationId, 'operation');
        expect(reboot.totals(identity, expiredAt).monthly, 2);
        for (final slot in [0, 1]) {
          final rows =
              jsonDecode(
                    durable['${CostReservationJournal.storageName}.$slot']!,
                  )['records']
                  as List;
          expect(rows.single['operationId'], 'operation');
        }
        reboot.reconcile(
          identity: identity,
          generationId: 'operation',
          now: expiredAt,
        );
        await reboot.flush(identity);
        final settled = CostReservationLedger();
        await settled.initialize(identity, storage, now: expiredAt);
        expect(settled.entries(identity), isEmpty);
      },
    );
  }

  for (final damage in ['absent', 'json', 'legacy', 'date', 'read']) {
    test('unknown marker $damage starts now without backdating', () async {
      final t0 = DateTime.utc(2026, 9, 1);
      final later = t0.add(const Duration(days: 30));
      durable['${CostReservationJournal.storageName}.0'] = '{broken';
      await CostReservationJournal(storage, identity).read(now: t0);
      const markerKey = '${CostReservationJournal.storageName}.unknown';
      switch (damage) {
        case 'absent':
          durable.remove(markerKey);
        case 'json':
          durable[markerKey] = '{broken';
        case 'legacy':
          durable[markerKey] = '1';
        case 'date':
          durable[markerKey] = '{"version":1,"firstSeenUnreadableAt":"bad"}';
        case 'read':
          var reads = 0;
          when(() => storage.read(markerKey)).thenAnswer((_) async {
            if (reads++ == 0) throw StateError('marker unavailable');
            return durable[markerKey];
          });
      }
      final journal = CostReservationJournal(storage, identity);
      await expectLater(journal.read(now: later), completes);
      expect(journal.recoveredFromCorruption, isTrue);
      expect(
        jsonDecode(durable[markerKey]!)['firstSeenUnreadableAt'],
        later.toIso8601String(),
      );
      final bound = CostReservationLedger().maxAge;
      await journal.read(
        now: later.add(bound).subtract(const Duration(seconds: 1)),
      );
      expect(journal.recoveredFromCorruption, isTrue);
      await journal.read(now: later.add(bound).add(const Duration(seconds: 1)));
      expect(journal.recoveredFromCorruption, isFalse);
    });
  }

  // Every cleanup write/read acknowledgement must keep admission closed on error.
  for (var failAt = 1; failAt <= 12; failAt++) {
    test('expiry cleanup interruption $failAt retries while blocked', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final t0 = DateTime.utc(2026, 9, 1);
      durable['${CostReservationJournal.storageName}.0'] = '{broken';
      await CostReservationJournal(storage, identity).read(now: t0);
      var step = 0;
      var cleanupStarted = false;
      void checkpoint() {
        if (cleanupStarted && ++step == failAt) {
          throw StateError('cleanup interrupted');
        }
      }

      when(() => storage.write(any(), any())).thenAnswer((call) async {
        cleanupStarted = true;
        checkpoint();
        durable[call.positionalArguments[0] as String] =
            call.positionalArguments[1] as String;
      });
      when(() => storage.read(any())).thenAnswer((call) async {
        checkpoint();
        return durable[call.positionalArguments[0] as String];
      });
      when(() => storage.delete(any())).thenAnswer((call) async {
        checkpoint();
        durable.remove(call.positionalArguments[0] as String);
      });
      final expiredAt = t0.add(CostReservationLedger().maxAge);
      final ledger = CostReservationLedger();
      await expectLater(
        ledger.initialize(identity, storage, now: expiredAt),
        completes,
      );
      expect(ledger.journalReady(identity), isFalse);
      await expectLater(dispatch(ledger), throwsStateError);
      final restarted = CostReservationLedger();
      await expectLater(
        restarted.initialize(identity, storage, now: expiredAt),
        completes,
      );
      expect(restarted.journalReady(identity), isTrue);
      await expectLater(dispatch(restarted), completes);
      await CostReservationJournal(storage, identity).read(now: expiredAt);
      expect(
        lines.where(
          (line) =>
              line.contains('event=analytics.cost_unknown_expiry.observed'),
        ),
        hasLength(greaterThanOrEqualTo(1)),
      );
    });
  }

  for (final deleted in [false, true]) {
    for (final readFails in [false, true]) {
      test('expiry delete throws after removal=$deleted readFails=$readFails '
          'never loses the event', () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final t0 = DateTime.utc(2026, 9, 1);
        durable['${CostReservationJournal.storageName}.0'] = '{broken';
        await CostReservationJournal(storage, identity).read(now: t0);
        var firstDelete = true;
        var failRecoveryRead = false;
        when(() => storage.read(any())).thenAnswer((call) async {
          if (failRecoveryRead) {
            throw StateError('delete recovery read failed');
          }
          return durable[call.positionalArguments[0] as String];
        });
        when(() => storage.delete(any())).thenAnswer((call) async {
          final key = call.positionalArguments[0] as String;
          if (firstDelete) {
            firstDelete = false;
            if (deleted) durable.remove(key);
            failRecoveryRead = readFails;
            throw StateError('delete interrupted');
          }
          durable.remove(key);
        });
        final expiredAt = t0.add(CostReservationJournal.maxHoldAge);
        final ledger = CostReservationLedger();
        await expectLater(
          ledger.initialize(identity, storage, now: expiredAt),
          completes,
        );
        failRecoveryRead = false;
        expect(ledger.journalReady(identity), isFalse);
        await expectLater(dispatch(ledger), throwsStateError);
        expect(
          lines.where(
            (line) =>
                line.contains('event=analytics.cost_unknown_expiry.observed'),
          ),
          hasLength(1),
        );
        final restarted = CostReservationLedger();
        await restarted.initialize(identity, storage, now: expiredAt);
        expect(restarted.entries(identity), isEmpty);
        expect(restarted.journalReady(identity), isTrue);
        await CostReservationJournal(storage, identity).read(now: expiredAt);
        expect(
          lines.where(
            (line) =>
                line.contains('event=analytics.cost_unknown_expiry.observed'),
          ),
          hasLength(deleted ? 1 : 2),
        );
        await expectLater(dispatch(restarted), completes);
      });
    }
  }

  test('no expiry event for a clean journal or an unexpired unknown', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final t0 = DateTime.utc(2026, 9, 1);
    await CostReservationJournal(storage, identity).read(now: t0);
    durable['${CostReservationJournal.storageName}.0'] = '{broken';
    await CostReservationJournal(storage, identity).read(now: t0);
    await CostReservationJournal(storage, identity).read(
      now: t0
          .add(CostReservationJournal.maxHoldAge)
          .subtract(const Duration(seconds: 1)),
    );
    expect(
      lines.where(
        (line) => line.contains('event=analytics.cost_unknown_expiry.observed'),
      ),
      isEmpty,
    );
  });

  test(
    'expiry delete acknowledgement failure preserves in-memory readable holds',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final t0 = DateTime.utc(2026, 9, 1);
      final first = CostReservationLedger();
      await first.initialize(identity, storage, now: t0);
      await dispatch(first);
      await first.flush(identity);
      durable['${CostReservationJournal.storageName}.1'] = '{broken';
      final ledger = CostReservationLedger();
      await ledger.initialize(identity, storage, now: t0);
      expect(ledger.entries(identity), hasLength(1));
      var reads = 0;
      when(
        () => storage.read('${CostReservationJournal.storageName}.unknown'),
      ).thenAnswer((_) async {
        if (++reads == 3) throw StateError('delete acknowledgement lost');
        return durable['${CostReservationJournal.storageName}.unknown'];
      });
      final expiredAt = t0.add(CostReservationLedger().maxAge);
      await ledger.initialize(identity, storage, now: expiredAt);
      expect(ledger.journalReady(identity), isFalse);
      await ledger.initialize(identity, storage, now: expiredAt);
      expect(ledger.journalReady(identity), isTrue);
      expect(ledger.entries(identity).single.operationId, 'operation');
      await ledger.flush(identity);
      expect(
        await CostReservationJournal(storage, identity).read(now: expiredAt),
        hasLength(1),
      );
      expect(
        lines.where(
          (line) =>
              line.contains('event=analytics.cost_unknown_expiry.observed'),
        ),
        hasLength(1),
      );
    },
  );

  test('account storage cannot be used for another identity', () async {
    final ledger = CostReservationLedger();
    final other = LocalDataIdentity.authenticated('other');
    await expectLater(ledger.initialize(other, storage), completes);
    expect(ledger.journalReady(other), isFalse);
  });
}
