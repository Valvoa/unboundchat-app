// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

import 'hermes_relay_session.dart';

/// Mirrors app lifecycle changes into the current relay session.
AppLifecycleListener listenToHermesRelaySessionLifecycle({
  required HermesRelaySession? Function() currentSession,
  required VoidCallback onResumed,
}) => AppLifecycleListener(
  onStateChange: (state) {
    currentSession()?.setLiveSuspended(
      hermesLiveSuspendedFor(state),
      lifecycleState: state.name,
    );
    if (state == AppLifecycleState.resumed) onResumed();
  },
);

/// Whether the relay session should park live reconnects in [state].
///
/// Android cuts a paused app's network within seconds, so live reconnects
/// remain parked while paused. Resume sync and push wakes own background
/// catch-up.
bool hermesLiveSuspendedFor(AppLifecycleState? state) =>
    state == AppLifecycleState.paused || state == AppLifecycleState.detached;
