# SPDX-License-Identifier: MIT
cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "owned_code_webview.cpp"
  "recovery_clipboard.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# The release workflow uploads PDBs to Sentry and refuses to ship without them
# (scripts/build_windows.ps1, pinned by release_workflow_contract_test.dart).
# MSVC emits no linker PDB for Release by default, so crash reports would
# symbolicate to nothing. /DEBUG:FULL with /OPT:REF /OPT:ICF changes only the
# PDB emission, not the optimized code.
target_compile_options(${BINARY_NAME} PRIVATE "$<$<NOT:$<CONFIG:Debug>>:/Zi>")
target_link_options(${BINARY_NAME} PRIVATE
  "$<$<NOT:$<CONFIG:Debug>>:/DEBUG:FULL>"
  "$<$<NOT:$<CONFIG:Debug>>:/OPT:REF>"
  "$<$<NOT:$<CONFIG:Debug>>:/OPT:ICF>"
)

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# Private code owner reuses exactly the installed plugin's locked native SDKs.
# Downloads/install/resolution are owned by that existing plugin target; this
# module adds no NuGet command or dependency version.
set(OWNED_WEBVIEW2_TARGET "${CMAKE_BINARY_DIR}/packages/Microsoft.Web.WebView2/build/native/Microsoft.Web.WebView2.targets")
set(OWNED_WIL_TARGET "${CMAKE_BINARY_DIR}/packages/Microsoft.Windows.ImplementationLibrary/build/native/Microsoft.Windows.ImplementationLibrary.targets")
set(OWNED_JSON_TARGET "${CMAKE_BINARY_DIR}/packages/nlohmann.json/build/native/nlohmann.json.targets")
target_link_libraries(${BINARY_NAME} PRIVATE ${OWNED_JSON_TARGET} advapi32 shell32 ole32)
target_compile_definitions(${BINARY_NAME} PRIVATE JSON_NOEXCEPTION)

add_executable(owned_code_webview_host "owned_code_webview_host.cpp")
apply_standard_settings(owned_code_webview_host)
set_target_properties(owned_code_webview_host PROPERTIES VS_GLOBAL_WebView2LoaderPreference "Static")
target_compile_definitions(owned_code_webview_host PRIVATE NOMINMAX JSON_NOEXCEPTION)
target_link_libraries(owned_code_webview_host PRIVATE
  ${OWNED_WEBVIEW2_TARGET} ${OWNED_WIL_TARGET} ${OWNED_JSON_TARGET}
  ole32 shlwapi user32)
add_dependencies(${BINARY_NAME} owned_code_webview_host)
# Dependency utilities resolve during generation after generated plugins are
# added. CMake3.14 supports this without DEFER or a minimum-version change.
# Reusing the locked plugin downloader prevents a second resolver/install path.
add_dependencies(owned_code_webview_host flutter_inappwebview_windows_DEPENDENCIES_DOWNLOAD)
add_dependencies(${BINARY_NAME} flutter_inappwebview_windows_DEPENDENCIES_DOWNLOAD)
# Resolve the bundle target directly; install prefixes do not evaluate it.
install(TARGETS owned_code_webview_host
  RUNTIME DESTINATION "$<TARGET_FILE_DIR:${BINARY_NAME}>" COMPONENT Runtime)

option(UNBOUND_OWNED_WEBVIEW_NATIVE_TESTS "Build actual private WebView2 lifecycle fixtures" OFF)
if(UNBOUND_OWNED_WEBVIEW_NATIVE_TESTS)
  add_executable(owned_code_webview_test "test/owned_code_webview_test.cpp")
  apply_standard_settings(owned_code_webview_test)
  target_compile_definitions(owned_code_webview_test PRIVATE NOMINMAX)
  target_link_libraries(owned_code_webview_test PRIVATE flutter flutter_wrapper_app ${OWNED_JSON_TARGET} advapi32 shell32 ole32)
  target_compile_definitions(owned_code_webview_test PRIVATE JSON_NOEXCEPTION)
  add_dependencies(owned_code_webview_test owned_code_webview_host)
endif()

# Actual User32 clipboard transaction fixtures, isolated own desktop only.
option(UNBOUND_RECOVERY_CLIPBOARD_NATIVE_TESTS "Build native recovery clipboard fixtures" OFF)
if(UNBOUND_RECOVERY_CLIPBOARD_NATIVE_TESTS)
  add_executable(recovery_clipboard_test
    "test/recovery_clipboard_test.cpp" "recovery_clipboard.cpp")
  apply_standard_settings(recovery_clipboard_test)
  target_compile_definitions(recovery_clipboard_test PRIVATE NOMINMAX)
  target_link_libraries(recovery_clipboard_test PRIVATE
    flutter flutter_wrapper_app user32 ole32)
endif()
