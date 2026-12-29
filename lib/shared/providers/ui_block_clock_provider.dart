// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// One clock for live blocks; tests override time without changing other chat UI.
final uiBlockClockProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

/// Rebuilds only its block, on wall-clock minutes and on returning to the app.
class UiBlockMinuteClock extends ConsumerStatefulWidget {
  const UiBlockMinuteClock({super.key, required this.builder});
  final Widget Function(BuildContext context, DateTime now) builder;

  @override
  ConsumerState<UiBlockMinuteClock> createState() => _UiBlockMinuteClockState();
}

class _UiBlockMinuteClockState extends ConsumerState<UiBlockMinuteClock>
    with WidgetsBindingObserver {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  void _schedule(DateTime now) {
    _timer?.cancel();
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
    final elapsed = Duration(
      seconds: now.second,
      milliseconds: now.millisecond,
      microseconds: now.microsecond,
    );
    _timer = Timer(const Duration(minutes: 1) - elapsed, () {
      if (mounted) setState(() {});
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _timer?.cancel();
    if (state == AppLifecycleState.resumed && mounted) setState(() {});
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = ref.watch(uiBlockClockProvider)().toLocal();
    _schedule(now);
    return widget.builder(context, now);
  }
}
