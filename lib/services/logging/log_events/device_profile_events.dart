// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const apiDeviceProfilesStarted = LogEvent(
  LogSubsystem.api,
  'device_profiles',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiDeviceProfilesOk = LogEvent(
  LogSubsystem.api,
  'device_profiles',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiDeviceProfilesDegraded = LogEvent(
  LogSubsystem.api,
  'device_profiles',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const apiDeviceProfilesTimedOut = LogEvent(
  LogSubsystem.api,
  'device_profiles',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const apiDeviceProfilesObserved = LogEvent(
  LogSubsystem.api,
  'device_profiles',
  LogOutcome.observed,
  category: LogCategory.api,
);
const deviceProfileEvents = <LogEvent>[
  apiDeviceProfilesStarted,
  apiDeviceProfilesOk,
  apiDeviceProfilesDegraded,
  apiDeviceProfilesTimedOut,
  apiDeviceProfilesObserved,
];
