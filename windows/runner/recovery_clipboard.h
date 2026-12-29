// SPDX-License-Identifier: MIT
#ifndef RUNNER_RECOVERY_CLIPBOARD_H_
#define RUNNER_RECOVERY_CLIPBOARD_H_

#include <windows.h>
#include <flutter/binary_messenger.h>
#include <flutter/method_channel.h>
#include <memory>
#include <string>

// Narrow native boundary; test decorators forward the actual Win32 effects.
class RecoveryClipboardApi {
 public:
  virtual ~RecoveryClipboardApi() = default;
  virtual bool Open(HWND owner);
  virtual bool Close();
  virtual bool Empty();
  virtual HANDLE Put(UINT format, HANDLE data);
  virtual HANDLE Get(UINT format);
  virtual HWND Owner();
  virtual DWORD Sequence();
  virtual ULONGLONG Now();
  virtual UINT_PTR Arm(HWND owner, UINT_PTR id, UINT milliseconds);
  virtual bool Disarm(HWND owner, UINT_PTR id);
  // Observable native erasure; decorators must forward the actual wipe.
  virtual void Wipe(void* memory, SIZE_T bytes) noexcept;
};

// Platform-thread owner. An opaque copy never grants general clipboard erase.
class RecoveryClipboard : public std::enable_shared_from_this<RecoveryClipboard> {
 public:
  explicit RecoveryClipboard(HWND owner, RecoveryClipboardApi* api = nullptr);
  static std::shared_ptr<RecoveryClipboard> Create(HWND owner,
      flutter::BinaryMessenger* messenger, RecoveryClipboardApi* api = nullptr);
  // True includes the original method result and native interval, not just IO.
  bool IsBusy() const;
  // Retains one original terminal unknown identity until physical process exit.
  static bool RetainUnsettled(const std::shared_ptr<RecoveryClipboard>& owner);
  ~RecoveryClipboard();
  RecoveryClipboard(const RecoveryClipboard&) = delete;
  RecoveryClipboard& operator=(const RecoveryClipboard&) = delete;

  const std::string& epoch() const { return epoch_; }
  // This is the same native operation used by the channel, not a test shortcut.
  std::string WriteRecovery(const std::string& phrase,
      const std::string& epoch, std::string* copy);
  bool HandleMessage(UINT message, WPARAM wparam);
  bool Shutdown();

 private:
  void Attach(flutter::BinaryMessenger* messenger);
  void Method(const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  bool ClearCurrent();
  bool StopTimer();
  void Expire();
  bool OnOwnerThread() const;
  HWND owner_;
  DWORD thread_;
  RecoveryClipboardApi defaults_;
  RecoveryClipboardApi* api_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::string epoch_;
  std::string copy_;
  UINT marker_format_ = 0;
  DWORD sequence_ = 0;
  UINT_PTR timer_ = 0;
  ULONGLONG deadline_ = 0;
  int callbacks_ = 0;
  int operations_ = 0;
  bool native_effect_ = false;
  bool transaction_ = false;
  bool unknown_ = false;
  bool closing_ = false;
  bool shutdown_done_ = false;
  bool shutdown_result_ = false;
};
#endif
