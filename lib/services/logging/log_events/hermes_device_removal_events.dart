// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// "Remove from this device" for a Simple agent, and the mark coming back off
/// when the agent connects again. Enums and counts only.
const uiHermesDeviceRemovalObserved = LogEvent(
  LogSubsystem.ui,
  'hermes_device_removal',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiHermesDeviceRemovalFailed = LogEvent(
  LogSubsystem.ui,
  'hermes_device_removal',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const hermesDeviceRemovalEvents = <LogEvent>[
  uiHermesDeviceRemovalObserved,
  uiHermesDeviceRemovalFailed,
];
