// SPDX-License-Identifier: MIT
#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <cstdint>
#include <cstdio>
#include <cwctype>
#include <regex>

#include "flutter_window.h"
#include "utils.h"
#include "app_links/app_links_plugin_c_api.h"

namespace {
// Diagnostics contain categorical codes only; never executable paths or links.
void AdmissionEvent(const char* code) {
  std::fprintf(stderr, "windows.instance.%s\n", code);
}

class InstanceAdmission {
 public:
  InstanceAdmission() = default;
  InstanceAdmission(const InstanceAdmission&) = delete;
  InstanceAdmission& operator=(const InstanceAdmission&) = delete;
  ~InstanceAdmission() {
    if (owned_ && !::ReleaseMutex(mutex_)) AdmissionEvent("release_failed");
    if (mutex_ && !::CloseHandle(mutex_)) AdmissionEvent("close_failed");
  }
  bool Open() {
    wchar_t executable[32768]{};
    const DWORD length = ::GetModuleFileNameW(nullptr, executable, 32768);
    if (!length || length >= 32768) return false;
    // A stable case-insensitive executable identity separates installations.
    uint64_t hash = 14695981039346656037ULL;
    for (DWORD i = 0; i < length; ++i) {
      hash ^= static_cast<uint64_t>(std::towlower(executable[i]));
      hash *= 1099511628211ULL;
    }
    name_ = L"Local\\UnboundChat.Instance." + std::to_wstring(hash);
    mutex_ = ::CreateMutexW(nullptr, FALSE, name_.c_str());
    return mutex_ != nullptr;
  }
  DWORD TryOwn() {
    const DWORD result = ::WaitForSingleObject(mutex_, 0);
    owned_ = result == WAIT_OBJECT_0 || result == WAIT_ABANDONED;
    return result;
  }
  const std::wstring& name() const { return name_; }
 private:
  HANDLE mutex_ = nullptr;
  bool owned_ = false;
  std::wstring name_;
};
}  // namespace

// Send deep link to existing app instance if one exists.
// Handles three cases:
// 1. Window is visible and normal → bring to foreground
// 2. Window is minimized (taskbar) → restore and foreground
// 3. Window is hidden (minimized to tray) → show and foreground
bool SendAppLinkToInstance(const std::wstring& identity, bool* failed) {
  HWND hwnd = nullptr;
  while ((hwnd = ::FindWindowExW(nullptr, hwnd,
              L"FLUTTER_RUNNER_WIN32_WINDOW", L"UnboundChat")) != nullptr) {
    // Published only after Flutter and the app-links receiver are installed.
    if (!::GetPropW(hwnd, identity.c_str())) continue;
    const auto arguments = GetCommandLineArguments();
    if (arguments.size() == 1 && std::regex_search(arguments[0],
            std::regex("^([a-z][a-z0-9+.-]+):", std::regex_constants::icase))) {
      // Preserve app_links' existing WM_COPYDATA contract, with a bounded send.
      // Its receiver uses this target HWND to validate the executable identity.
      COPYDATASTRUCT data{};
      data.dwData = WM_USER + 2;
      data.cbData = static_cast<DWORD>(arguments[0].size() + 1);
      data.lpData = const_cast<char*>(arguments[0].c_str());
      DWORD_PTR result = 0;
      ::SetLastError(ERROR_SUCCESS);
      if (!::SendMessageTimeoutW(hwnd, WM_COPYDATA,
              reinterpret_cast<WPARAM>(hwnd), reinterpret_cast<LPARAM>(&data),
              SMTO_ABORTIFHUNG | SMTO_BLOCK, 2000, &result)) {
        // Unknown delivery must not be retried or create a second engine.
        AdmissionEvent(::GetLastError() == ERROR_TIMEOUT
            ? "handoff_timedOut" : "handoff_unknown");
        *failed = true;
        return false;
      }
    }
    // Queue restoration without waiting on another process's UI thread.
    if (!::IsWindowVisible(hwnd)) ::ShowWindowAsync(hwnd, SW_SHOW);
    if (::IsIconic(hwnd)) ::ShowWindowAsync(hwnd, SW_RESTORE);
    ::SetForegroundWindow(hwnd);
    AdmissionEvent("handoff_ok");
    return true;
  }
  return false;
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Agent-test harness bypasses single-instance forwarding so multiple
  // dev instances can coexist on the same machine. Set
  // UNBOUNDCHAT_AGENT_TEST=1 in the environment before launch.
  bool agent_test_mode = false;
  {
    wchar_t buf[8] = {0};
    DWORD len = ::GetEnvironmentVariableW(L"UNBOUNDCHAT_AGENT_TEST", buf, 8);
    if (len > 0 && len < 8 && buf[0] == L'1') {
      agent_test_mode = true;
    }
  }

  InstanceAdmission admission;
  if (!agent_test_mode) {
    AdmissionEvent("started");
    if (!admission.Open()) {
      AdmissionEvent("open_failed");
      return EXIT_FAILURE;
    }
    const ULONGLONG deadline = ::GetTickCount64() + 10000;
    for (;;) {
      const DWORD ownership = admission.TryOwn();
      if (ownership == WAIT_OBJECT_0 || ownership == WAIT_ABANDONED) break;
      if (ownership != WAIT_TIMEOUT) {
        AdmissionEvent("wait_failed");
        return EXIT_FAILURE;
      }
      bool failed = false;
      if (SendAppLinkToInstance(admission.name(), &failed)) return EXIT_SUCCESS;
      if (failed) return EXIT_FAILURE;
      if (::GetTickCount64() >= deadline) {
        AdmissionEvent("receiver_timedOut");
        return EXIT_FAILURE;
      }
      ::Sleep(25);
    }
    AdmissionEvent("admitted_ok");
  } else {
    AdmissionEvent("test_bypass_observed");
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"UnboundChat", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);
  if (!agent_test_mode && !::SetPropW(window.GetHandle(),
          admission.name().c_str(), window.GetHandle())) {
    AdmissionEvent("receiver_failed");
    return EXIT_FAILURE;
  }
  if (!agent_test_mode) AdmissionEvent("receiver_ok");

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
