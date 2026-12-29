// SPDX-License-Identifier: MIT
#include "recovery_clipboard.h"

#include <flutter/standard_method_codec.h>
#include <objbase.h>
#include <cstring>
#include <vector>

namespace {
constexpr ULONGLONG kExpiryMs = 60000;
constexpr ULONGLONG kBusyMs = 1000;
std::string Nonce() {
  GUID value;
  if (FAILED(CoCreateGuid(&value))) return {};
  const auto* bytes = reinterpret_cast<const unsigned char*>(&value);
  constexpr char hex[] = "0123456789abcdef";
  std::string output;
  output.reserve(32);
  for (size_t i = 0; i < sizeof(value); ++i) {
    output.push_back(hex[bytes[i] >> 4]);
    output.push_back(hex[bytes[i] & 15]);
  }
  return output;
}
struct GlobalMemory {
  HGLOBAL handle = nullptr;
  explicit GlobalMemory(SIZE_T size) : handle(GlobalAlloc(GMEM_MOVEABLE, size)) {}
  ~GlobalMemory() {
    if (!handle) return;
    // Only still-owned allocations are accessible here. Transferred clipboard
    // handles are released by Windows and must never be wiped by this owner.
    if (void* memory = GlobalLock(handle)) {
      SecureZeroMemory(memory, GlobalSize(handle));
      GlobalUnlock(handle);
    }
    GlobalFree(handle);
  }
  bool Fill(const void* source, SIZE_T size) {
    if (!handle) return false;
    void* target = GlobalLock(handle);
    if (!target) return false;
    std::memcpy(target, source, size);
    GlobalUnlock(handle);
    return true;
  }
  void Transferred() { handle = nullptr; }
};
template <typename T>
class WipeOnExit {
 public:
  WipeOnExit(std::vector<T>& buffer, RecoveryClipboardApi& api) noexcept
      : buffer_(buffer), api_(api) {}
  ~WipeOnExit() noexcept { Wipe(); }
  WipeOnExit(const WipeOnExit&) = delete;
  WipeOnExit& operator=(const WipeOnExit&) = delete;
  void Wipe() noexcept {
    if (wiped_) return;
    if (!buffer_.empty()) api_.Wipe(buffer_.data(), buffer_.size() * sizeof(T));
    wiped_ = true;
  }
 private:
  std::vector<T>& buffer_;
  RecoveryClipboardApi& api_;
  bool wiped_ = false;
};
bool NarrowText(UINT page, const std::vector<wchar_t>& text,
    std::vector<char>& output) {
  const int size = WideCharToMultiByte(page, 0, text.data(), -1, nullptr, 0,
      nullptr, nullptr);
  if (size <= 0) return false;
  // The caller installs its wipe owner before this allocation/conversion.
  output.resize(static_cast<size_t>(size));
  return WideCharToMultiByte(page, 0, text.data(), -1, output.data(), size,
      nullptr, nullptr) == size;
}
struct Lease {
  int& count;
  explicit Lease(int& original) : count(original) { ++count; }
  ~Lease() { --count; }
};
std::shared_ptr<RecoveryClipboard>& UnsettledOwner() {
  // Intentionally process-lifetime: an unknown close is not a recyclable
  // native identity. At most the original single runner owner is retained.
  static auto* original = new std::shared_ptr<RecoveryClipboard>();
  return *original;
}
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
const Value* Field(const Map& map, const char* key) {
  auto found = map.find(Value(key));
  return found == map.end() ? nullptr : &found->second;
}
const std::string* StringField(const Map& map, const char* key) {
  const Value* value = Field(map, key);
  return value ? std::get_if<std::string>(value) : nullptr;
}
Map Receipt(const std::string& epoch) {
  return {{Value("version"), Value(1)}, {Value("epoch"), Value(epoch)},
          {Value("expiry"), Value("nativeConditionalTimer")},
          {Value("seconds"), Value(60)}};
}
}  // namespace

