// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';

void main() {
  test('fresh envelope lookup scales independently of packed history', () {
    int measure(int history) {
      final seed = ReplayState(epoch: 1);
      for (var i = 1; i <= history; i++) {
        seed.accept(1, i, _id(i), 'ab' * 32);
      }
      final state = ReplayState.fromJson(seed.toJson());
      // Warm validation/index construction outside the lookup measurement.
      state.accept(1, history + 1, _id(history + 1), 'cd' * 32);
      final watch = Stopwatch()..start();
      for (var i = history + 2; i <= history + 4001; i++) {
        state.accept(1, i, _id(i), 'cd' * 32);
      }
      watch.stop();
      expect(state.toJson(compact: false)['ids'], hasLength(history + 4001));
      return watch.elapsedMicroseconds;
    }

    measure(1000);
    final small = measure(4000);
    final large = measure(64000);
    debugPrint('REPLAY_LOOKUP smallUs=$small largeUs=$large');
    // A 16x larger immutable history must not make lookup linear in history.
    // The allowance absorbs timer noise and the bounded incoming ID map.
    expect(large, lessThan(small * 4 + 10000));
  });

  test(
    'retained receipt history does not require hex recoding per envelope',
    () {
      var state = ReplayState(epoch: 1);
      for (var i = 1; i <= 5312; i++) {
        state.accept(1, i, _id(i), 'ab' * 32);
      }
      var saved = state.toJson();
      final watch = Stopwatch()..start();
      for (var i = 5313; i <= 5522; i++) {
        state = ReplayState.fromJson(saved, previous: state);
        state.accept(1, i, _id(i), 'cd' * 32);
        saved = state.toJson();
      }
      debugPrint(
        'REPLAY receipts=5312 envelopes=210 '
        'elapsedMs=${watch.elapsedMilliseconds}',
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(base64Decode(saved['idsPacked'] as String), hasLength(5522 * 64));
      expect(
        () => state.rotated(2).accept(2, 1, _id(1), 'ab' * 32),
        throwsFormatException,
      );
      expect(state.accept(1, 5522, _id(5522), 'cd' * 32), 'duplicate');
      expect(
        () => state.accept(1, 5522, _id(5522), 'ef' * 32),
        throwsFormatException,
      );
    },
  );

  test(
    'packed and legacy receipts survive rotation and independent updates',
    () {
      final original = ReplayState(epoch: 1);
      original.accept(1, 1, _id(1), 'ab' * 32);
      final encoded = original.toJson();
      final restored = ReplayState.fromJson(encoded);
      final rotated = restored.rotated(2);
      rotated.accept(2, 1, _id(2), 'cd' * 32);
      rotated.toJson();
      expect(restored.toJson(), encoded);
      expect(rotated.toJson(compact: false)['ids'], hasLength(2));
      expect(
        ReplayState.fromJson(rotated.toJson()).toJson(compact: false),
        rotated.toJson(compact: false),
      );
      final mixed = ReplayState.fromJson({
        ...encoded,
        'ids': [
          {'id': _id(1), 'epoch': 1, 'seq': 1, 'hash': 'ef' * 32},
        ],
      });
      expect(mixed.toJson(compact: false), original.toJson(compact: false));
    },
  );

  test('cached indexes require the exact saved snapshot', () {
    final original = ReplayState(epoch: 1);
    original.accept(1, 1, _id(1), 'ab' * 32);
    final saved = original.toJson();
    expect(ReplayState.fromJson(saved, previous: original), same(original));
    original.accept(1, 2, _id(2), 'cd' * 32);
    // The saved prefix cannot inherit a receipt from an uncommitted update.
    final restored = ReplayState.fromJson(saved, previous: original);
    expect(restored, isNot(same(original)));
    expect(restored.accept(1, 2, _id(2), 'ef' * 32), 'new');
    restored.toJson();
    expect(
      () => original.rotated(2).accept(2, 1, _id(1), 'ab' * 32),
      throwsFormatException,
    );
    final different = {...saved, 'lastHash': 'ef' * 32};
    expect(
      ReplayState.fromJson(different, previous: restored),
      isNot(same(restored)),
    );
  });

  test('malformed packed counters fail closed', () {
    final bytes = Uint8List(64);
    expect(
      () => ReplayState.fromJson({
        'epoch': 1,
        'through': 1,
        'lastId': _id(1),
        'lastHash': 'ab' * 32,
        'idsPacked': base64Encode(bytes),
      }),
      throwsFormatException,
    );
  });
}

String _id(int n) => n.toRadixString(16).padLeft(32, '0');
