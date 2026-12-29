// SPDX-License-Identifier: MIT
// Windows-only actual WebView2 owner fixtures. These include the shipped owner,
// not a parallel job/pipe model. No mocked COM exit event is retirement proof.
#include "../owned_code_webview.cpp"
#include <chrono>
#include <cstdio>
#include <cstdlib>

namespace {
constexpr DWORD kFixtureMs = 30000;
void Require(bool value, const char* category) {
  if (!value) { std::fprintf(stderr, "FAIL %s\n", category); std::exit(1); }
}
std::string Html() {
  // A genuine module Worker plus an original asynchronous host reply. This
  // fixture proves native lifetime; it does NOT replace the QuickJS corpus.
  return R"HTML(<!doctype html><script>
const url=URL.createObjectURL(new Blob(['self.onmessage=e=>postMessage(e.data+1)'],{type:'text/javascript'}));
const worker=new Worker(url,{type:'module'});
window.__ubOwnedReceive=async frame=>{
  if(frame.data==='held'){
    await window.flutter_inappwebview.callHandler('ub_owned_message',{sequence:1,offset:0,total:1,data:'entered'});
    return new Promise(()=>{});
  }
  const n=await new Promise(resolve=>{worker.onmessage=e=>resolve(e.data);worker.postMessage(41);});
  return window.flutter_inappwebview.callHandler('ub_owned_message',{sequence:1,offset:0,total:1,data:String(n)});
};</script>)HTML";
}
class Fixture {
 public:
  explicit Fixture(const std::string& nonce, HANDLE capture = nullptr)
      : owner(nonce), hold_capture(capture != nullptr), capture_output(capture) {
    owner.threaded = true;
    Require(owner.Send(Kind::kStart, 1, Html()), "start_admission");
    owner.reader = std::thread([this] {
      RunOwner(owner, [this](Frame frame) {
        if (frame.kind == Kind::kBrowser) Capture(frame);
        {
          std::lock_guard<std::mutex> lock(mutex);
          if (frames.size() >= owned_code::kMaxQueued) { owner.stopping = true; failed = true; }
          else frames.push_back(std::move(frame));
        }
        changed.notify_all();
      }, [this] {
        { std::lock_guard<std::mutex> lock(mutex); failed = true; }
        changed.notify_all();
      });
      changed.notify_all();
    });
  }
  ~Fixture() {
    owner.stopping = true; owner.changed.notify_all();
    if (owner.reader.joinable()) owner.reader.join();
  }
  Frame Take(Kind kind, uint32_t id = 0) {
    std::unique_lock<std::mutex> lock(mutex);
    auto find = [&] {
      for (auto it = frames.begin(); it != frames.end(); ++it) {
        if (it->kind == kind && (!id || it->id == id)) return it;
      }
      return frames.end();
    };
    Require(changed.wait_for(lock, std::chrono::milliseconds(kFixtureMs), [&] {
      return failed || find() != frames.end();
    }), "actual_stage_deadline");
    Require(!failed, "actual_native_owner_failure");
    auto found = find(); Require(found != frames.end(), "actual_stage_missing");
    Frame frame = std::move(*found); frames.erase(found); return frame;
  }
  void Ready() { Require(Take(Kind::kReady, 1).payload == owner.nonce, "original_ready"); }
  void Post(const std::string& value, uint32_t id = 2) {
    Require(owner.Send(Kind::kPost, id,
      Json({{"sequence", 1}, {"offset", 0}, {"total", 1}, {"data", value}}).dump()), "post_admission");
  }
  void Close() {
    owner.closing = true;
    Require(owner.Send(Kind::kClose, 0, owner.nonce), "close_admission");
    Require(Take(Kind::kRetired).payload == owner.nonce, "original_retired_marker");
    if (owner.reader.joinable()) owner.reader.join();
    Require(owner.physical_retired && !owner.debt, "product_physical_join");
    Require(ProcessGone(owner.helper.Get()) && owner.ledger.Gone(), "captured_birth_join");
    Require(!owner.browser || ProcessGone(owner.browser.Get()), "original_browser_join");
    Require(GetFileAttributesW(owner.directory.c_str()) == INVALID_FILE_ATTRIBUTES &&
        GetLastError() == ERROR_FILE_NOT_FOUND, "original_udf_deleted");
  }
  bool HasReply(uint32_t id) {
    std::lock_guard<std::mutex> lock(mutex);
    for (const auto& frame : frames) if (frame.kind == Kind::kReply && frame.id == id) return true;
    return false;
  }
  Json BirthReceipt() {
    // The driver is held at the same original Browser capture callback in the
    // child-death fixture; its ledger cannot mutate during this snapshot.
    Json list = Json::array();
    for (const auto& entry : owner.ledger.entries)
      list.push_back({{"pid", entry.first}, {"birth", entry.second.birth}});
    return {{"helperPid", owner.helper_pid}, {"helperBirth", owner.helper_birth},
            {"browserPid", owner.browser_pid}, {"browserBirth", owner.browser_birth}, {"births", list}};
  }
  Owner owner;
  bool hold_capture = false;
  HANDLE capture_output = nullptr;
 private:
  void Capture(const Frame& frame) {
    Json value = Json::parse(frame.payload, nullptr, false);
    Require(value.is_object() && value.contains("pid") && value["pid"].is_number_unsigned() &&
        value.contains("birth") && value["birth"].is_number_unsigned() &&
        value.contains("nonce") && value["nonce"].is_string() &&
        value["nonce"].get<std::string>() == owner.nonce, "original_browser_receipt");
    const DWORD pid = value["pid"].get<DWORD>();
    const uint64_t birth = value["birth"].get<uint64_t>();
    Handle browser(OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid));
    BOOL member = FALSE;
    Require(browser && birth == owned_code::Birth(browser.Get()) &&
        IsProcessInJob(browser.Get(), owner.job.Get(), &member) && member, "original_browser_job_birth");
    {
      std::lock_guard<std::mutex> lock(owner.write_mutex);
      owner.browser_pid = pid; owner.browser_birth = birth; owner.browser = std::move(browser);
    }
    if (hold_capture) {
      Require(owner.ledger.Sample(owner.job.Get()), "actual_opening_live_birth_sample");
      Require(capture_output && owned_code::Write(capture_output,
          {Kind::kBrowser, 1, BirthReceipt().dump()}), "actual_child_birth_capture");
      // The parent kills the real fixture app during this admitted opening.
      // This hold is test-only and conveys no native cleanup authority.
      WaitForSingleObject(GetCurrentProcess(), INFINITE);
    }
    Require(owner.Send(Kind::kAdmitBrowser, 1, owner.nonce), "browser_capture_ack");
  }
  std::mutex mutex;
  std::condition_variable changed;
  std::deque<Frame> frames;
  bool failed = false;
};
void WorkerAndOriginalReply() {
  Fixture fixture("11111111111111111111111111111111"); fixture.Ready(); fixture.Post("normal");
  const Frame message = fixture.Take(Kind::kMessage);
  Require(Json::parse(message.payload)["data"] == "42", "actual_worker_result_42");
  Require(!fixture.HasReply(2), "async_host_reply_still_owned");
  Require(fixture.owner.Send(Kind::kAck, message.id, "ok"), "original_async_ack");
  Require(fixture.Take(Kind::kReply, 2).payload == "ok", "original_async_reply"); fixture.Close();
}
void HeldPromiseClose() {
  Fixture fixture("22222222222222222222222222222222"); fixture.Ready(); fixture.Post("held");
  const Frame entered = fixture.Take(Kind::kMessage);
  Require(Json::parse(entered.payload)["data"] == "entered", "held_effect_admitted");
  Require(!fixture.HasReply(2), "held_original_effect_pending");
  // Close retires the original VM, not a timer or fake promise completion.
  fixture.Close();
}
void CloseDuringOpening() {
  Fixture fixture("33333333333333333333333333333333"); fixture.Close();
}
void SeparateOwners() {
  Fixture left("44444444444444444444444444444444");
  Fixture right("55555555555555555555555555555555"); left.Ready(); right.Ready();
  Require(left.owner.browser_pid != right.owner.browser_pid && left.owner.directory != right.owner.directory,
      "unshared_original_browser_and_udf");
  left.Close(); Require(!ProcessGone(right.owner.browser.Get()), "foreign_browser_survives");
  right.Post("normal"); const auto frame = right.Take(Kind::kMessage);
  Require(Json::parse(frame.payload)["data"] == "42", "foreign_owner_still_works");
  Require(right.owner.Send(Kind::kAck, frame.id, "ok"), "foreign_original_ack");
  Require(right.Take(Kind::kReply, 2).payload == "ok", "foreign_original_reply"); right.Close();
}
std::wstring ThisExecutable() {
  std::wstring result(32768, 0);
  const DWORD count = GetModuleFileNameW(nullptr, result.data(), static_cast<DWORD>(result.size()));
  Require(count && count < result.size(), "fixture_executable"); result.resize(count); return result;
}
void ParentDeath() {
  SECURITY_ATTRIBUTES attributes{sizeof(attributes), nullptr, TRUE};
  HANDLE raw_read = nullptr, raw_write = nullptr;
  Require(CreatePipe(&raw_read, &raw_write, &attributes, 0) != FALSE, "fixture_capture_pipe");
  Handle read(raw_read), write(raw_write);
  Require(SetHandleInformation(read.Get(), HANDLE_FLAG_INHERIT, 0) != FALSE, "capture_no_inherit");
  // Failure of this outer fixture must not orphan its independently owned app.
  Handle fixture_job(CreateJobObjectW(nullptr, nullptr));
  JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
  limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE |
      JOB_OBJECT_LIMIT_ACTIVE_PROCESS | JOB_OBJECT_LIMIT_JOB_MEMORY;
  limits.BasicLimitInformation.ActiveProcessLimit = owned_code::kMaxProcesses;
  limits.JobMemoryLimit = static_cast<SIZE_T>(owned_code::kJobMemory);
  Require(fixture_job && SetInformationJobObject(fixture_job.Get(), JobObjectExtendedLimitInformation,
      &limits, sizeof(limits)), "fixture_outer_kernel_caps");
  SIZE_T size = 0; InitializeProcThreadAttributeList(nullptr, 2, 0, &size);
  std::vector<unsigned char> bytes(size);
  STARTUPINFOEXW startup{}; startup.StartupInfo.cb = sizeof(startup);
  startup.lpAttributeList = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(bytes.data());
  Require(InitializeProcThreadAttributeList(startup.lpAttributeList, 2, 0, &size) != FALSE, "fixture_handle_list");
  HANDLE output = write.Get();
  Require(UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
      &output, sizeof(output), nullptr, nullptr) != FALSE, "fixture_only_capture_handle");
  HANDLE original_fixture_job = fixture_job.Get();
  Require(UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,
      &original_fixture_job, sizeof(original_fixture_job), nullptr, nullptr) != FALSE, "fixture_atomic_outer_job");
  auto executable = ThisExecutable();
  std::wstring command = L"\"" + executable + L"\" --app-child " +
      std::to_wstring(reinterpret_cast<uintptr_t>(output));
  PROCESS_INFORMATION child{};
  const BOOL created = CreateProcessW(executable.c_str(), command.data(), nullptr, nullptr, TRUE,
      EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED, nullptr, nullptr, &startup.StartupInfo, &child);
  DeleteProcThreadAttributeList(startup.lpAttributeList); Require(created != FALSE, "actual_fixture_app");
  Handle app(child.hProcess), thread(child.hThread); write.Reset();
  const uint64_t app_birth = owned_code::Birth(app.Get()); Require(app_birth != 0, "original_app_birth");
  Require(ResumeThread(thread.Get()) != static_cast<DWORD>(-1), "actual_app_resume");
  Frame receipt;
  Require(owned_code::Read(read.Get(), &receipt) && receipt.kind == Kind::kBrowser, "opening_birth_receipt");
  Json proof = Json::parse(receipt.payload, nullptr, false);
  Require(proof.is_object() && proof["births"].is_array() &&
      proof["births"].size() <= owned_code::kMaxProcesses, "bounded_original_ledger");
  std::vector<Handle> processes;
  auto capture = [&](DWORD pid, uint64_t birth) {
    Handle process(OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid));
    Require(process && birth == owned_code::Birth(process.Get()) && !ProcessGone(process.Get()), "original_live_death_handle");
    processes.push_back(std::move(process));
  };
  capture(proof["helperPid"].get<DWORD>(), proof["helperBirth"].get<uint64_t>());
  capture(proof["browserPid"].get<DWORD>(), proof["browserBirth"].get<uint64_t>());
  for (const auto& entry : proof["births"]) capture(entry["pid"].get<DWORD>(), entry["birth"].get<uint64_t>());
  // The fixture app is actually killed. No destructor/helper close/monitor
  // TerminateJobObject is allowed to manufacture the child's retirement.
  Require(TerminateProcess(app.Get(), 23) != FALSE &&
      WaitForSingleObject(app.Get(), kFixtureMs) == WAIT_OBJECT_0 &&
      owned_code::Birth(app.Get()) == app_birth, "actual_original_app_sigkill");
  for (const auto& process : processes)
    Require(WaitForSingleObject(process.Get(), kFixtureMs) == WAIT_OBJECT_0, "kernel_parent_death_native_join");
}
void InvalidPrivateProtocol() {
  SECURITY_ATTRIBUTES attributes{sizeof(attributes), nullptr, FALSE};
  HANDLE raw_read = nullptr, raw_write = nullptr;
  Require(CreatePipe(&raw_read, &raw_write, &attributes, 0) != FALSE, "protocol_pipe");
  Handle read(raw_read), write(raw_write); owned_code::Header header; header.magic = 0;
  Require(owned_code::Transfer(write.Get(), &header, sizeof(header), true), "actual_invalid_header_write");
  Frame frame; Require(!owned_code::Read(read.Get(), &frame), "foreign_control_rejected");
}
}  // namespace
int wmain(int argc, wchar_t** argv) {
  if (argc == 3 && wcscmp(argv[1], L"--app-child") == 0) {
    wchar_t* end = nullptr; const auto integer = wcstoull(argv[2], &end, 10);
    if (!integer || !end || *end) return 1;
    Fixture fixture("66666666666666666666666666666666",
        reinterpret_cast<HANDLE>(static_cast<uintptr_t>(integer)));
    fixture.Ready(); return 1; // Expected killed before capture ACK, never READY.
  }
  InvalidPrivateProtocol(); std::puts("PASS private_protocol_refusal");
  WorkerAndOriginalReply(); std::puts("PASS actual_worker_original_reply");
  HeldPromiseClose(); std::puts("PASS held_promise_physical_close");
  CloseDuringOpening(); std::puts("PASS close_during_native_opening");
  SeparateOwners(); std::puts("PASS distinct_original_owner_survives");
  ParentDeath(); std::puts("PASS actual_app_death_during_browser_capture");
  return 0;
}
