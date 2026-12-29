// SPDX-License-Identifier: MIT
#include "owned_code_webview.h"
#include "owned_code_webview_protocol.h"

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>
#include <sddl.h>
#include <shlobj.h>
#include <nlohmann/json.hpp>
#include <atomic>
#include <condition_variable>
#include <deque>
#include <functional>
#include <map>
#include <mutex>
#include <thread>
#include <vector>

namespace {
using owned_code::Frame;
using owned_code::Handle;
using owned_code::Kind;
using Json = nlohmann::json;
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using Result = flutter::MethodResult<Value>;
const UINT kWake = RegisterWindowMessageW(L"UnboundChat.PrivateCodeOwner.Wake.v1");
const Value* Field(const Map& map, const char* name) {
  auto found = map.find(Value(name));
  return found == map.end() ? nullptr : &found->second;
}
const std::string* String(const Map& map, const char* name) {
  auto* field = Field(map, name);
  return field ? std::get_if<std::string>(field) : nullptr;
}
bool ProcessGone(HANDLE process) { return WaitForSingleObject(process, 0) == WAIT_OBJECT_0; }

// No handle in this ledger is dropped merely because its PID left the job.
// A handle is pruned ONLY after its exact original process actually signals.
struct ProcessLedger {
  struct Entry { Handle process; uint64_t birth; };
  std::map<DWORD, Entry> entries;
  bool Sample(HANDLE job) {
    for (auto it = entries.begin(); it != entries.end();) {
      if (ProcessGone(it->second.process.Get())) it = entries.erase(it);
      else ++it;
    }
    std::vector<unsigned char> bytes(sizeof(JOBOBJECT_BASIC_PROCESS_ID_LIST) +
                                    sizeof(ULONG_PTR) * owned_code::kMaxProcesses);
    auto* list = reinterpret_cast<JOBOBJECT_BASIC_PROCESS_ID_LIST*>(bytes.data());
    if (!QueryInformationJobObject(job, JobObjectBasicProcessIdList, list,
                                   static_cast<DWORD>(bytes.size()), nullptr) ||
        list->NumberOfAssignedProcesses != list->NumberOfProcessIdsInList ||
        list->NumberOfAssignedProcesses > owned_code::kMaxProcesses) return false;
    for (DWORD i = 0; i < list->NumberOfProcessIdsInList; ++i) {
      const DWORD pid = static_cast<DWORD>(list->ProcessIdList[i]);
      if (entries.count(pid)) continue;
      Handle process(OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid));
      if (!process) {
        // A genuinely vanished PID can leave a just-read job snapshot. Access
        // denied and every other uncertain failure still refuse ownership.
        if (GetLastError() == ERROR_INVALID_PARAMETER) continue;
        return false;
      }
      if (ProcessGone(process.Get())) continue;
      BOOL member = FALSE;
      const uint64_t birth = owned_code::Birth(process.Get());
      if (!birth || !IsProcessInJob(process.Get(), job, &member) || !member) return false;
      entries.emplace(pid, Entry{std::move(process), birth});
    }
    return entries.size() <= owned_code::kMaxProcesses;
  }
  bool Gone() const {
    for (const auto& entry : entries) if (!ProcessGone(entry.second.process.Get())) return false;
    return true;
  }
};

struct Owner {
  explicit Owner(std::string original) : nonce(std::move(original)) {}
  std::string nonce;
  Handle job, helper, input, output, browser;
  DWORD helper_pid = 0, browser_pid = 0;
  uint64_t helper_birth = 0, browser_birth = 0;
  ProcessLedger ledger;
  std::thread reader;
  std::mutex write_mutex;
  std::condition_variable changed;
  std::deque<Frame> commands_out;
  size_t command_bytes = 0;
  bool threaded = false;
  std::atomic<bool> stopping{false}, physical_retired{false};
  std::atomic<bool> closing{false};
  bool ready = false, proved_retired = false;
  std::atomic<bool> debt{false};
  uint32_t next_id = 1, commands = 0;
  std::unique_ptr<flutter::MethodChannel<Value>> channel;
  std::map<uint32_t, std::unique_ptr<Result>> pending;
  std::vector<std::unique_ptr<Result>> close_results;
  std::wstring directory;
  std::vector<Handle> directories;
  ~Owner() {
    // Shutdown joins the reader before destruction. A live unresolved owner is
    // retained by the runner, not recycled into another native execution.
    if (reader.joinable()) reader.join();
  }
  bool Send(Kind kind, uint32_t id, const std::string& payload) {
    if (!threaded) return input && owned_code::Write(input.Get(), {kind, id, payload});
    std::lock_guard<std::mutex> lock(write_mutex);
    if (stopping || (closing && kind != Kind::kClose && kind != Kind::kAdmitBrowser) ||
        (commands_out.size() >= owned_code::kMaxQueued && kind != Kind::kClose && kind != Kind::kAdmitBrowser) || command_bytes + payload.size() > owned_code::kMaxFrame) return false;
    command_bytes += payload.size(); commands_out.push_back({kind, id, payload});
    changed.notify_all(); return true;
  }
};