bool RecoveryClipboardApi::Open(HWND owner) { return OpenClipboard(owner) != 0; }
bool RecoveryClipboardApi::Close() { return CloseClipboard() != 0; }
bool RecoveryClipboardApi::Empty() { return EmptyClipboard() != 0; }
HANDLE RecoveryClipboardApi::Put(UINT format, HANDLE data) { return SetClipboardData(format, data); }
HANDLE RecoveryClipboardApi::Get(UINT format) { return GetClipboardData(format); }
HWND RecoveryClipboardApi::Owner() { return GetClipboardOwner(); }
DWORD RecoveryClipboardApi::Sequence() { return GetClipboardSequenceNumber(); }
ULONGLONG RecoveryClipboardApi::Now() { return GetTickCount64(); }
UINT_PTR RecoveryClipboardApi::Arm(HWND owner, UINT_PTR id, UINT milliseconds) {
  return SetTimer(owner, id, milliseconds, nullptr);
}
bool RecoveryClipboardApi::Disarm(HWND owner, UINT_PTR id) { return KillTimer(owner, id) != 0; }
void RecoveryClipboardApi::Wipe(void* memory, SIZE_T bytes) noexcept {
  SecureZeroMemory(memory, bytes);
}

RecoveryClipboard::RecoveryClipboard(HWND owner, RecoveryClipboardApi* api)
    : owner_(owner), thread_(GetCurrentThreadId()), api_(api ? api : &defaults_),
      epoch_(Nonce()) {
  marker_format_ = RegisterClipboardFormatW(L"UnboundChat.RecoveryCopy.v1");
}
std::shared_ptr<RecoveryClipboard> RecoveryClipboard::Create(HWND owner,
    flutter::BinaryMessenger* messenger, RecoveryClipboardApi* api) {
  auto original = std::make_shared<RecoveryClipboard>(owner, api);
  // A new engine/window cannot borrow clean authority from retained debt.
  if (UnsettledOwner()) original->unknown_ = true;
  if (messenger) original->Attach(messenger);
  return original;
}
void RecoveryClipboard::Attach(flutter::BinaryMessenger* messenger) {
  channel_ = std::make_unique<flutter::MethodChannel<Value>>(messenger,
      "com.marko.unboundchat/recovery_clipboard",
      &flutter::StandardMethodCodec::GetInstance());
  const std::weak_ptr<RecoveryClipboard> original = shared_from_this();
  channel_->SetMethodCallHandler([original](const auto& call, auto result) {
    const auto owner = original.lock();
    if (!owner) {
      result->Error("clipboard_unavailable", "Native ownership is retired");
      return;
    }
    // Keep the original object through native effects AND actual result reply.
    // No callback-end path unregisters its still-executing std::function.
    Lease callback(owner->callbacks_);
    owner->Method(call, std::move(result));
  });
}
void RecoveryClipboard::Method(const flutter::MethodCall<Value>& call,
    std::unique_ptr<flutter::MethodResult<Value>> result) {
  if (!OnOwnerThread() || closing_ || unknown_ || transaction_ ||
      callbacks_ > 1 || epoch_.empty() || !marker_format_) {
    result->Error("clipboard_unavailable", "Native ownership is unsettled");
    return;
  }
  if (call.method_name() == "capabilities") {
    if (call.arguments() && !std::holds_alternative<std::monostate>(*call.arguments())) {
      result->Error("clipboard_arguments", "Invalid capability arguments");
      return;
    }
    result->Success(Value(Receipt(epoch_)));
    return;
  }
  if (call.method_name() != "writeRecovery") {
    result->NotImplemented();
    return;
  }
  const auto* arguments = call.arguments()
      ? std::get_if<Map>(call.arguments()) : nullptr;
  const auto* phrase = arguments ? StringField(*arguments, "phrase") : nullptr;
  const auto* epoch = arguments ? StringField(*arguments, "epoch") : nullptr;
  if (!arguments || arguments->size() != 2 || !phrase || !epoch) {
    result->Error("clipboard_arguments", "Invalid copy arguments");
    return;
  }
  std::string copy;
  const std::string outcome = WriteRecovery(*phrase, *epoch, &copy);
  if (outcome != "copied") {
    result->Error("clipboard_" + outcome, "Native copy did not settle");
    return;
  }
  Map receipt = Receipt(epoch_);
  receipt.emplace(Value("copy"), Value(copy));
  result->Success(Value(receipt));
}
RecoveryClipboard::~RecoveryClipboard() = default;
bool RecoveryClipboard::IsBusy() const {
  return callbacks_ != 0 || operations_ != 0 || transaction_;
}
bool RecoveryClipboard::RetainUnsettled(
    const std::shared_ptr<RecoveryClipboard>& owner) {
  if (!owner || owner->IsBusy() || !owner->shutdown_done_ ||
      owner->shutdown_result_) return false;
  // A refusing replacement has no original native effect to quarantine.
  if (!owner->native_effect_) return true;
  auto& retained = UnsettledOwner();
  if (retained && retained != owner) return false;
  retained = owner;
  return true;
}
bool RecoveryClipboard::OnOwnerThread() const {
  return GetCurrentThreadId() == thread_;
}

