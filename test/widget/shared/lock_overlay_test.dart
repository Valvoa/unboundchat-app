// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';

/// Stand-in for the app content behind the lock: something with State that a
/// remount would visibly destroy, and an in-flight async result that lands
/// after the lock engages — the shape of a file picker returning into the
/// composer (chatapp-y9u1).
class _PendingWork extends StatefulWidget {
  const _PendingWork({required this.result});

  final Future<String> result;

  @override
  State<_PendingWork> createState() => _PendingWorkState();
}

class _PendingWorkState extends State<_PendingWork> {
  static int mountCount = 0;
  String? delivered;

  @override
  void initState() {
    super.initState();
    mountCount++;
    unawaited(_awaitResult());
  }

  Future<void> _awaitResult() async {
    final value = await widget.result;
    // The guard every picker call site has. It is the reason a remount loses
    // the file: on an unmounted widget this returns and the result is gone.
    if (!mounted) return;
    setState(() => delivered = value);
  }

  @override
  Widget build(BuildContext context) => Text(delivered ?? 'waiting');
}

/// Lock stand-in. Counts its own mounts so the test can prove the lock surface
/// really is absent while the app is open — LockScreen fires a biometric
/// prompt from initState, so building it unlocked would prompt on every frame.
class _Lock extends StatefulWidget {
  const _Lock();

  @override
  State<_Lock> createState() => _LockState();
}

class _LockState extends State<_Lock> {
  static int mountCount = 0;

  @override
  void initState() {
    super.initState();
    mountCount++;
  }

  @override
  Widget build(BuildContext context) {
    return const ColoredBox(
      color: Color(0xFF000000),
      child: Center(child: Text('Enter PIN')),
    );
  }
}

void main() {
  setUp(() {
    _PendingWorkState.mountCount = 0;
    _LockState.mountCount = 0;
  });

  Widget shell({required bool locked, required Future<String> result}) {
    return MaterialApp(
      home: LockOverlay(
        locked: locked,
        lock: (_) => const _Lock(),
        child: _PendingWork(result: result),
      ),
    );
  }

  testWidgets('a locked app keeps its content mounted and its result', (
    tester,
  ) async {
    final picker = Completer<String>();

    await tester.pumpWidget(shell(locked: false, result: picker.future));
    expect(_PendingWorkState.mountCount, 1);
    expect(
      _LockState.mountCount,
      0,
      reason: 'the lock surface must not be built while the app is open',
    );

    // Backgrounding to the picker engages the lock.
    await tester.pumpWidget(shell(locked: true, result: picker.future));
    expect(find.text('Enter PIN'), findsOneWidget);
    expect(
      _PendingWorkState.mountCount,
      1,
      reason: 'locking must not remount the app content',
    );

    // The picker returns while the lock screen is up. Before the fix this
    // landed on an unmounted composer and the file was silently dropped.
    picker.complete('photo.png');
    await tester.pump();

    // Unlock: the attachment the user picked is waiting for them.
    await tester.pumpWidget(shell(locked: false, result: picker.future));
    expect(find.text('photo.png'), findsOneWidget);
    expect(_PendingWorkState.mountCount, 1);
    expect(_LockState.mountCount, 1);
  });

  testWidgets('covered content takes no taps and holds no focus', (
    tester,
  ) async {
    var tapped = false;
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);

    Widget lockedShell({required bool locked}) {
      return MaterialApp(
        home: Scaffold(
          body: LockOverlay(
            locked: locked,
            lock: (_) => const _Lock(),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GestureDetector(
                  onTap: () => tapped = true,
                  child: const SizedBox(
                    width: 100,
                    height: 100,
                    child: Text('behind'),
                  ),
                ),
                SizedBox(width: 200, child: TextField(focusNode: focusNode)),
              ],
            ),
          ),
        ),
      );
    }

    await tester.pumpWidget(lockedShell(locked: true));

    await tester.tap(find.text('behind'), warnIfMissed: false);
    await tester.pump();
    expect(tapped, isFalse, reason: 'the covered app must not take input');

    focusNode.requestFocus();
    await tester.pump();
    expect(
      focusNode.hasFocus,
      isFalse,
      reason: 'keystrokes meant for the PIN pad must not reach the composer',
    );

    // Unlocking hands input back, so the guards are not one-way.
    await tester.pumpWidget(lockedShell(locked: false));
    await tester.tap(find.text('behind'));
    await tester.pump();
    expect(tapped, isTrue);

    focusNode.requestFocus();
    await tester.pump();
    expect(focusNode.hasFocus, isTrue);
  });

  testWidgets('covered content is hidden from assistive technology', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final picker = Completer<String>();

    await tester.pumpWidget(shell(locked: true, result: picker.future));

    expect(find.bySemanticsLabel('waiting'), findsNothing);
    expect(find.bySemanticsLabel('Enter PIN'), findsOneWidget);

    await tester.pumpWidget(shell(locked: false, result: picker.future));
    expect(find.bySemanticsLabel('waiting'), findsOneWidget);

    handle.dispose();
  });
}