std::wstring Executable() {
  std::wstring path(32768, 0);
  const DWORD count = GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
  if (!count || count >= path.size()) return {};
  path.resize(count);
  auto slash = path.find_last_of(L"\\/");
  if (slash == std::wstring::npos) return {};
  return path.substr(0, slash + 1) + L"owned_code_webview_host.exe";
}
std::vector<wchar_t> Environment() {
  // WebView2 overrides, NODE/DBus/user secrets are not inherited by the helper.
  std::vector<wchar_t> result;
  for (const wchar_t* name : {L"SystemRoot", L"WINDIR", L"TEMP", L"TMP", L"LOCALAPPDATA", L"APPDATA"}) {
    const DWORD size = GetEnvironmentVariableW(name, nullptr, 0);
    if (!size || size > 32768) continue;
    std::wstring value(size, 0);
    if (!GetEnvironmentVariableW(name, value.data(), size)) continue;
    value.resize(size - 1);
    const std::wstring entry = std::wstring(name) + L"=" + value;
    result.insert(result.end(), entry.begin(), entry.end()); result.push_back(0);
  }
  result.push_back(0); return result;
}
bool PrivateDirectory(Owner& owner) {
  PWSTR local = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &local))) return false;
  std::wstring base(local); CoTaskMemFree(local);
  Handle token;
  HANDLE raw_token = nullptr;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &raw_token)) return false;
  token.Reset(raw_token); DWORD size = 0;
  GetTokenInformation(token.Get(), TokenUser, nullptr, 0, &size);
  std::vector<unsigned char> data(size);
  if (!size || !GetTokenInformation(token.Get(), TokenUser, data.data(), size, &size)) return false;
  LPWSTR sid = nullptr;
  if (!ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER*>(data.data())->User.Sid, &sid)) return false;
  const std::wstring descriptor = L"D:P(A;OICI;FA;;;" + std::wstring(sid) + L")";
  LocalFree(sid); PSECURITY_DESCRIPTOR security = nullptr;
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(descriptor.c_str(), SDDL_REVISION_1, &security, nullptr)) return false;
  SECURITY_ATTRIBUTES attributes{sizeof(attributes), security, FALSE};
  bool success = true;
  for (const std::wstring& component : {std::wstring(L"UnboundChat"), std::wstring(L"owned-code"), owned_code::Wide(owner.nonce)}) {
    base += L"\\" + component;
    const bool created = CreateDirectoryW(base.c_str(), &attributes) != FALSE;
    if (!created && (component == owned_code::Wide(owner.nonce) || GetLastError() != ERROR_ALREADY_EXISTS)) { success = false; break; }
    Handle directory(CreateFileW(base.c_str(), FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES |
                                    (component == owned_code::Wide(owner.nonce) ? DELETE : 0),
                                FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
                                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
    BY_HANDLE_FILE_INFORMATION info{};
    if (!directory || !GetFileInformationByHandle(directory.Get(), &info) ||
        !(info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) ||
        (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)) { success = false; break; }
    owner.directories.push_back(std::move(directory));
  }
  LocalFree(security);
  if (success) owner.directory = base;
  return success;
}
// Delete only original pinned, non-reparse entries after the complete native
// graph has joined. A failed or oversized cleanup remains observable debt.
bool ClearDirectory(const std::wstring& path, HANDLE original, unsigned depth,
                    uint32_t* visited) {
  if (depth > 32) return false;
  WIN32_FIND_DATAW entry{};
  HANDLE enumeration = FindFirstFileW((path + L"\\*").c_str(), &entry);
  if (enumeration != INVALID_HANDLE_VALUE) {
    bool ok = true;
    do {
      if (wcscmp(entry.cFileName, L".") == 0 || wcscmp(entry.cFileName, L"..") == 0) continue;
      if (++*visited > 100000) { ok = false; break; }
      const std::wstring child_path = path + L"\\" + entry.cFileName;
      Handle child(CreateFileW(child_path.c_str(), FILE_READ_ATTRIBUTES | DELETE,
          FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
          FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
      BY_HANDLE_FILE_INFORMATION info{};
      if (!child || !GetFileInformationByHandle(child.Get(), &info)) { ok = false; break; }
      if ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) &&
          !(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT)) {
        if (!ClearDirectory(child_path, child.Get(), depth + 1, visited)) { ok = false; break; }
      } else {
        FILE_DISPOSITION_INFO remove{TRUE};
        if (!SetFileInformationByHandle(child.Get(), FileDispositionInfo, &remove, sizeof(remove))) { ok = false; break; }
      }
    } while (FindNextFileW(enumeration, &entry));
    const DWORD final_error = GetLastError(); FindClose(enumeration);
    if (!ok || final_error != ERROR_NO_MORE_FILES) return false;
  } else if (GetLastError() != ERROR_FILE_NOT_FOUND) return false;
  FILE_DISPOSITION_INFO remove{TRUE};
  return SetFileInformationByHandle(original, FileDispositionInfo, &remove, sizeof(remove)) != FALSE;
}
bool Launch(Owner& owner) {
  if (!PrivateDirectory(owner)) return false;
  owner.job.Reset(CreateJobObjectW(nullptr, nullptr));
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
  limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE |
      JOB_OBJECT_LIMIT_ACTIVE_PROCESS | JOB_OBJECT_LIMIT_JOB_MEMORY;
  limits.BasicLimitInformation.ActiveProcessLimit = owned_code::kMaxProcesses;
  limits.JobMemoryLimit = static_cast<SIZE_T>(owned_code::kJobMemory);
  if (!owner.job || !SetInformationJobObject(owner.job.Get(), JobObjectExtendedLimitInformation, &limits, sizeof(limits))) return false;
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION actual_limits{};
  if (!QueryInformationJobObject(owner.job.Get(), JobObjectExtendedLimitInformation,
      &actual_limits, sizeof(actual_limits), nullptr) ||
      actual_limits.JobMemoryLimit != limits.JobMemoryLimit ||
      actual_limits.BasicLimitInformation.ActiveProcessLimit != limits.BasicLimitInformation.ActiveProcessLimit ||
      actual_limits.BasicLimitInformation.LimitFlags != limits.BasicLimitInformation.LimitFlags) return false;
  SECURITY_ATTRIBUTES inheritable{sizeof(inheritable), nullptr, TRUE};
  Handle read, write;
  HANDLE raw_read = nullptr, raw_write = nullptr;
  if (!CreatePipe(&raw_read, &raw_write, &inheritable, 0)) return false;
  read.Reset(raw_read); owner.input.Reset(raw_write);
  if (!SetHandleInformation(owner.input.Get(), HANDLE_FLAG_INHERIT, 0)) return false;
  if (!CreatePipe(&raw_read, &raw_write, &inheritable, 0)) return false;
  owner.output.Reset(raw_read); write.Reset(raw_write);
  if (!SetHandleInformation(owner.output.Get(), HANDLE_FLAG_INHERIT, 0)) return false;
  SIZE_T attribute_size = 0;
  InitializeProcThreadAttributeList(nullptr, 2, 0, &attribute_size);
  std::vector<unsigned char> attribute_bytes(attribute_size);
  STARTUPINFOEXW startup{}; startup.StartupInfo.cb = sizeof(startup);
  startup.lpAttributeList = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(attribute_bytes.data());
  if (!InitializeProcThreadAttributeList(startup.lpAttributeList, 2, 0, &attribute_size)) return false;
  HANDLE handles[]{read.Get(), write.Get()};
  HANDLE original_job = owner.job.Get();
  // Windows10 atomic job admission closes parent-death during CreateProcess.
  // A suspended process plus a later AssignProcessToJobObject has an orphan gap.
  const bool listed = UpdateProcThreadAttribute(startup.lpAttributeList, 0,
      PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handles, sizeof(handles), nullptr, nullptr) != FALSE &&
      UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,
          &original_job, sizeof(original_job), nullptr, nullptr) != FALSE;
  const std::wstring executable = Executable();
  std::wstring command = L"\"" + executable + L"\" " + std::to_wstring(reinterpret_cast<uintptr_t>(read.Get())) +
      L" " + std::to_wstring(reinterpret_cast<uintptr_t>(write.Get())) + L" " + owned_code::Wide(owner.nonce) +
      L" \"" + owner.directory + L"\"";
  PROCESS_INFORMATION process{}; auto environment = Environment();
  const bool started = listed && !executable.empty() && CreateProcessW(executable.c_str(), command.data(),
      nullptr, nullptr, TRUE, CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT,
      environment.data(), nullptr, &startup.StartupInfo, &process) != FALSE;
  DeleteProcThreadAttributeList(startup.lpAttributeList);
  if (!started) return false;
  owner.helper.Reset(process.hProcess); Handle thread(process.hThread);
  owner.helper_pid = process.dwProcessId; owner.helper_birth = owned_code::Birth(owner.helper.Get());
  BOOL admitted = FALSE;
  if (!owner.helper_birth || !IsProcessInJob(owner.helper.Get(), owner.job.Get(), &admitted) || !admitted ||
      !owner.ledger.Sample(owner.job.Get()) || ResumeThread(thread.Get()) == static_cast<DWORD>(-1)) {
    // This exact suspended original process never admitted browser/guest work.
    TerminateProcess(owner.helper.Get(), 1); WaitForSingleObject(owner.helper.Get(), INFINITE); return false;
  }
  return true;
}
// All spawning, pipe I/O, native waits and UDF deletion run off Flutter's UI
// thread. The observer only queues categorical UI outcomes; it owns no effect.
void RunOwner(Owner& owner, const std::function<void(Frame)>& observe,
              const std::function<void()>& failed) {
  auto stop = [&] {
    if (owner.job) TerminateJobObject(owner.job.Get(), 1);
    if (owner.helper) WaitForSingleObject(owner.helper.Get(), INFINITE);
  };
  if (!Launch(owner)) { stop(); failed(); return; }
  std::atomic<bool> finishing{false};
  // An independent, owned writer prevents bidirectional pipe backpressure from
  // hiding a Close behind the helper's original pending output publication.
  std::thread writer([&] {
    for (;;) {
      Frame outgoing;
      {
        std::unique_lock<std::mutex> lock(owner.write_mutex);
        owner.changed.wait(lock, [&] { return finishing || owner.stopping || !owner.commands_out.empty(); });
        if (finishing || owner.stopping) return;
        outgoing = std::move(owner.commands_out.front()); owner.commands_out.pop_front();
        owner.command_bytes -= outgoing.payload.size();
      }
      if (owner.closing && outgoing.kind != Kind::kClose && outgoing.kind != Kind::kAdmitBrowser) {
        observe({Kind::kReply, outgoing.id, "refused"});
      } else if (!owned_code::Write(owner.input.Get(), outgoing)) {
        if (!finishing) { owner.stopping = true; owner.changed.notify_all(); }
        return;
      }
    }
  });
  auto finish = [&](bool proved) {
    finishing = true; owner.changed.notify_all();
    if (!proved) stop();
    // The exact helper has exited before a proved join; failed joins first kill
    // only the original job. Never orphan a pending original native pipe write.
    CancelSynchronousIo(writer.native_handle()); writer.join();
  };
  for (;;) {
    if (owner.stopping || !owner.ledger.Sample(owner.job.Get())) {
      finish(false); failed(); return;
    }
    DWORD available = 0;
    if (!PeekNamedPipe(owner.output.Get(), nullptr, 0, nullptr, &available, nullptr)) {
      finish(false); failed(); return;
    }
    if (available >= sizeof(owned_code::Header)) {
      Frame incoming;
      if (!owned_code::Read(owner.output.Get(), &incoming)) { finish(false); failed(); return; }
      if (incoming.kind == Kind::kRetired) {
        HANDLE original_browser = nullptr;
        {
          std::lock_guard<std::mutex> lock(owner.write_mutex);
          original_browser = owner.browser.Get();
        }
        if (incoming.payload != owner.nonce || !owner.closing || owner.debt ||
            WaitForSingleObject(owner.helper.Get(), INFINITE) != WAIT_OBJECT_0 ||
            !owner.ledger.Sample(owner.job.Get()) || !owner.ledger.Gone() ||
            (original_browser && !ProcessGone(original_browser))) {
          finish(false); failed(); return;
        }
        JOBOBJECT_BASIC_ACCOUNTING_INFORMATION accounting{};
        uint32_t visited = 0;
        if (!QueryInformationJobObject(owner.job.Get(), JobObjectBasicAccountingInformation,
              &accounting, sizeof(accounting), nullptr) || accounting.ActiveProcesses != 0 ||
            owner.directories.empty() || !ClearDirectory(owner.directory,
              owner.directories.back().Get(), 0, &visited)) { finish(false); failed(); return; }
        owner.directories.back().Reset(); owner.physical_retired = true;
        finish(true); observe(std::move(incoming)); return;
      }
      observe(std::move(incoming));
    } else {
      std::unique_lock<std::mutex> lock(owner.write_mutex);
      // Polling serves trusted I/O only. It never pauses/refunds a guest clock.
      owner.changed.wait_for(lock, std::chrono::milliseconds(5));
    }
  }
}
}  // namespace

