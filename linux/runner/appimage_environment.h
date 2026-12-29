// SPDX-License-Identifier: MIT
#ifndef RUNNER_APPIMAGE_ENVIRONMENT_H_
#define RUNNER_APPIMAGE_ENVIRONMENT_H_

// Gives every child process the caller's library path back in the AppImage.
//
// AppRun (tool/linux_packaging/package.py) puts the bundled libraries first in
// LD_LIBRARY_PATH, saves the caller's value in UNBOUNDCHAT_HOST_LD_LIBRARY_PATH
// and sets UNBOUNDCHAT_APPIMAGE_ENV=1. The dynamic loader read the bundle path
// at process start, so later dlopen() calls still find bundled modules, while
// the browser, xdg-open and other children get the host's own libraries.
// Without the exact marker this does nothing (.deb, .rpm, flutter run).
//
// Call it as the first statement of main(): setenv() is not thread-safe, and
// GTK, GLib, Flutter and Sentry must only ever see the restored environment.
void restore_appimage_host_environment();

#endif  // RUNNER_APPIMAGE_ENVIRONMENT_H_
