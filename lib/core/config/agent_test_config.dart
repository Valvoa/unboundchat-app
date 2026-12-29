// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Configuration for the agent-driven E2E test harness.
///
/// Activated by building/running with `--dart-define=AGENT_TEST=true`.
/// Two layers of gating: the build-time flag AND `kDebugMode`. A release
/// binary built without `AGENT_TEST=true` cannot host the control server
/// even if someone tampers with the flag at runtime.
///
/// See `docs/agent-testing.md` for operator guidance.
class AgentTestConfig {
  AgentTestConfig._();

  /// True if compiled with `--dart-define=AGENT_TEST=true`.
  ///
  /// Callers should normally use [isActive], not this raw flag.
  static const bool isAgentTestBuild = bool.fromEnvironment(
    'AGENT_TEST',
    defaultValue: false,
  );

  /// True only when the agent test harness should be running.
  ///
  /// Requires both the dart-define and a debug build. Release binaries
  /// always return false here regardless of how `AGENT_TEST` was set.
  static bool get isActive => kDebugMode && isAgentTestBuild;

  /// Loopback port the [DebugControlServer] binds to.
  static const int controlPort = int.fromEnvironment(
    'AGENT_TEST_PORT',
    defaultValue: 8765,
  );

  /// Default per-session token cap (~$1.50 ceiling on the v3 paid model
  /// rotation).
  ///
  /// Hard-fails further `app.tap` / `app.type` calls once exceeded so the
  /// driving agent must wind the session down rather than keep burning.
  static const int defaultTokenCap = 500000;

  /// Token cap for a single v3 deep scenario (chat-depth, settings-deep,
  /// folders-deep, sync-lifecycle, adversarial, agentic-tools, sync-stress,
  /// backup-restore, pricing-usage, interruption-stress). Bumped from
  /// 50k to 75k to accommodate the per-scenario EXPLORE tail (~15k).
  static const int defaultSingleScenarioTokenCap = 75000;

  /// Token cap for `/testAgent --scenario all` (the full v3 sweep across
  /// the 10 scripted scenarios). Excludes `freeform-explorer`, which the
  /// user opts into separately.
  static const int defaultFullSweepTokenCap = 500000;

  /// Per-scenario EXPLORE phase budget. After the scripted CORE steps
  /// finish, the driving agent has this many tokens to improvise within
  /// the scenario's feature area before CLEANUP. If CORE already burned
  /// past the per-scenario cap, EXPLORE is skipped.
  static const int defaultExploreBudgetTokens = 15000;

  /// Token cap for the `freeform-explorer` scenario where the agent
  /// picks any feature(s) to probe. Larger than a normal scenario
  /// because the agent has full discretion over depth.
  static const int defaultFreeformExplorerTokenCap = 30000;

  /// In-memory ring-buffer size for `app.readLogSlice`. The buffer keeps the
  /// last N redacted `app.log` lines so the agent can correlate log output
  /// with the step that produced it without re-reading the on-disk file.
  static const int logRingBufferLines = 10000;

  /// Environment variable read by the Windows runner to bypass the
  /// single-instance check, allowing multiple instances during testing.
  static const String singleInstanceBypassEnvVar = 'UNBOUNDCHAT_AGENT_TEST';

  /// Navigator key wired into the agent_test [MaterialApp] so the debug
  /// control server can push named routes programmatically.
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>(debugLabel: 'AgentTestNavigator');

  /// Key attached to a [RepaintBoundary] wrapping the agent_test app so
  /// the debug control server can grab full-window screenshots.
  static final GlobalKey repaintBoundaryKey = GlobalKey(
    debugLabel: 'AgentTestRepaintBoundary',
  );
}
