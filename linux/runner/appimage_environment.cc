// SPDX-License-Identifier: MIT
#include "appimage_environment.h"

#include <stdlib.h>
#include <string.h>

namespace {

constexpr char kMarker[] = "UNBOUNDCHAT_APPIMAGE_ENV";
constexpr char kHostLibraryPath[] = "UNBOUNDCHAT_HOST_LD_LIBRARY_PATH";
constexpr char kLibraryPath[] = "LD_LIBRARY_PATH";

}  // namespace

void restore_appimage_host_environment() {
  const char* marker = getenv(kMarker);
  if (marker == nullptr || strcmp(marker, "1") != 0) {
    return;
  }
  // AppRun keeps an unset caller value apart from an empty one.
  const char* host = getenv(kHostLibraryPath);
  if (host == nullptr || setenv(kLibraryPath, host, 1) != 0) {
    // Never leave the bundle path to children, even if setenv() failed.
    unsetenv(kLibraryPath);
  }
  unsetenv(kHostLibraryPath);
  unsetenv(kMarker);
}
