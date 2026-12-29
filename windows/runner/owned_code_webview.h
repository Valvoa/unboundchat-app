// SPDX-License-Identifier: MIT
#ifndef RUNNER_OWNED_CODE_WEBVIEW_H_
#define RUNNER_OWNED_CODE_WEBVIEW_H_

#include <flutter/binary_messenger.h>
#include <windows.h>
#include <memory>

// Existing runner module only. Exact app-owned job survives Dart/UI retirement;
// its sole non-inherited job handle is closed by the kernel on app death.
class OwnedCodeWebView {
 public:
  OwnedCodeWebView(flutter::BinaryMessenger* messenger, HWND window);
  ~OwnedCodeWebView();
  OwnedCodeWebView(const OwnedCodeWebView&) = delete;
  OwnedCodeWebView& operator=(const OwnedCodeWebView&) = delete;
  bool HandleMessage(UINT message);
  void Shutdown();
 private:
  class Impl;
  std::unique_ptr<Impl> impl_;
};
#endif