std::string RecoveryClipboard::WriteRecovery(const std::string& phrase,
    const std::string& epoch, std::string* copy) {
  if (!OnOwnerThread() || closing_ || unknown_ || transaction_ || !copy ||
      epoch.empty() || epoch != epoch_ || operations_ != 0 ||
      !IsWindow(owner_) || !marker_format_) {
    return "refused";
  }
  Lease operation(operations_);
  if (phrase.empty() || phrase.size() > 8192) return "arguments";
  const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
      phrase.data(), static_cast<int>(phrase.size()), nullptr, 0);
  if (count <= 0) return "arguments";
  std::vector<wchar_t> text(static_cast<size_t>(count) + 1, 0);
  WipeOnExit<wchar_t> text_wipe(text, *api_);
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, phrase.data(),
      static_cast<int>(phrase.size()), text.data(), count) != count) return "arguments";
  for (int i = 0; i < count; ++i) {
    if (text[i] < 32 || text[i] == 127) return "arguments";
  }
  const std::string nonce = Nonce();
  if (nonce.size() != 32) return "unavailable";
  std::vector<char> ansi;
  WipeOnExit<char> ansi_wipe(ansi, *api_);
  if (!NarrowText(CP_THREAD_ACP, text, ansi)) return "allocation";
  std::vector<char> oem;
  WipeOnExit<char> oem_wipe(oem, *api_);
  if (!NarrowText(CP_OEMCP, text, oem)) return "allocation";
  const LCID locale = GetThreadLocale();
  GlobalMemory payload(text.size() * sizeof(wchar_t));
  GlobalMemory ansi_payload(ansi.size());
  GlobalMemory oem_payload(oem.size());
  GlobalMemory locale_payload(sizeof(locale));
  GlobalMemory marker(nonce.size());
  const bool allocated = !ansi.empty() && !oem.empty() &&
      payload.Fill(text.data(), text.size() * sizeof(wchar_t)) &&
      ansi_payload.Fill(ansi.data(), ansi.size()) &&
      oem_payload.Fill(oem.data(), oem.size()) &&
      locale_payload.Fill(&locale, sizeof(locale)) &&
      marker.Fill(nonce.data(), nonce.size());
  text_wipe.Wipe();
  ansi_wipe.Wipe();
  oem_wipe.Wipe();
  if (!allocated) return "allocation";
  transaction_ = true;
  if (!api_->Open(owner_)) { transaction_ = false; return "busy"; }
  native_effect_ = true;
  const bool emptied = api_->Empty();
  bool wrote = emptied;
  if (wrote) {
    wrote = api_->Put(CF_UNICODETEXT, payload.handle) != nullptr;
    if (wrote) payload.Transferred();
  }
  // Closing a Unicode-only clipboard adds synthesized text formats and
  // changes its sequence. Publish all text formats under this original lock,
  // so the captured generation is final without observing an unlocked close.
  if (wrote) {
    wrote = api_->Put(CF_LOCALE, locale_payload.handle) != nullptr;
    if (wrote) locale_payload.Transferred();
  }
  if (wrote) {
    wrote = api_->Put(CF_TEXT, ansi_payload.handle) != nullptr;
    if (wrote) ansi_payload.Transferred();
  }
  if (wrote) {
    wrote = api_->Put(CF_OEMTEXT, oem_payload.handle) != nullptr;
    if (wrote) oem_payload.Transferred();
  }
  if (wrote) {
    wrote = api_->Put(marker_format_, marker.handle) != nullptr;
    if (wrote) marker.Transferred();
  }
  const DWORD captured_sequence = api_->Sequence();
  // No rival writer can enter this interval. Only roll back after our own
  // successful empty: a failed initial empty grants no authority over data.
  const bool rollback = emptied && (!wrote || captured_sequence == 0);
  if (rollback) {
    // Keep the existing unknown result even on successful rollback: callers
    // already fence failed publications, and no success receipt was issued.
    if (!api_->Empty()) unknown_ = true;
  }
  const bool closed = api_->Close();
  transaction_ = false;
  if (!wrote || !closed || captured_sequence == 0) {
    unknown_ = true;
    return "unknown";
  }
  copy_ = nonce;
  sequence_ = captured_sequence;
  deadline_ = api_->Now() + kExpiryMs;
  // Resetting one timer replaces only this owner's preceding timer. Any stale
  // queued WM_TIMER also checks the new monotonic deadline before clearing.
  const UINT_PTR id = reinterpret_cast<UINT_PTR>(this);
  timer_ = api_->Arm(owner_, id, static_cast<UINT>(kExpiryMs));
  if (timer_ == 0) { unknown_ = true; return "unknown"; }
  *copy = nonce;
  return "copied";
}

