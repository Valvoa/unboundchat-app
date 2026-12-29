// SPDX-License-Identifier: MIT
#ifndef UNBOUNDCHAT_DESKTOP_INTEGRATION_H_
#define UNBOUNDCHAT_DESKTOP_INTEGRATION_H_

#include <flutter_linux/flutter_linux.h>

// Connect the app's tray lifecycle to the desktop's actual tray host, and
// answer `audioBackendAvailable`: whether GStreamer can build `playbin` here.
void register_desktop_integration(FlView* view);

#endif
