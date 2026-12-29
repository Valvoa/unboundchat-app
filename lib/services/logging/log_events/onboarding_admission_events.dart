// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const uiOnboardingAdmissionRetryStarted = LogEvent(
  LogSubsystem.ui,
  'onboarding_admission_retry',
  LogOutcome.started,
  category: LogCategory.ui,
);

const uiOnboardingAdmissionRetryOk = LogEvent(
  LogSubsystem.ui,
  'onboarding_admission_retry',
  LogOutcome.ok,
  category: LogCategory.ui,
);

const uiOnboardingAdmissionRetryFailed = LogEvent(
  LogSubsystem.ui,
  'onboarding_admission_retry',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const onboardingAdmissionEvents = <LogEvent>[
  uiOnboardingAdmissionRetryStarted,
  uiOnboardingAdmissionRetryOk,
  uiOnboardingAdmissionRetryFailed,
];
