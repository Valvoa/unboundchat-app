// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/owned_code_rpc_owner.dart';

void main() {
  test(
    'original owner crosses actual awaited work without leaking its Zone',
    () async {
      final gate = Completer<void>();
      final events = <(int, bool)>[];
      final owner = OwnedCodeRpcOwner(
        id: 1,
        isLive: () => true,
        onPermissionWait: (sequence, waiting) =>
            events.add((sequence, waiting)),
      );
      final work = owner.run(() async {
        expect(OwnedCodeRpcOwner.current, same(owner));
        await gate.future;
        expect(OwnedCodeRpcOwner.current, same(owner));
        owner.permissionWait(true);
        owner.permissionWait(true);
        owner.permissionWait(false);
        return 42;
      });
      expect(OwnedCodeRpcOwner.current, isNull);
      gate.complete();
      expect(await work, 42);
      expect(events, [(1, true), (2, false)]);
      await expectLater(owner.run(() async => 43), throwsStateError);
    },
  );

  test(
    'withdrawal revokes before observer and closed admission still balances false',
    () {
      var live = true;
      late OwnedCodeRpcOwner owner;
      final states = <bool>[];
      owner = OwnedCodeRpcOwner(
        id: 2,
        isLive: () => live,
        onPermissionWait: (_, waiting) {
          states.add(owner.waiting);
          expect(owner.waiting, waiting);
        },
      );
      owner.permissionWait(true);
      live = false;
      owner.permissionWait(false);
      expect(states, [true, false]);
      expect(() => owner.permissionWait(true), throwsStateError);
      owner.retire();
      expect(() => owner.permissionWait(true), throwsStateError);
    },
  );

  test(
    'retirement does not pretend the original admitted effect has joined',
    () async {
      final held = Completer<void>();
      final owner = OwnedCodeRpcOwner(
        id: 3,
        isLive: () => true,
        onPermissionWait: (_, _) {},
      );
      var joined = false;
      final effect = owner.run(() async {
        await held.future;
        joined = true;
      });
      owner.permissionWait(true);
      owner.retire();
      expect(owner.waiting, false);
      expect(joined, false);
      held.complete();
      await effect;
      expect(joined, true);
    },
  );

  test(
    'observer failure preserves synchronous withdrawal and propagates failure',
    () {
      var fail = false;
      final owner = OwnedCodeRpcOwner(
        id: 4,
        isLive: () => true,
        onPermissionWait: (_, _) {
          if (fail) throw StateError('fixture observer');
        },
      );
      owner.permissionWait(true);
      fail = true;
      expect(() => owner.permissionWait(false), throwsStateError);
      expect(owner.waiting, false);
    },
  );
}