class OwnedCodeWebView::Impl {
 public:
  Impl(flutter::BinaryMessenger* messenger, HWND window) : messenger_(messenger), window_(window),
      main_(messenger, "unboundchat/owned_code_webview", &flutter::StandardMethodCodec::GetInstance()) {
    main_.SetMethodCallHandler([this](const auto& call, auto result) { Method(call, std::move(result)); });
  }
  ~Impl() { Shutdown(); }
  bool Wake(UINT message) {
    if (!kWake || message != kWake) return false;
    std::deque<std::function<void()>> work;
    { std::lock_guard<std::mutex> lock(mutex_); work.swap(delivery_); delivery_bytes_ = 0; }
    for (auto& action : work) action();
    return true;
  }
  void Shutdown() {
    if (shutdown_.exchange(true)) return;
    main_.SetMethodCallHandler(nullptr);
    for (auto& entry : owners_) {
      auto& owner = *entry.second; owner.closing = true;
      owner.channel->SetMethodCallHandler(nullptr);
      // Window teardown is NOT a proved close reply. Kill only original jobs,
      // join original helper threads and keep any unproved browser debt.
      owner.stopping = true; owner.changed.notify_all();
      if (owner.reader.joinable()) owner.reader.join();
    }
  }
 private:
  bool Queue(std::function<void()> action, size_t bytes = 0, bool fault = false) {
    if (shutdown_) return false;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      // One reserved categorical fault action per original owner. Never drop a
      // held native effect and pretend that its missing delivery was retirement.
      if ((!fault && delivery_.size() >= owned_code::kMaxQueued + 3) ||
          delivery_bytes_ + bytes > owned_code::kMaxFrame) return false;
      delivery_bytes_ += bytes; delivery_.push_back(std::move(action));
    }
    return kWake && PostMessageW(window_, kWake, 0, 0) != FALSE;
  }
  void Fault(const std::shared_ptr<Owner>& owner, bool uncertain = true) {
    if (uncertain) owner->debt = true;
    if (!owner->closing.exchange(true)) owner->Send(Kind::kClose, 0, owner->nonce);
    if (uncertain) {
      // Lost authority requests exact native stop on the original owner thread.
      // Actual joins remain there; neither UI responsiveness nor an error can
      // manufacture the missing environment retirement receipt.
      owner->stopping = true; owner->changed.notify_all();
    }
    owner->channel->InvokeMethod("fault", std::make_unique<Value>(owner->nonce));
    for (auto& pending : owner->pending) pending.second->Error("owned_native_unavailable", "Owned native effect unavailable");
    owner->pending.clear();
    // A failed reader/close never manufactures physical retirement. Original
    // owner/job/process handles stay strongly retained until runner shutdown.
    for (auto& result : owner->close_results) result->Success(Value(false));
    owner->close_results.clear();
  }
  void Received(const std::shared_ptr<Owner>& owner, Frame frame) {
    if (frame.kind == Kind::kFault) {
      if (frame.payload != "owned_native_unavailable") { Fault(owner); return; }
      Fault(owner, false); return;
    }
    if (frame.kind == Kind::kBrowser) {
      Json value = Json::parse(frame.payload, nullptr, false);
      if (value.is_discarded() || !value.is_object() || (!value.contains("nonce") || !value["nonce"].is_string() || value["nonce"].get_ref<const std::string&>() != owner->nonce) ||
          !value.contains("pid") || !value["pid"].is_number_unsigned() ||
          !value.contains("birth") || !value["birth"].is_number_unsigned() ||
          value["pid"].get<uint64_t>() == 0 || value["pid"].get<uint64_t>() > MAXDWORD || owner->browser) { Fault(owner); return; }
      const DWORD pid = value["pid"].get<DWORD>();
      const uint64_t birth = value["birth"].get<uint64_t>();
      Handle browser(OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid));
      BOOL member = FALSE;
      if (!browser || !birth || birth != owned_code::Birth(browser.Get()) ||
          !IsProcessInJob(browser.Get(), owner->job.Get(), &member) || !member) { Fault(owner); return; }
      {
        std::lock_guard<std::mutex> lock(owner->write_mutex);
        owner->browser_pid = pid; owner->browser_birth = birth; owner->browser = std::move(browser);
      }
      if (!owner->Send(Kind::kAdmitBrowser, frame.id, owner->nonce)) { Fault(owner); return; }
      return;
    }
    if (frame.kind == Kind::kMessage) {
      if (owner->closing || !owner->ready) return;
      Json packet = Json::parse(frame.payload, nullptr, false);
      if (!owned_code::WireFrame(packet) || frame.payload.size() > 66560) { Fault(owner); return; }
      auto map = std::make_unique<Map>();
      for (const char* key : {"sequence", "offset", "total"}) {
        if (!packet.contains(key) || !packet[key].is_number_integer()) { Fault(owner); return; }
        (*map)[Value(key)] = Value(packet[key].get<int64_t>());
      }
      if (!packet.contains("data") || !packet["data"].is_string() || packet["data"].get_ref<const std::string&>().size() > 65536) { Fault(owner); return; }
      (*map)[Value("data")] = Value(packet["data"].get<std::string>());
      owner->channel->InvokeMethod("message", std::make_unique<Value>(std::move(*map)),
          std::make_unique<flutter::MethodResultFunctions<Value>>(
            [owner, id = frame.id](const Value*) { owner->Send(Kind::kAck, id, "ok"); },
            [owner, id = frame.id](const std::string&, const std::string&, const Value*) { owner->Send(Kind::kAck, id, "refused"); },
            [owner, id = frame.id]() { owner->Send(Kind::kAck, id, "refused"); }));
      return;
    }
    if (frame.kind == Kind::kRetired) {
      if (!owner->closing || frame.payload != owner->nonce || owner->debt) { Fault(owner); return; }
      if (!owner->physical_retired) { Fault(owner); return; }
      if (owner->reader.joinable()) owner->reader.join();
      owner->proved_retired = true;
      for (auto& pending : owner->pending) pending.second->Error("owned_native_unavailable", "Original native effect retired");
      owner->pending.clear();
      owner->channel->InvokeMethod("retired", std::make_unique<Value>(owner->nonce));
      for (auto& result : owner->close_results) result->Success(Value(true));
      owner->close_results.clear(); return;
    }
    auto pending = owner->pending.find(frame.id);
    if (pending == owner->pending.end()) { Fault(owner); return; }
    if (frame.kind == Kind::kReady && owner->browser && !owner->closing) {
      owner->ready = true; pending->second->Success(Value(true));
    } else if (frame.kind == Kind::kReply && !owner->closing && frame.payload == "ok") pending->second->Success(Value(true));
    else pending->second->Error("owned_native_unavailable", "Owned native effect unavailable");
    owner->pending.erase(pending);
  }
  void Method(const flutter::MethodCall<Value>& call, std::unique_ptr<Result> result) {
    auto* args = call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
    const auto* nonce = args ? String(*args, "nonce") : nullptr;
    if (call.method_name() == "available" && !shutdown_ && kWake) { result->Success(Value(true)); return; }
    if (shutdown_ || !kWake || !nonce || !owned_code::Nonce(*nonce)) { result->Error("owned_native_unavailable", "Owned native authority unavailable"); return; }
    if (call.method_name() == "create") {
      const auto* html = String(*args, "html");
      // Two original public sandbox permits bound native owner admission. Debt
      // consumes a slot; it cannot be reset into a new native host.
      size_t live = 0;
      for (const auto& entry : owners_) if (!entry.second->proved_retired) ++live;
      if (!html || html->empty() || html->size() > 1024 * 1024 || owners_.count(*nonce) || live >= 2) { result->Error("owned_native_unavailable", "Owned native admission unavailable"); return; }
      for (auto it = owners_.begin(); it != owners_.end();) {
        if (it->second->proved_retired) { if (it->second->reader.joinable()) it->second->reader.join(); it = owners_.erase(it); }
        else ++it;
      }
      auto owner = std::make_shared<Owner>(*nonce);
      owner->channel = std::make_unique<flutter::MethodChannel<Value>>(messenger_, "unboundchat/owned_code_webview/" + *nonce, &flutter::StandardMethodCodec::GetInstance());
      owners_.emplace(*nonce, owner);
      owner->pending.emplace(1, std::move(result));
      owner->threaded = true;
      owner->Send(Kind::kStart, 1, *html);
      owner->reader = std::thread([this, owner] {
        RunOwner(*owner, [this, owner](Frame frame) {
          const size_t bytes = frame.payload.size();
          if (!Queue([this, owner, frame = std::move(frame)]() mutable { Received(owner, std::move(frame)); }, bytes)) {
            owner->stopping = true; owner->changed.notify_all();
            Queue([this, owner] { Fault(owner); }, 0, true);
          }
        }, [this, owner] { Queue([this, owner] { Fault(owner); }, 0, true); });
      });
      return;
    }
    auto found = owners_.find(*nonce);
    if (found == owners_.end()) { result->Error("owned_native_unavailable", "Owned native owner unavailable"); return; }
    auto owner = found->second;
    if (call.method_name() == "close") {
      if (owner->proved_retired) { result->Success(Value(true)); return; }
      owner->close_results.push_back(std::move(result));
      if (!owner->closing.exchange(true) && !owner->Send(Kind::kClose, 0, owner->nonce)) Fault(owner);
      else if (owner->debt) Fault(owner);
      return;
    }
    if (call.method_name() != "post" || !owner->ready || owner->closing || ++owner->commands > owned_code::kMaxNativeFrames || owner->pending.size() >= owned_code::kMaxQueued) { result->Error("owned_native_unavailable", "Owned native publication unavailable"); return; }
    const auto* frame_value = Field(*args, "frame");
    const auto* frame = frame_value ? std::get_if<Map>(frame_value) : nullptr;
    const auto* data = frame ? String(*frame, "data") : nullptr;
    if (!frame || !data || data->size() > 65536) { result->Error("owned_native_unavailable", "Owned native frame unavailable"); return; }
    Json packet;
    for (const char* key : {"sequence", "offset", "total"}) {
      const auto* field = Field(*frame, key);
      if (!field) { result->Error("owned_native_unavailable", "Owned native frame unavailable"); return; }
      if (auto* int64_value = std::get_if<int64_t>(field)) packet[key] = *int64_value;
      else if (auto* int32_value = std::get_if<int32_t>(field)) packet[key] = *int32_value;
      else { result->Error("owned_native_unavailable", "Owned native frame unavailable"); return; }
    }
    packet["data"] = *data;
    if (!owned_code::WireFrame(packet)) { result->Error("owned_native_unavailable", "Owned native frame unavailable"); return; }
    const uint32_t id = ++owner->next_id;
    owner->pending.emplace(id, std::move(result));
    if (!owner->Send(Kind::kPost, id, packet.dump())) Fault(owner);
  }
  flutter::BinaryMessenger* messenger_;
  HWND window_;
  flutter::MethodChannel<Value> main_;
  std::map<std::string, std::shared_ptr<Owner>> owners_;
  std::atomic<bool> shutdown_{false};
  std::mutex mutex_;
  std::deque<std::function<void()>> delivery_;
  size_t delivery_bytes_ = 0;
};
OwnedCodeWebView::OwnedCodeWebView(flutter::BinaryMessenger* messenger, HWND window)
    : impl_(std::make_unique<Impl>(messenger, window)) {}
OwnedCodeWebView::~OwnedCodeWebView() = default;
bool OwnedCodeWebView::HandleMessage(UINT message) { return impl_->Wake(message); }
void OwnedCodeWebView::Shutdown() { impl_->Shutdown(); }
