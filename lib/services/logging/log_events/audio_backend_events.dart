// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// Audio is off for this session: GStreamer cannot build `playbin`, or the
/// probe could not answer. Logged once per session with a `reason` token.
const uiAudioBackendUnavailable = LogEvent(
  LogSubsystem.ui,
  'audio_backend',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const audioBackendEvents = <LogEvent>[uiAudioBackendUnavailable];