bool RecoveryClipboard::StopTimer() {
  if (!timer_) return true;
  const UINT_PTR original = timer_;
  const bool stopped = api_->Disarm(owner_, original);
  if (stopped) timer_ = 0;
  return stopped;
}

bool RecoveryClipboard::ClearCurrent() {
  if (copy_.empty()) return true;
  Lease operation(operations_);
  transaction_ = true;
  if (!api_->Open(owner_)) { transaction_ = false; return false; }
  const HWND captured_owner = api_->Owner();
  const DWORD captured_sequence = api_->Sequence();
  // Destruction of our HWND can remove OS ownership without removing data.
  // That is not proof of expiry or an unrelated replacement.
  const bool lost_original_window = !IsWindow(owner_) && captured_owner == nullptr;
  bool matches = captured_owner == owner_ && captured_sequence == sequence_;
  if (matches) {
    HGLOBAL handle = api_->Get(marker_format_);
    // GlobalAlloc may round the allocation; only the bounded exact marker is
    // inspected, after original owner/sequence have already matched.
    const SIZE_T allocated = handle ? GlobalSize(handle) : 0;
    matches = handle && allocated >= copy_.size() && allocated <= 64;
    if (matches) {
      const void* marker = GlobalLock(handle);
      matches = marker && std::memcmp(marker, copy_.data(), copy_.size()) == 0;
      if (marker) GlobalUnlock(handle);
    }
  }
  const bool cleared = !matches || api_->Empty();
  const bool closed = api_->Close();
  transaction_ = false;
  if (!cleared || !closed || lost_original_window) { unknown_ = true; return false; }
  copy_.clear();
  return true;
}

void RecoveryClipboard::Expire() {
  if (transaction_ || closing_ || unknown_ || copy_.empty()) return;
  const ULONGLONG now = api_->Now();
  if (now < deadline_) return;
  if (ClearCurrent()) {
    if (!StopTimer()) unknown_ = true;
    return;
  }
  if (unknown_ || now >= deadline_ + kBusyMs) {
    unknown_ = true;
    // Keep the failed outcome, but bound callbacks instead of retrying forever.
    if (!StopTimer()) unknown_ = true;
    return;
  }
  timer_ = api_->Arm(owner_, reinterpret_cast<UINT_PTR>(this), 10);
  if (!timer_) unknown_ = true;
}

bool RecoveryClipboard::HandleMessage(UINT message, WPARAM wparam) {
  if (!OnOwnerThread() || message != WM_TIMER || !timer_ || wparam != timer_) return false;
  Expire();
  return true;
}

bool RecoveryClipboard::Shutdown() {
  if (shutdown_done_) return shutdown_result_;
  closing_ = true;
  if (!OnOwnerThread() || IsBusy()) return false;
  if (channel_) channel_->SetMethodCallHandler(nullptr);
  const bool stopped = StopTimer();
  // An unknown original close must not be retried by opening another interval.
  const bool cleared = !unknown_ && ClearCurrent();
  shutdown_result_ = stopped && cleared && !unknown_;
  shutdown_done_ = true;
  return shutdown_result_;
}
