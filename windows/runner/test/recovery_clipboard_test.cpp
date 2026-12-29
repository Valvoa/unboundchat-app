// SPDX-License-Identifier: MIT
#include "../recovery_clipboard.h"
#include <objbase.h>
#include <flutter/standard_method_codec.h>
#include <functional>
#include <iostream>
#include <cstring>
#include <cstdint>
#include <stdexcept>
#include <vector>

namespace {
bool cleanup_unknown = false;
void Check(bool value, const char* category) {
  if (!value) throw std::runtime_error(category);
}
LRESULT CALLBACK FixtureWindowProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
  auto* owner = reinterpret_cast<RecoveryClipboard*>(GetWindowLongPtrW(window, GWLP_USERDATA));
  if (owner && owner->HandleMessage(message, wparam)) return 0;
  return DefWindowProcW(window, message, wparam, lparam);
}
HWND Window() {
  WNDCLASSW klass{};
  klass.lpfnWndProc = FixtureWindowProc;
  klass.hInstance = GetModuleHandleW(nullptr);
  klass.lpszClassName = L"UnboundRecoveryClipboardFixture";
  const ATOM registered = RegisterClassW(&klass);
  Check(registered != 0 || GetLastError() == ERROR_CLASS_ALREADY_EXISTS, "window_class");
  HWND window = CreateWindowExW(0, klass.lpszClassName, L"Synthetic fixture", 0,
      0, 0, 1, 1, HWND_MESSAGE, nullptr, klass.hInstance, nullptr);
  Check(window != nullptr, "window_create");
  return window;
}
struct NativeWindow {
  HWND value = Window();
  ~NativeWindow() {
    SetWindowLongPtrW(value, GWLP_USERDATA, 0);
    if (!DestroyWindow(value)) cleanup_unknown = true;
  }
};
struct ClipboardInterval {
  bool open = false;
  explicit ClipboardInterval(HWND window) {
    Check(OpenClipboard(window) != 0, "fixture_clipboard_open");
    open = true;
  }
  ~ClipboardInterval() {
    if (open && !CloseClipboard()) cleanup_unknown = true;
  }
  void Close() {
    // One call owns this original interval; a failed close is retained, never
    // retried as a different interval after an unknown result.
    open = false;
    const bool closed = CloseClipboard() != 0;
    if (!closed) cleanup_unknown = true;
    Check(closed, "fixture_clipboard_close");
  }
};
struct Payload {
  HGLOBAL value;
  explicit Payload(SIZE_T bytes) : value(GlobalAlloc(GMEM_MOVEABLE, bytes)) {
    Check(value != nullptr, "plain_allocate");
  }
  ~Payload() { if (value && GlobalFree(value) != nullptr) cleanup_unknown = true; }
};
struct MemoryLock {
  HGLOBAL handle;
  void* value;
  explicit MemoryLock(HGLOBAL original) : handle(original), value(GlobalLock(original)) {
    Check(value != nullptr, "fixture_memory_lock");
  }
  ~MemoryLock() {
    SetLastError(NO_ERROR);
    if (!GlobalUnlock(handle) && GetLastError() != NO_ERROR) cleanup_unknown = true;
  }
};
std::wstring Read(HWND window) {
  ClipboardInterval interval(window);
  const HGLOBAL data = GetClipboardData(CF_UNICODETEXT);
  std::wstring text;
  if (data) {
    MemoryLock memory(data);
    const wchar_t* locked = static_cast<const wchar_t*>(memory.value);
    const SIZE_T length = GlobalSize(data) / sizeof(wchar_t);
    SIZE_T used = 0;
    while (used < length && locked[used]) ++used;
    Check(used < length, "read_bound");
    text.assign(locked, used);
  }
  interval.Close();
  return text;
}
void PlainWrite(HWND window, const wchar_t* text) {
  const SIZE_T bytes = (wcslen(text) + 1) * sizeof(wchar_t);
  Payload payload(bytes);
  {
    MemoryLock memory(payload.value);
    memcpy(memory.value, text, bytes);
  }
  ClipboardInterval interval(window);
  Check(EmptyClipboard() != 0, "plain_empty");
  Check(SetClipboardData(CF_UNICODETEXT, payload.value) != nullptr, "plain_publish");
  payload.value = nullptr;  // Actual OS ownership transfer, including close failure.
  interval.Close();
}
struct ForwardingApi : RecoveryClipboardApi {
  ULONGLONG offset = 0;
  UINT_PTR last_timer = 0;
  DWORD write_sequence_before_close = 0;
  DWORD write_sequence_after_close = 0;
  int close_observations = 0;
  bool fail_next_close_after_real_close = false;
  bool hold_clear = false;
  bool interval_proof = true;
  HANDLE locked = nullptr, attempted = nullptr, committed = nullptr;
  ULONGLONG Now() override { return RecoveryClipboardApi::Now() + offset; }
  UINT_PTR Arm(HWND window, UINT_PTR id, UINT delay) override {
    last_timer = RecoveryClipboardApi::Arm(window, id, delay);
    return last_timer;
  }
  bool Close() override {
    const DWORD before = RecoveryClipboardApi::Sequence();
    const bool actual = RecoveryClipboardApi::Close();
    if (close_observations++ == 0) {
      write_sequence_before_close = before;
      write_sequence_after_close = RecoveryClipboardApi::Sequence();
    }
    if (fail_next_close_after_real_close) {
      fail_next_close_after_real_close = false;
      if (!actual) cleanup_unknown = true;
      return false;
    }
    return actual;
  }
  bool Empty() override {
    if (hold_clear) {
      hold_clear = false;
      // Record the original assertions while the real interval is held; report
      // only after the production path has joined its actual CloseClipboard.
      interval_proof = SetEvent(locked) != 0;
      interval_proof = (WaitForSingleObject(attempted, 1000) == WAIT_OBJECT_0) && interval_proof;
      interval_proof = (WaitForSingleObject(committed, 0) == WAIT_TIMEOUT) && interval_proof;
      if (!interval_proof) return false;
    }
    return RecoveryClipboardApi::Empty();
  }
};
struct FailedMarkerApi : ForwardingApi {
  HANDLE Put(UINT format, HANDLE data) override {
    if (format == RegisterClipboardFormatW(L"UnboundChat.RecoveryCopy.v1")) return nullptr;
    return RecoveryClipboardApi::Put(format, data);
  }
};
struct WipeObservingApi : ForwardingApi {
  int wipes = 0;
  int opens = 0;
  bool observed_payload = false;
  bool observed_zero = false;
  bool Open(HWND owner) override {
    ++opens;
    return RecoveryClipboardApi::Open(owner);
  }
  void Wipe(void* memory, SIZE_T bytes) noexcept override {
    // Inspect the still-live allocation around the actual native wipe, before
    // its vector destructor can return the rejected phrase to the allocator.
    constexpr wchar_t rejected[] = L"Synthetic\nphrase";
    ++wipes;
    observed_payload = bytes == sizeof(rejected) &&
        std::memcmp(memory, rejected, sizeof(rejected)) == 0;
    RecoveryClipboardApi::Wipe(memory, bytes);
    observed_zero = true;
    const auto* erased = static_cast<const unsigned char*>(memory);
    for (SIZE_T i = 0; i < bytes; ++i) {
      if (erased[i] != 0) observed_zero = false;
    }
  }
};
struct HeldClipboard {
  HANDLE entered, release;
};
DWORD WINAPI HoldForeignClipboard(void* raw) {
  auto* hold = static_cast<HeldClipboard*>(raw);
  try {
    NativeWindow window;
    ClipboardInterval interval(window.value);
    Check(SetEvent(hold->entered) != 0, "foreign_hold_signal");
    const DWORD waited = WaitForSingleObject(hold->release, 2000);
    interval.Close();
    Check(waited == WAIT_OBJECT_0, "foreign_hold_join");
    return 0;
  } catch (...) { return 1; }
}
struct Thread {
  HANDLE handle = nullptr;
  HANDLE release = nullptr;
  bool joined = false;
  ~Thread() {
    if (handle) {
      if (!joined) {
        if (!SetEvent(release)) cleanup_unknown = true;
        if (WaitForSingleObject(handle, 3000) != WAIT_OBJECT_0) cleanup_unknown = true;
      }
      if (!CloseHandle(handle)) cleanup_unknown = true;
    }
  }
  void Join() {
    Check(WaitForSingleObject(handle, 3000) == WAIT_OBJECT_0, "foreign_thread_not_joined");
    DWORD code = 1;
    Check(GetExitCodeThread(handle, &code) != 0 && code == 0, "foreign_thread_failed");
    joined = true;
  }
};
struct Child {
  PROCESS_INFORMATION info{};
  bool joined = false;
  ~Child() {
    if (!info.hProcess) return;
    if (!joined) {
      TerminateProcess(info.hProcess, 1);
      if (WaitForSingleObject(info.hProcess, 2000) != WAIT_OBJECT_0) cleanup_unknown = true;
    }
    if (!CloseHandle(info.hThread)) cleanup_unknown = true;
    if (!CloseHandle(info.hProcess)) cleanup_unknown = true;
  }
  void Join() {
    // A rival EmptyClipboard sends WM_DESTROYCLIPBOARD to our original HWND.
    // Join the original child while servicing that window, within the same
    // two-second bound; blocking this owner thread deadlocks the real writer.
    const ULONGLONG deadline = GetTickCount64() + 2000;
    for (;;) {
      const ULONGLONG now = GetTickCount64();
      const DWORD remaining = now < deadline
          ? static_cast<DWORD>(deadline - now) : 0;
      const DWORD waited = MsgWaitForMultipleObjectsEx(1, &info.hProcess,
          remaining, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
      if (waited == WAIT_OBJECT_0) break;
      Check(waited == WAIT_OBJECT_0 + 1 && now < deadline,
          "foreign_process_did_not_exit");
      MSG message;
      while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
        Check(GetTickCount64() < deadline, "foreign_process_did_not_exit");
        TranslateMessage(&message);
        DispatchMessageW(&message);
      }
    }
    DWORD exit = 1;
    Check(GetExitCodeProcess(info.hProcess, &exit) != 0 && exit == 0, "foreign_process_failed");
    joined = true;
  }
};
struct Event {
  HANDLE value;
  Event() {
    SECURITY_ATTRIBUTES security{sizeof(SECURITY_ATTRIBUTES), nullptr, TRUE};
    value = CreateEventW(&security, TRUE, FALSE, nullptr);
    Check(value != nullptr, "event_create");
  }
  ~Event() { if (!CloseHandle(value)) cleanup_unknown = true; }
};
void Spawn(Child& child, HANDLE locked, HANDLE attempted, HANDLE committed) {
  wchar_t executable[MAX_PATH];
  const DWORD size = GetModuleFileNameW(nullptr, executable, MAX_PATH);
  Check(size > 0 && size < MAX_PATH, "fixture_executable");
  std::wstring command = L"\"" + std::wstring(executable) + L"\" --foreign-writer " +
      std::to_wstring(reinterpret_cast<uintptr_t>(locked)) + L" " +
      std::to_wstring(reinterpret_cast<uintptr_t>(attempted)) + L" " +
      std::to_wstring(reinterpret_cast<uintptr_t>(committed));
  STARTUPINFOW startup{}; startup.cb = sizeof(startup);
  Check(CreateProcessW(executable, command.data(), nullptr, nullptr, TRUE,
      0, nullptr, nullptr, &startup, &child.info) != 0, "foreign_process_create");
  // The original process handle, not a name search, owns actual retirement.
  FILETIME created{}, exited{}, kernel{}, user{};
  Check(GetProcessTimes(child.info.hProcess, &created, &exited, &kernel, &user) != 0,
      "foreign_original_birth");
}
void ForeignWriter(HANDLE locked, HANDLE attempted, HANDLE committed) {
  NativeWindow window;
  Check(WaitForSingleObject(locked, 1000) == WAIT_OBJECT_0, "original_interval_not_entered");
  Check(OpenClipboard(window.value) == 0, "original_interval_not_exclusive");
  Check(SetEvent(attempted) != 0, "foreign_attempt_signal");
  const ULONGLONG deadline = GetTickCount64() + 1000;
  while (!OpenClipboard(window.value)) {
    Check(GetTickCount64() < deadline, "foreign_open_deadline");
    Sleep(5);
  }
  Check(CloseClipboard() != 0, "foreign_probe_close");
  PlainWrite(window.value, L"Synthetic unrelated");
  Check(SetEvent(committed) != 0, "foreign_commit_signal");
}
void Write(RecoveryClipboard& owner, const char* phrase = "Synthetic phrase") {
  std::string nonce;
  Check(owner.WriteRecovery(phrase, owner.epoch(), &nonce) == "copied", "owned_write");
  Check(nonce.size() == 32, "opaque_copy_bound");
}
// This transports the actual standard channel codec to the production handler;
// all clipboard effects still forward the actual Win32 APIs above.
struct NativeMessenger : flutter::BinaryMessenger {
  flutter::BinaryMessageHandler handler;
  bool dispatching = false;
  int unregisters = 0;
  void Send(const std::string&, const uint8_t*, size_t,
      flutter::BinaryReply) const override {
    Check(false, "unexpected_native_fixture_send");
  }
  void SetMessageHandler(const std::string&, flutter::BinaryMessageHandler next) override {
    Check(!dispatching, "executing_original_handler_erased");
    if (!next) ++unregisters;
    handler = std::move(next);
  }
  std::vector<uint8_t> Dispatch(const std::string& method,
      const flutter::EncodableValue* arguments,
      const std::function<void()>& on_reply = {}) {
    Check(static_cast<bool>(handler), "native_channel_absent");
    const auto& codec = flutter::StandardMethodCodec::GetInstance();
    auto call = flutter::MethodCall<flutter::EncodableValue>(method,
        arguments ? std::make_unique<flutter::EncodableValue>(*arguments) : nullptr);
    const auto encoded = codec.EncodeMethodCall(call);
    std::vector<uint8_t> reply;
    dispatching = true;
    try {
      handler(encoded->data(), encoded->size(), [&](const uint8_t* bytes, size_t size) {
        Check(reply.empty() && bytes && size, "original_reply_once");
        reply.assign(bytes, bytes + size);
        if (on_reply) on_reply();
      });
    } catch (...) { dispatching = false; throw; }
    dispatching = false;
    Check(!reply.empty(), "original_reply_unfinished");
    return reply;
  }
};
struct LifetimeApi : ForwardingApi {
  std::function<void()> inside_original_empty;
  int closes = 0, opens = 0;
  bool Open(HWND window) override {
    ++opens;
    return ForwardingApi::Open(window);
  }
  bool Empty() override {
    const bool actual = ForwardingApi::Empty();
    const auto hook = std::move(inside_original_empty);
    if (hook) hook();
    return actual;
  }
  bool Close() override { ++closes; return ForwardingApi::Close(); }
};
flutter::EncodableValue Arguments(const std::shared_ptr<RecoveryClipboard>& owner) {
  return flutter::EncodableValue(flutter::EncodableMap{
      {flutter::EncodableValue("phrase"), flutter::EncodableValue("Synthetic phrase")},
      {flutter::EncodableValue("epoch"), flutter::EncodableValue(owner->epoch())}});
}
void LifetimeCases() {
  {
    NativeWindow window;
    NativeMessenger messenger;
    LifetimeApi api;
    auto owner = RecoveryClipboard::Create(window.value, &messenger, &api);
    const std::weak_ptr<RecoveryClipboard> original = owner;
    std::shared_ptr<RecoveryClipboard> deferred_runner_owner;
    auto arguments = Arguments(owner);
    api.inside_original_empty = [&]() {
      Check(owner->IsBusy(), "original_interval_missing_lease");
      Check(!owner->Shutdown(), "reentrant_shutdown_claimed_join");
      Check(messenger.unregisters == 0 && api.closes == 0,
          "reentrant_shutdown_retired_original_work");
      owner.reset();
      Check(!original.expired(), "original_callback_owner_freed");
      deferred_runner_owner = original.lock();
    };
    const auto reply = messenger.Dispatch("writeRecovery", &arguments, [&]() {
      const auto original_reply_owner = original.lock();
      Check(original_reply_owner && original_reply_owner->IsBusy(), "original_reply_missing_lease");
      Check(!original_reply_owner->Shutdown(), "reply_shutdown_claimed_join");
      Check(api.closes == 1 && messenger.unregisters == 0, "reply_retired_original_handler");
    });
    Check(reply.front() == 0, "original_native_write_did_not_settle");
    Check(!deferred_runner_owner->IsBusy(), "original_callback_not_joined");
    Check(deferred_runner_owner->Shutdown(), "deferred_runner_teardown_failed");
    Check(api.closes == 2 && messenger.unregisters == 1, "deferred_interval_not_joined_once");
    deferred_runner_owner.reset();
    Check(original.expired(), "settled_original_owner_retained");
    Check(Read(window.value).empty(), "deferred_graceful_close_left_original");
  }
  // Last: a real unknown close is intentionally retained through process exit;
  // the observing API shares that lifetime and is not a recycled stack pointer.
  {
    NativeWindow window;
    NativeMessenger messenger;
    static auto* api = new LifetimeApi();
    api->fail_next_close_after_real_close = true;
    auto owner = RecoveryClipboard::Create(window.value, &messenger, api);
    auto arguments = Arguments(owner);
    const auto reply = messenger.Dispatch("writeRecovery", &arguments);
    Check(reply.front() == 1 && api->closes == 1, "unknown_actual_close_not_observed");
    Check(!owner->Shutdown(), "unknown_shutdown_reported_clean");
    Check(!owner->Shutdown() && api->closes == 1, "unknown_original_close_retried");
    const std::weak_ptr<RecoveryClipboard> original = owner;
    Check(RecoveryClipboard::RetainUnsettled(owner), "original_unknown_debt_not_retained");
    owner.reset();
    Check(!original.expired() && api->closes == 1, "unknown_owner_destructor_retried_close");
    NativeMessenger replacement;
    LifetimeApi replacement_api;
    const auto refused = RecoveryClipboard::Create(window.value, &replacement, &replacement_api);
    const auto capability = replacement.Dispatch("capabilities", nullptr);
    Check(capability.front() == 1 && replacement_api.opens == 0, "retained_debt_readmitted_replacement");
    Check(!refused->Shutdown(), "refusing_replacement_laundered_debt");
    Check(RecoveryClipboard::RetainUnsettled(refused), "refusing_replacement_teardown_unknown");
    Check(api->closes == 1, "replacement_retried_original_close");
  }
}
void Cases() {
  {
    NativeWindow window, foreign;
    PlainWrite(foreign.value, L"Synthetic unrelated");
    const DWORD sequence = GetClipboardSequenceNumber();
    WipeObservingApi api;
    RecoveryClipboard owner(window.value, &api);
    std::string copy = "unchanged";
    Check(owner.WriteRecovery("Synthetic\nphrase", owner.epoch(), &copy) ==
        "arguments", "control_character_accepted");
    Check(api.wipes == 1 && api.observed_payload && api.observed_zero,
        "rejected_phrase_not_erased_before_deallocation");
    Check(api.opens == 0 && GetClipboardSequenceNumber() == sequence &&
        copy == "unchanged", "rejected_phrase_mutated_native_state");
    Check(Read(foreign.value) == L"Synthetic unrelated",
        "rejected_phrase_mutated_foreign_clipboard");
    Check(owner.Shutdown(), "rejected_phrase_owner_unsettled");
  }
  {
    NativeWindow window;
    ForwardingApi api;
    RecoveryClipboard owner(window.value, &api);
    Write(owner);
    Check(api.write_sequence_before_close != 0 &&
        api.write_sequence_before_close == api.write_sequence_after_close,
        "write_generation_changed_on_close");
    Check(Read(window.value) == L"Synthetic phrase", "actual_unicode_payload");
    api.offset = 60000;
    Check(owner.HandleMessage(WM_TIMER, api.last_timer), "original_timer_dispatch");
    Check(Read(window.value).empty(), "original_exact_copy_not_cleared");
    Check(owner.Shutdown(), "normal_shutdown");
  }
  for (int mode : {0, 1, 2}) {
    NativeWindow window, foreign;
    ForwardingApi api;
    RecoveryClipboard owner(window.value, &api);
    Write(owner);
    const wchar_t* replacement = mode == 2 ? L"Synthetic phrase" : L"Synthetic unrelated";
    PlainWrite(mode == 1 ? window.value : foreign.value, replacement);
    api.offset = 60000;
    owner.HandleMessage(WM_TIMER, api.last_timer);
    Check(Read(window.value) == replacement, "replacement_erased");
    Check(owner.Shutdown(), "foreign_shutdown");
  }
  {
    NativeWindow window;
    ForwardingApi api;
    RecoveryClipboard owner(window.value, &api);
    Write(owner, "Synthetic first");
    api.offset = 30000;
    Write(owner, "Synthetic second");
    api.offset = 60000;
    owner.HandleMessage(WM_TIMER, api.last_timer);
    Check(Read(window.value) == L"Synthetic second", "stale_timer_erased_new_copy");
    api.offset = 90000;
    owner.HandleMessage(WM_TIMER, api.last_timer);
    Check(Read(window.value).empty(), "newest_copy_not_expired");
    Check(owner.Shutdown(), "staggered_shutdown");
  }
  {
    NativeWindow window;
    ForwardingApi api;
    RecoveryClipboard owner(window.value, &api);
    Write(owner);
    Event locked, attempted, committed;
    api.locked = locked.value; api.attempted = attempted.value; api.committed = committed.value;
    Child child;
    Spawn(child, locked.value, attempted.value, committed.value);
    api.hold_clear = true; api.offset = 60000;
    owner.HandleMessage(WM_TIMER, api.last_timer);
    child.Join();
    Check(api.interval_proof, "foreign_process_original_interval_proof");
    Check(Read(window.value) == L"Synthetic unrelated", "post_interval_foreign_write_lost");
    Check(owner.Shutdown(), "transaction_shutdown");
  }
  {
    NativeWindow window;
    ForwardingApi api;
    RecoveryClipboard owner(window.value, &api);
    api.fail_next_close_after_real_close = true;
    std::string nonce;
    Check(owner.WriteRecovery("Synthetic phrase", owner.epoch(), &nonce) == "unknown", "close_failure_hidden");
    Check(owner.WriteRecovery("Synthetic replacement", owner.epoch(), &nonce) == "refused", "unknown_debt_readmitted");
    Check(!owner.Shutdown(), "unknown_close_reported_clean");
    Check(!owner.Shutdown(), "memoized_unknown_lost");
  }
  {
    NativeWindow window;
    ForwardingApi api;
    RecoveryClipboard owner(window.value, &api);
    Write(owner);
    Check(owner.Shutdown(), "graceful_close_failed");
    Check(Read(window.value).empty(), "graceful_close_left_owned_copy");
    std::string nonce;
    Check(owner.WriteRecovery("Synthetic replacement", owner.epoch(), &nonce) == "refused", "closed_owner_readmitted");
  }
  {
    NativeWindow window;
    ForwardingApi api;
    RecoveryClipboard owner(window.value, &api);
    Write(owner);
    std::string nonce;
    Check(owner.WriteRecovery("Synthetic replacement", "foreign", &nonce) == "refused", "foreign_epoch_admitted");
    Check(Read(window.value) == L"Synthetic phrase", "foreign_epoch_mutated_clipboard");
    Check(owner.Shutdown(), "foreign_epoch_shutdown");
  }
  {
    NativeWindow window;
    FailedMarkerApi api;
    RecoveryClipboard owner(window.value, &api);
    std::string nonce;
    Check(owner.WriteRecovery("Synthetic phrase", owner.epoch(), &nonce) == "unknown", "partial_write_hidden");
    Check(Read(window.value).empty(), "partial_write_not_rolled_back");
    Check(owner.WriteRecovery("Synthetic replacement", owner.epoch(), &nonce) == "refused", "partial_write_replayed");
    Check(!owner.Shutdown(), "partial_write_reported_clean");
  }
  {
    NativeWindow window;
    ForwardingApi api;
    RecoveryClipboard owner(window.value, &api);
    Write(owner);
    Event entered, release;
    HeldClipboard held{entered.value, release.value};
    Thread thread;
    thread.release = release.value;
    thread.handle = CreateThread(nullptr, 0, HoldForeignClipboard, &held, 0, nullptr);
    Check(thread.handle != nullptr, "foreign_thread_create");
    FILETIME created{}, exited{}, kernel{}, user{};
    Check(GetThreadTimes(thread.handle, &created, &exited, &kernel, &user) != 0, "foreign_thread_original_birth");
    Check(WaitForSingleObject(entered.value, 1000) == WAIT_OBJECT_0, "foreign_hold_not_entered");
    api.offset = 60000;
    owner.HandleMessage(WM_TIMER, api.last_timer);
    api.offset = 61001;
    owner.HandleMessage(WM_TIMER, api.last_timer);
    std::string nonce;
    Check(owner.WriteRecovery("Synthetic replacement", owner.epoch(), &nonce) == "refused", "busy_unknown_debt_readmitted");
    Check(SetEvent(release.value) != 0, "foreign_release");
    thread.Join();
    Check(!owner.Shutdown(), "busy_expiry_reported_clean");
  }
  // One genuine unaccelerated native timer demonstrates the shipped clock path.
  {
    NativeWindow window;
    RecoveryClipboard owner(window.value);
    SetWindowLongPtrW(window.value, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(&owner));
    Write(owner);
    const ULONGLONG deadline = GetTickCount64() + 62000;
    bool cleared = false;
    while (GetTickCount64() < deadline) {
      MSG message;
      while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
        TranslateMessage(&message); DispatchMessageW(&message);
      }
      if (GetTickCount64() >= deadline - 2000 && Read(window.value).empty()) { cleared = true; break; }
      Sleep(10);
    }
    Check(cleared, "actual_sixty_second_timer_failed");
    Check(owner.Shutdown(), "actual_timer_shutdown");
    SetWindowLongPtrW(window.value, GWLP_USERDATA, 0);
  }
}
}  // namespace
struct ComLifetime {
  ComLifetime() {
    const HRESULT result = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    Check(result == S_OK || result == S_FALSE, "fixture_com_init");
  }
  ~ComLifetime() { CoUninitialize(); }
};
int wmain(int argc, wchar_t** argv) {
  try {
    wchar_t admitted[2]{};
    Check(GetEnvironmentVariableW(L"UNBOUND_RECOVERY_CLIPBOARD_OWNED_NAMESPACE", admitted, 2) == 1 && admitted[0] == L'1',
        "requires_isolated_owned_clipboard_namespace");
    ComLifetime com;
    if (argc == 5 && std::wstring(argv[1]) == L"--foreign-writer") {
      ForeignWriter(reinterpret_cast<HANDLE>(std::stoull(argv[2])),
          reinterpret_cast<HANDLE>(std::stoull(argv[3])),
          reinterpret_cast<HANDLE>(std::stoull(argv[4])));
    } else { Check(argc == 1, "invalid_fixture_arguments"); Cases(); LifetimeCases(); }
    Check(!cleanup_unknown, "original_native_cleanup_unknown");
    std::cout << "Recovery clipboard native cases passed\n";
    return 0;
  } catch (const std::exception& error) {
    // All errors above are categorical: no clipboard strings or nonce output.
    std::cerr << "Recovery clipboard native failure: " << error.what() << "\n";
    if (cleanup_unknown) std::cerr << "Original native cleanup remains unknown\n";
    return 1;
  }
}
