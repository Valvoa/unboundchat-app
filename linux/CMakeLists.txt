# SPDX-License-Identifier: MIT
# Project-level configuration.
cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# Establish the relocatable bundle before configuring plugins.
include(cmake/bundle_prefix.cmake)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "unboundchat")
# The unique GTK application identifier for this application. See:
# https://wiki.gnome.org/HowDoI/ChooseApplicationID
set(APPLICATION_ID "com.marko.unboundchat")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(SET CMP0063 NEW)

# Load bundled libraries from the lib/ directory relative to the binary.
set(CMAKE_INSTALL_RPATH "$ORIGIN/lib")

# Root filesystem for cross-building.
if(FLUTTER_TARGET_PLATFORM_SYSROOT)
  set(CMAKE_SYSROOT ${FLUTTER_TARGET_PLATFORM_SYSROOT})
  set(CMAKE_FIND_ROOT_PATH ${CMAKE_SYSROOT})
  set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
  set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
  set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
  set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
endif()

# Define build configuration options.
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE "Debug" CACHE
    STRING "Flutter build mode" FORCE)
  set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
    "Debug" "Profile" "Release")
endif()

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_14)
  target_compile_options(${TARGET} PRIVATE -Wall -Werror)
  target_compile_options(${TARGET} PRIVATE "$<$<NOT:$<CONFIG:Debug>>:-O3>")
  target_compile_definitions(${TARGET} PRIVATE "$<$<NOT:$<CONFIG:Debug>>:NDEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# System-level dependencies.
find_package(PkgConfig REQUIRED)
pkg_check_modules(GTK REQUIRED IMPORTED_TARGET gtk+-3.0)

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# Only the install-generated bundle's copy of the executable will launch
# correctly, since the resources must in the right relative locations. To avoid
# people trying to run the unbundled copy, put it in a subdirectory instead of
# the default top-level location.
set_target_properties(${BINARY_NAME}
  PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/intermediates_do_not_run"
)


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
# Fedora verifies the complete Sentry Native checkout before invoking Flutter.
if(DEFINED ENV{UNBOUND_SENTRY_NATIVE_SOURCE})
  set(FETCHCONTENT_SOURCE_DIR_SENTRY-NATIVE "$ENV{UNBOUND_SENTRY_NATIVE_SOURCE}"
      CACHE PATH "Verified Fedora Sentry Native source" FORCE)
endif()
include(flutter/generated_plugins.cmake)

if(TARGET tray_manager_plugin)
  # Ayatana 0.6 deprecates app_indicator_new. Remove this exception in chatapp-1fex4.
  target_compile_options(tray_manager_plugin PRIVATE -Wno-error=deprecated-declarations)
endif()

# Local scheduling adapter for the installed 3.0.1 backend; no pubspec override
# or pub-cache mutation. Reuse its reviewed libsecret/JSON implementation and
# target linkage. The local backend also owns safe error-code lifetimes.
file(STRINGS
  "${CMAKE_CURRENT_SOURCE_DIR}/flutter/ephemeral/.plugin_symlinks/flutter_secure_storage_linux/pubspec.yaml"
  SECURE_STORAGE_PLUGIN_VERSION REGEX "^version:")
if(NOT SECURE_STORAGE_PLUGIN_VERSION STREQUAL "version: 3.0.1")
  message(FATAL_ERROR "Review the Linux secure-storage adapter for the new plugin version")
endif()
set_property(TARGET flutter_secure_storage_linux_plugin PROPERTY SOURCES
  "${CMAKE_CURRENT_SOURCE_DIR}/secure_storage/flutter_secure_storage_linux_plugin.cc")
target_include_directories(flutter_secure_storage_linux_plugin PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}/flutter/ephemeral/.plugin_symlinks/flutter_secure_storage_linux/linux/include")



# === Installation ===
# "Installing" produces the relocatable bundle selected before plugin setup.
# Start with a clean build bundle directory every time.
install(CODE "
  file(REMOVE_RECURSE \"${BUILD_BUNDLE_DIR}/\")
  " COMPONENT Runtime)

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}/lib")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

foreach(bundled_library ${PLUGIN_BUNDLED_LIBRARIES})
  # Sentry bundles an executable alongside its libraries. Installing it as
  # FILES strips its execute bit and prevents crash reporting from starting.
  if(bundled_library STREQUAL "$<TARGET_FILE:crashpad_handler>"
      OR bundled_library MATCHES "/crashpad_handler$")
    install(PROGRAMS "${bundled_library}"
      DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
      COMPONENT Runtime)
  else()
    install(FILES "${bundled_library}"
      DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
      COMPONENT Runtime)
  endif()
endforeach(bundled_library)

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/linux/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
if(NOT CMAKE_BUILD_TYPE MATCHES "Debug")
  install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# The browser is prepared separately with tool/linux/prepare_browser.py.
# Release builds must carry their own pinned runtime; never silently depend on
# a user's browser, Node installation, or disabled Chromium sandbox.
set(BROWSER_BUNDLE "$ENV{UNBOUND_BROWSER_BUNDLE}")
if(BROWSER_BUNDLE)
  foreach(required_file
      driver.mjs
      download_streams.mjs
      tabs.mjs
      native_actions.mjs
      upload_transport.mjs
      launch.sh
      chromium.sh
      runtime-lock.json
      sandbox.mjs
      runtime/bin/node
      chromium/chrome-headless-shell-linux64/chrome-headless-shell
      runtime-versions.json)
    if(NOT EXISTS "${BROWSER_BUNDLE}/${required_file}")
      message(FATAL_ERROR "Prepared Linux browser bundle is incomplete: ${required_file}")
    endif()
  endforeach()
  find_package(Python3 REQUIRED COMPONENTS Interpreter)
  execute_process(
    COMMAND "${Python3_EXECUTABLE}"
      "${CMAKE_CURRENT_SOURCE_DIR}/../tool/linux/verify_browser_runtime.py"
      --bundle "${BROWSER_BUNDLE}"
    RESULT_VARIABLE BROWSER_RUNTIME_VERDICT)
  if(NOT BROWSER_RUNTIME_VERDICT EQUAL 0)
    message(FATAL_ERROR "Browser runtime differs from reviewed source/payload/notices lock")
  endif()
  install(DIRECTORY "${BROWSER_BUNDLE}/"
    DESTINATION "${INSTALL_BUNDLE_DATA_DIR}/browser"
    USE_SOURCE_PERMISSIONS COMPONENT Runtime)
elseif(NOT CMAKE_BUILD_TYPE MATCHES "Debug")
  message(FATAL_ERROR
    "Set UNBOUND_BROWSER_BUNDLE to the output of tool/linux/prepare_browser.py")
endif()
