// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../services/agent/browser/agent_browser_profile_gate.dart';

/// The local desktop renderer shares Android's native WebView cookie storage.
final desktopProfileAdmissionProvider = Provider<Future<void> Function()>((
  ref,
) {
  return ref.read(agentBrowserProfileGateProvider).requireReady;
});
