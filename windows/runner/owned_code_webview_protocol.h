// SPDX-License-Identifier: MIT
#ifndef RUNNER_OWNED_CODE_WEBVIEW_PROTOCOL_H_
#define RUNNER_OWNED_CODE_WEBVIEW_PROTOCOL_H_

#include <windows.h>
#include <nlohmann/json.hpp>
#include <cstdint>
#include <string>
#include <utility>

namespace owned_code {
// Private inherited pipes carry trusted host traffic, never guest receipts.
constexpr uint32_t kMagic = 0x55424357;
constexpr uint32_t kVersion = 1;
constexpr uint32_t kMaxFrame = 32 * 1024 * 1024;
constexpr uint32_t kMaxCommands = 512;
constexpr uint32_t kMaxQueued = 50;
constexpr uint32_t kMaxNativeFrames = kMaxCommands * ((kMaxFrame + 49151) / 49152);
constexpr uint32_t kMaxProcesses = 128;
constexpr uint64_t kJobMemory = 2ull * 1024 * 1024 * 1024;
constexpr wchar_t kDocument[] = L"https://unboundchat-owned-code.invalid/";

// This validates framing metadata only. It grants no guest/native capability.
inline bool WireFrame(const nlohmann::json& packet) {
  if (!packet.is_object() || packet.size() != 4 || !packet.contains("data") ||
      !packet["data"].is_string() || packet["data"].get_ref<const std::string&>().size() > 65536) return false;
  auto bounded = [&](const char* key, uint64_t min, uint64_t max) {
    if (!packet.contains(key) || !packet[key].is_number_integer()) return false;
    if (!packet[key].is_number_unsigned() && packet[key].get<int64_t>() < 0) return false;
    const uint64_t value = packet[key].get<uint64_t>();
    return value >= min && value <= max;
  };
  return bounded("sequence", 1, kMaxCommands) && bounded("offset", 0, kMaxFrame) &&
      bounded("total", 1, kMaxFrame) && packet["offset"].get<uint64_t>() <= packet["total"].get<uint64_t>();
}
enum class Kind : uint32_t {
  kStart = 1, kBrowser, kAdmitBrowser, kReady, kPost, kReply,
  kMessage, kAck, kClose, kRetired, kFault,
};
struct Header {
  uint32_t magic = kMagic;
  uint32_t version = kVersion;
  uint32_t kind = 0;
  uint32_t id = 0;
  uint32_t size = 0;
};
struct Frame { Kind kind; uint32_t id; std::string payload; };
class Handle {
 public:
  Handle() = default;
  explicit Handle(HANDLE value) : value_(value) {}
  ~Handle() { Reset(); }
  Handle(const Handle&) = delete;
  Handle& operator=(const Handle&) = delete;
  Handle(Handle&& other) noexcept : value_(other.Release()) {}
  Handle& operator=(Handle&& other) noexcept {
    if (this != &other) { Reset(); value_ = other.Release(); }
    return *this;
  }
  HANDLE Get() const { return value_; }
  explicit operator bool() const { return value_ && value_ != INVALID_HANDLE_VALUE; }
  HANDLE Release() { return std::exchange(value_, nullptr); }
  void Reset(HANDLE value = nullptr) {
    if (*this) CloseHandle(value_);
    value_ = value;
  }
 private:
  HANDLE value_ = nullptr;
};
inline bool Transfer(HANDLE pipe, void* buffer, DWORD size, bool write) {
  auto* cursor = static_cast<unsigned char*>(buffer);
  while (size) {
    DWORD actual = 0;
    const BOOL success = write ? WriteFile(pipe, cursor, size, &actual, nullptr)
                               : ReadFile(pipe, cursor, size, &actual, nullptr);
    if (!success || !actual) return false;
    cursor += actual; size -= actual;
  }
  return true;
}
inline bool Write(HANDLE pipe, const Frame& frame) {
  if (frame.payload.size() > kMaxFrame) return false;
  Header header;
  header.kind = static_cast<uint32_t>(frame.kind);
  header.id = frame.id; header.size = static_cast<uint32_t>(frame.payload.size());
  return Transfer(pipe, &header, sizeof(header), true) &&
         Transfer(pipe, const_cast<char*>(frame.payload.data()), header.size, true);
}
inline bool Read(HANDLE pipe, Frame* frame) {
  Header header;
  if (!Transfer(pipe, &header, sizeof(header), false) || header.magic != kMagic ||
      header.version != kVersion || header.kind < 1 ||
      header.kind > static_cast<uint32_t>(Kind::kFault) || header.size > kMaxFrame) return false;
  frame->kind = static_cast<Kind>(header.kind); frame->id = header.id;
  frame->payload.resize(header.size);
  return Transfer(pipe, frame->payload.data(), header.size, false);
}
inline uint64_t Birth(HANDLE process) {
  FILETIME birth{}, exit{}, kernel{}, user{};
  if (!GetProcessTimes(process, &birth, &exit, &kernel, &user)) return 0;
  return (static_cast<uint64_t>(birth.dwHighDateTime) << 32) | birth.dwLowDateTime;
}
inline bool Nonce(const std::string& value) {
  if (value.size() != 32) return false;
  for (char ch : value) if (!((ch >= 'a' && ch <= 'f') || (ch >= '0' && ch <= '9'))) return false;
  return true;
}
inline std::wstring Wide(const std::string& value) {
  if (value.empty() || value.size() > kMaxFrame) return {};
  const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                                      static_cast<int>(value.size()), nullptr, 0);
  if (!count) return {};
  std::wstring result(count, 0);
  if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                          static_cast<int>(value.size()), result.data(), count)) return {};
  return result;
}
inline std::string Utf8(const std::wstring& value) {
  if (value.empty()) return {};
  const int count = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.data(),
                                      static_cast<int>(value.size()), nullptr, 0, nullptr, nullptr);
  if (!count || count > static_cast<int>(kMaxFrame)) return {};
  std::string result(count, 0);
  if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, value.data(),
                          static_cast<int>(value.size()), result.data(), count, nullptr, nullptr)) return {};
  return result;
}
}  // namespace owned_code
#endif
