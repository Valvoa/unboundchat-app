// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../services/agent/browser/agent_browser_session_service.dart';
import '../../domain/agent_browser_live_state.dart';

/// Live browser state for one agent run. Returns null after its last view closes.
///
/// Auto-disposed: watching a session starts a periodic preview capture, which
/// must stop as soon as the last tile or panel for the run unmounts.
final agentBrowserLiveStateProvider = StreamProvider.autoDispose
    .family<AgentBrowserLiveState?, int>((ref, runId) {
      final service = ref.watch(agentBrowserSessionServiceProvider);
      return service.watchRunLive(runId);
    });
