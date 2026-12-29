// SPDX-License-Identifier: MIT
#include "appimage_environment.h"
#include "my_application.h"

int main(int argc, char** argv) {
  // First, before GTK, GLib, Flutter, Sentry or any thread starts.
  restore_appimage_host_environment();
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
