// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

import '../config/agent_test_config.dart';

final GlobalKey<NavigatorState> _rootNavigatorKey = GlobalKey<NavigatorState>();

/// Root navigator key for the app router.
///
/// The agent test harness supplies its own key so the debug-control server
/// can drive navigation (P108b invariant: notification tap-routing and
/// `AgentTestConfig.navigatorKey` must resolve to the live navigator).
/// `AgentTestConfig.isActive` is fixed before `runApp`, so this selection is
/// stable for the process lifetime.
GlobalKey<NavigatorState> get appNavigatorKey =>
    AgentTestConfig.isActive ? AgentTestConfig.navigatorKey : _rootNavigatorKey;
