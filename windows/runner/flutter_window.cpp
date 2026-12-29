// SPDX-License-Identifier: MIT
#include "flutter_window.h"

#include <optional>
#include <flutter/standard_method_codec.h>

#include "schedule_timezone.h"

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {
  // main.cpp owns this runner on its stack. Destruction follows the return of
  // the original DispatchMessage/native method callback, not a callback tail.
  OnDestroy();
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  schedule_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.marko.unboundchat/agent_schedule",
          &flutter::StandardMethodCodec::GetInstance());
  schedule_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() != "timeZone") {
          result->NotImplemented();
          return;
        }
        const auto zone = ReadScheduleTimeZone();
        if (zone.error) {
          result->Error(zone.error);
        } else {
          result->Success(flutter::EncodableValue(zone.name));
        }
      });
  owned_code_webview_ = std::make_unique<OwnedCodeWebView>(
      flutter_controller_->engine()->messenger(), GetHandle());
  recovery_clipboard_ = RecoveryClipboard::Create(
      GetHandle(), flutter_controller_->engine()->messenger());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (recovery_clipboard_) {
    const auto original = recovery_clipboard_;
    const bool joined = original->Shutdown();
    // A reentrant WM_DESTROY must not delete the native owner, its executing
    // channel handler, or the engine needed by the original result callback.
    if (original->IsBusy()) return;
    if (!joined) {
      if (!RecoveryClipboard::RetainUnsettled(original)) {
        OutputDebugStringW(L"Recovery clipboard original teardown remains unjoined\n");
        return;
      }
      OutputDebugStringW(L"Recovery clipboard shutdown retained an unsettled outcome\n");
    }
    recovery_clipboard_.reset();
  }
  if (owned_code_webview_) {
    owned_code_webview_->Shutdown();
    owned_code_webview_.reset();
  }
  schedule_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  const auto clipboard = recovery_clipboard_;
  if (clipboard && clipboard->HandleMessage(message, wparam)) return 0;
  if (owned_code_webview_ && owned_code_webview_->HandleMessage(message)) return 0;
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
