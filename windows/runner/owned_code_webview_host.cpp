// SPDX-License-Identifier: MIT
// Private app-owned helper. No console/stdout can forge this inherited pipe.
#include "owned_code_webview_protocol.h"
#include <WebView2.h>
#include <WebView2EnvironmentOptions.h>
#include <wrl.h>
#include <shlwapi.h>
#include <nlohmann/json.hpp>
#include <atomic>
#include <deque>
#include <mutex>
#include <set>
#include <thread>

namespace {
using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;
using owned_code::Frame;
using owned_code::Kind;
using Json = nlohmann::json;
bool JsonStringEquals(const Json& value, const char* key, const std::string& expected) {
  return value.is_object() && value.contains(key) && value[key].is_string() &&
      value[key].get_ref<const std::string&>() == expected;
}
bool JsonId(const Json& value, uint32_t* id) {
  if (!value.is_object() || !value.contains("id") || !value["id"].is_number_unsigned()) return false;
  const uint64_t raw = value["id"].get<uint64_t>();
  if (!raw || raw > UINT32_MAX) return false;
  *id = static_cast<uint32_t>(raw); return true;
}
constexpr UINT kInput = WM_APP + 0x54;
class Host {
 public:
  Host(HANDLE input, HANDLE output, std::string nonce, std::wstring directory)
      : input_(input), output_(output), nonce_(std::move(nonce)), directory_(std::move(directory)) {}
  int Run() {
    WNDCLASSW klass{}; klass.lpfnWndProc = WindowProc;
    klass.hInstance = GetModuleHandleW(nullptr); klass.lpszClassName = L"UnboundChatOwnedCodeHost";
    if (!RegisterClassW(&klass)) return 1;
    window_ = CreateWindowW(klass.lpszClassName, L"", WS_POPUP, 0, 0, 1, 1,
                             nullptr, nullptr, klass.hInstance, this);
    if (!window_) return 1;
    reader_ = std::thread([this] {
      Frame frame;
      while (!reader_stopping_ && owned_code::Read(input_, &frame)) {
        bool refused = false;
        {
          std::lock_guard<std::mutex> lock(queue_mutex_);
          if (queue_.size() >= owned_code::kMaxQueued || queued_bytes_ + frame.payload.size() > owned_code::kMaxFrame) refused = true;
          else { queued_bytes_ += frame.payload.size(); queue_.push_back(std::move(frame)); }
        }
        if (refused) { input_failed_ = true; PostMessageW(window_, kInput, 0, 0); return; }
        PostMessageW(window_, kInput, 0, 0);
      }
      input_failed_ = true; PostMessageW(window_, kInput, 0, 0);
    });
    MSG message{};
    while (GetMessageW(&message, nullptr, 0, 0) > 0) {
      TranslateMessage(&message); DispatchMessageW(&message);
    }
    if (reader_.joinable()) {
      reader_stopping_ = true;
      // A single cancellation can race the next synchronous ReadFile admission.
      // Reconcile the exact thread until it signals; no timeout is retirement.
      while (WaitForSingleObject(reader_.native_handle(), 0) != WAIT_OBJECT_0) {
        CancelSynchronousIo(reader_.native_handle());
        WaitForSingleObject(reader_.native_handle(), 1);
      }
      reader_.join();
    }
    DestroyWindow(window_);
    return retired_ ? 0 : 1;
  }
 private:
  static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wp, LPARAM lp) {
    auto* self = reinterpret_cast<Host*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
      self = static_cast<Host*>(reinterpret_cast<CREATESTRUCTW*>(lp)->lpCreateParams);
      SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    }
    if (self && message == kInput) { self->Input(); return 0; }
    return DefWindowProcW(window, message, wp, lp);
  }
  bool Emit(Kind kind, uint32_t id, const std::string& payload) {
    if (!owned_code::Write(output_, {kind, id, payload})) { closing_ = true; return false; }
    return true;
  }
  void Fault() {
    if (!faulted_) { faulted_ = true; Emit(Kind::kFault, 0, "owned_native_unavailable"); }
    Close();
  }
  void Input() {
    std::deque<Frame> commands;
    { std::lock_guard<std::mutex> lock(queue_mutex_); commands.swap(queue_); queued_bytes_ = 0; }
    for (auto& frame : commands) Command(frame);
    if (input_failed_) Close();
  }
  void Command(const Frame& frame) {
    if (frame.kind == Kind::kClose) {
      if (frame.payload != nonce_) { Fault(); return; }
      Close(); return;
    }
    if (frame.kind == Kind::kAdmitBrowser) {
      if (!view_ || browser_admitted_ || frame.id != 1 || frame.payload != nonce_) { Fault(); return; }
      browser_admitted_ = true;
      if (closing_) Close(); else Configure();
      return;
    }
    if (closing_) {
      if (frame.kind == Kind::kPost || frame.kind == Kind::kStart) Emit(Kind::kReply, frame.id, "refused");
      return;
    }
    if (frame.kind == Kind::kStart) {
      if (started_ || frame.id != 1 || frame.payload.empty() || frame.payload.size() > 1024 * 1024) { Fault(); return; }
      started_ = true; html_ = frame.payload; opening_ = true;
      auto options = Microsoft::WRL::Make<CoreWebView2EnvironmentOptions>();
      if (!options) { opening_ = false; Fault(); return; }
      // Fixed options only. No caller/environment browser arguments are accepted.
      options->put_AdditionalBrowserArguments(L"--disable-background-networking --disable-sync --no-first-run");
      HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(nullptr, directory_.c_str(), options.Get(),
        Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>(
          [this](HRESULT status, ICoreWebView2Environment* environment) -> HRESULT {
            if (FAILED(status) || !environment) { opening_ = false; Fault(); MaybeRetire(); return S_OK; }
            environment_ = environment;
            // Environment/registry overrides cannot silently select a shared UDF.
            ComPtr<ICoreWebView2Environment7> environment7;
            LPWSTR actual_directory = nullptr;
            if (FAILED(environment_->QueryInterface(IID_PPV_ARGS(&environment7))) ||
                FAILED(environment7->get_UserDataFolder(&actual_directory))) {
              opening_ = false; Fault(); MaybeRetire(); return S_OK;
            }
            auto pin_directory = [](const wchar_t* path) {
              return owned_code::Handle(CreateFileW(path, FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr));
            };
            auto expected_pin = pin_directory(directory_.c_str());
            auto actual_pin = pin_directory(actual_directory); CoTaskMemFree(actual_directory);
            BY_HANDLE_FILE_INFORMATION expected_info{}, actual_info{};
            const bool exact_directory = expected_pin && actual_pin &&
              GetFileInformationByHandle(expected_pin.Get(), &expected_info) &&
              GetFileInformationByHandle(actual_pin.Get(), &actual_info) &&
              !(actual_info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) &&
              expected_info.dwVolumeSerialNumber == actual_info.dwVolumeSerialNumber &&
              expected_info.nFileIndexHigh == actual_info.nFileIndexHigh &&
              expected_info.nFileIndexLow == actual_info.nFileIndexLow;
            if (!exact_directory) { opening_ = false; Fault(); MaybeRetire(); return S_OK; }
            if (FAILED(environment_->QueryInterface(IID_PPV_ARGS(&environment5_))) ||
                FAILED(environment5_->add_BrowserProcessExited(
                  Callback<ICoreWebView2BrowserProcessExitedEventHandler>(
                    [this](ICoreWebView2Environment* sender, ICoreWebView2BrowserProcessExitedEventArgs* args) -> HRESULT {
                      UINT32 pid = 0;
                      ComPtr<IUnknown> original, reported;
                      environment_->QueryInterface(IID_PPV_ARGS(&original));
                      sender->QueryInterface(IID_PPV_ARGS(&reported));
                      if (FAILED(args->get_BrowserProcessId(&pid)) || !browser_pid_ ||
                          pid != browser_pid_ || original.Get() != reported.Get()) { Fault(); return S_OK; }
                      browser_exited_ = true;
                      if (!closing_) Fault();
                      MaybeRetire(); return S_OK;
                    }).Get(), &exit_token_))) {
              opening_ = false; unknown_browser_ = true; Fault(); return S_OK;
            }
            if (closing_) { opening_ = false; MaybeRetire(); return S_OK; }
            ComPtr<ICoreWebView2Environment10> environment10;
            ComPtr<ICoreWebView2ControllerOptions> controller_options;
            BOOL requested_private = FALSE;
            if (FAILED(environment_->QueryInterface(IID_PPV_ARGS(&environment10))) ||
                FAILED(environment10->CreateCoreWebView2ControllerOptions(&controller_options)) ||
                FAILED(controller_options->put_IsInPrivateModeEnabled(TRUE)) ||
                FAILED(controller_options->get_IsInPrivateModeEnabled(&requested_private)) || !requested_private) {
              opening_ = false; Fault(); MaybeRetire(); return S_OK;
            }
            // InPrivate still creates a disk profile. SID-private directory and
            // post-exit original-handle deletion are separate requirements.
            controller_admitted_ = true;
            HRESULT admitted = environment10->CreateCoreWebView2ControllerWithOptions(window_, controller_options.Get(),
              Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
                [this](HRESULT result, ICoreWebView2Controller* controller) -> HRESULT {
                  opening_ = false;
                  if (FAILED(result) || !controller) { unknown_browser_ = true; Fault(); return S_OK; }
                  controller_ = controller;
                  if (FAILED(controller_->get_CoreWebView2(&view_)) ||
                      FAILED(view_->get_BrowserProcessId(&browser_pid_)) || !browser_pid_) { unknown_browser_ = true; Fault(); return S_OK; }
                  owned_code::Handle process(OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, browser_pid_));
                  const auto birth = owned_code::Birth(process.Get());
                  if (!process || !birth) { unknown_browser_ = true; Fault(); return S_OK; }
                  controller_->put_IsVisible(FALSE);
                  Json proof = { {"nonce", nonce_}, {"pid", browser_pid_}, {"birth", birth} };
                  if (!Emit(Kind::kBrowser, 1, proof.dump())) Close();
                  return S_OK;
                }).Get());
            if (FAILED(admitted)) { opening_ = false; unknown_browser_ = true; Fault(); }
            return S_OK;
          }).Get());
      if (FAILED(hr)) { opening_ = false; Fault(); MaybeRetire(); }
      return;
    }
    if (frame.kind == Kind::kAck) {
      if (!acks_.erase(frame.id) || (frame.payload != "ok" && frame.payload != "refused")) { Fault(); return; }
      Execute(L"window.__ubNativeAck(" + std::to_wstring(frame.id) +
              (frame.payload == "ok" ? L",true)" : L",false)"), 0, false);
      return;
    }
    if (frame.kind != Kind::kPost || !ready_ || ++commands_ > owned_code::kMaxNativeFrames || frame.payload.size() > 66560) { Fault(); return; }
    Json packet = Json::parse(frame.payload, nullptr, false);
    if (!owned_code::WireFrame(packet)) { Fault(); return; }
    // Promise completion is an exact original receipt, not ExecuteScript's
    // immediate acknowledgement. Both the native invocation and host promise
    // remain owned until completion or proved original browser collection exit.
    if (!frame.id || scripts_.size() >= owned_code::kMaxQueued || !scripts_.insert(frame.id).second) { Fault(); return; }
    const std::wstring id = std::to_wstring(frame.id);
    Execute(L"Promise.resolve(window.__ubOwnedReceive(" + owned_code::Wide(packet.dump()) +
      L")).then(()=>chrome.webview.postMessage({kind:'effect',nonce:'" + owned_code::Wide(nonce_) +
      L"',id:" + id + L",ok:true}),()=>chrome.webview.postMessage({kind:'effect',nonce:'" +
      owned_code::Wide(nonce_) + L"',id:" + id + L",ok:false}))", frame.id, false);
  }
  void Configure() {
    ComPtr<ICoreWebView2_13> profiled_view;
    ComPtr<ICoreWebView2Profile> profile;
    BOOL actual_private = FALSE;
    if (FAILED(view_->QueryInterface(IID_PPV_ARGS(&profiled_view))) ||
        FAILED(profiled_view->get_Profile(&profile)) ||
        FAILED(profile->get_IsInPrivateModeEnabled(&actual_private)) || !actual_private ||
        FAILED(controller_->put_IsVisible(FALSE))) { Fault(); return; }
    ComPtr<ICoreWebView2Settings> settings;
    if (FAILED(view_->get_Settings(&settings)) || FAILED(settings->put_AreDevToolsEnabled(FALSE)) ||
        FAILED(settings->put_AreDefaultContextMenusEnabled(FALSE)) ||
        FAILED(settings->put_AreDefaultScriptDialogsEnabled(FALSE)) ||
        FAILED(settings->put_IsScriptEnabled(TRUE)) || FAILED(settings->put_IsWebMessageEnabled(TRUE))) { Fault(); return; }
    EventRegistrationToken token{};
    HRESULT hr = view_->add_NavigationStarting(Callback<ICoreWebView2NavigationStartingEventHandler>(
      [this](ICoreWebView2*, ICoreWebView2NavigationStartingEventArgs* args) -> HRESULT {
        LPWSTR uri = nullptr; BOOL redirected = FALSE;
        if (FAILED(args->get_Uri(&uri)) || FAILED(args->get_IsRedirected(&redirected))) { Fault(); return S_OK; }
        const bool permitted = !closing_ && !document_admitted_ && !redirected && wcscmp(uri, owned_code::kDocument) == 0;
        CoTaskMemFree(uri); args->put_Cancel(!permitted);
        if (permitted) document_admitted_ = true;
        return S_OK;
      }).Get(), &token);
    if (FAILED(hr) || FAILED(view_->add_NewWindowRequested(
      Callback<ICoreWebView2NewWindowRequestedEventHandler>([](ICoreWebView2*, ICoreWebView2NewWindowRequestedEventArgs* args) -> HRESULT {
        return args->put_Handled(TRUE);
      }).Get(), &token)) || FAILED(view_->add_PermissionRequested(
      Callback<ICoreWebView2PermissionRequestedEventHandler>([](ICoreWebView2*, ICoreWebView2PermissionRequestedEventArgs* args) -> HRESULT {
        return args->put_State(COREWEBVIEW2_PERMISSION_STATE_DENY);
      }).Get(), &token))) { Fault(); return; }
    if (FAILED(view_->AddWebResourceRequestedFilter(L"*", COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL)) ||
        FAILED(view_->add_WebResourceRequested(Callback<ICoreWebView2WebResourceRequestedEventHandler>(
          [this](ICoreWebView2*, ICoreWebView2WebResourceRequestedEventArgs* args) -> HRESULT {
            ComPtr<ICoreWebView2WebResourceRequest> request;
            LPWSTR uri = nullptr; COREWEBVIEW2_WEB_RESOURCE_CONTEXT context{};
            if (FAILED(args->get_Request(&request)) || FAILED(request->get_Uri(&uri)) || FAILED(args->get_ResourceContext(&context))) { Fault(); return S_OK; }
            const bool owned = !closing_ && !document_served_ && context == COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT && wcscmp(uri, owned_code::kDocument) == 0;
            CoTaskMemFree(uri);
            const std::string body = owned ? html_ : "";
            ComPtr<IStream> stream;
            stream.Attach(SHCreateMemStream(reinterpret_cast<const BYTE*>(body.data()), static_cast<UINT>(body.size())));
            ComPtr<ICoreWebView2WebResourceResponse> response;
            if (!stream || FAILED(environment_->CreateWebResourceResponse(stream.Get(), owned ? 200 : 403,
                owned ? L"OK" : L"Blocked", L"Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store", &response)) ||
                FAILED(args->put_Response(response.Get()))) { Fault(); return S_OK; }
            if (owned) document_served_ = true;
            return S_OK;
          }).Get(), &token))) { Fault(); return; }
    if (FAILED(view_->add_WebMessageReceived(Callback<ICoreWebView2WebMessageReceivedEventHandler>(
      [this](ICoreWebView2*, ICoreWebView2WebMessageReceivedEventArgs* args) -> HRESULT {
        if (closing_) return S_OK;
        LPWSTR source = nullptr;
        if (FAILED(args->get_Source(&source))) { Fault(); return S_OK; }
        const bool original_document = source && wcscmp(source, owned_code::kDocument) == 0;
        CoTaskMemFree(source);
        if (!original_document) { Fault(); return S_OK; }
        LPWSTR encoded = nullptr;
        if (FAILED(args->get_WebMessageAsJson(&encoded))) { Fault(); return S_OK; }
        const std::string text = owned_code::Utf8(encoded); CoTaskMemFree(encoded);
        if (text.size() > 67584) { Fault(); return S_OK; }
        Json packet = Json::parse(text, nullptr, false);
        uint32_t id = 0;
        if (JsonStringEquals(packet, "kind", "effect")) {
          if (!JsonStringEquals(packet, "nonce", nonce_) || !JsonId(packet, &id) ||
              !packet.contains("ok") || !packet["ok"].is_boolean()) { Fault(); return S_OK; }
          if (!scripts_.erase(id)) { Fault(); return S_OK; }
          Emit(Kind::kReply, id, packet["ok"].get<bool>() ? "ok" : "refused");
          return S_OK;
        }
        if (!JsonStringEquals(packet, "nonce", nonce_) || !JsonId(packet, &id) ||
            !packet.contains("frame") || !owned_code::WireFrame(packet["frame"]) ||
            acks_.size() >= owned_code::kMaxQueued) { Fault(); return S_OK; }
        if (!id || id != ++message_id_ || id > owned_code::kMaxNativeFrames || !acks_.insert(id).second ||
            !Emit(Kind::kMessage, id, packet["frame"].dump())) Fault();
        return S_OK;
      }).Get(), &token))) { Fault(); return; }
    if (FAILED(view_->add_NavigationCompleted(Callback<ICoreWebView2NavigationCompletedEventHandler>(
      [this](ICoreWebView2*, ICoreWebView2NavigationCompletedEventArgs* args) -> HRESULT {
        BOOL success = FALSE;
        if (closing_) return S_OK;
        if (FAILED(args->get_IsSuccess(&success)) || !success || !document_served_) { Fault(); return S_OK; }
        Execute(L"typeof window.__ubOwnedReceive==='function'", 1, false, true);
        return S_OK;
      }).Get(), &token))) { Fault(); return; }
    const std::wstring bridge = L"(()=>{const pending=new Map();let id=0;window.__ubNativeAck=(n,ok)=>{const p=pending.get(n);if(!p)return;pending.delete(n);ok?p[0]():p[1](new Error('native_ack_refused'));};window.flutter_inappwebview={callHandler:(name,frame)=>{if(name!=='ub_owned_message'||pending.size>=50)throw new Error('native_bridge_refused');const n=++id;return new Promise((resolve,reject)=>{pending.set(n,[resolve,reject]);chrome.webview.postMessage({nonce:'" + owned_code::Wide(nonce_) + L"',id:n,frame});});}};})();";
    ++effects_;
    hr = view_->AddScriptToExecuteOnDocumentCreated(bridge.c_str(),
      Callback<ICoreWebView2AddScriptToExecuteOnDocumentCreatedCompletedHandler>(
        [this](HRESULT status, LPCWSTR) -> HRESULT {
          --effects_;
          if (FAILED(status)) Fault();
          else if (!closing_ && FAILED(view_->Navigate(owned_code::kDocument))) Fault();
          MaybeRetire(); return S_OK;
        }).Get());
    if (FAILED(hr)) { --effects_; Fault(); return; }

  }
  void Execute(const std::wstring& script, uint32_t id, bool reply, bool readiness = false) {
    if (closing_ || !view_) { if (id) Emit(Kind::kReply, id, "refused"); return; }
    ++effects_;
    HRESULT hr = view_->ExecuteScript(script.c_str(), Callback<ICoreWebView2ExecuteScriptCompletedHandler>(
      [this, id, reply, readiness](HRESULT status, LPCWSTR value) -> HRESULT {
        --effects_;
        if (FAILED(status)) { if (id) { scripts_.erase(id); Emit(Kind::kReply, id, "refused"); } Fault(); }
        else if (!closing_ && readiness) {
          if (!value || wcscmp(value, L"true") != 0) Fault();
          else { ready_ = true; Emit(Kind::kReady, id, nonce_); }
        } else if (reply) Emit(Kind::kReply, id, closing_ ? "refused" : "ok");
        MaybeRetire(); return S_OK;
      }).Get());
    if (FAILED(hr)) { --effects_; if (id) { scripts_.erase(id); Emit(Kind::kReply, id, "refused"); } Fault(); }
  }
  void Close() {
    closing_ = true; ready_ = false;
    // Original app must pin the native browser handle/birth/job membership
    // before normal teardown can erase the only capture opportunity.
    if (controller_ && browser_pid_ && !browser_admitted_) return;
    if (controller_) controller_->Close();
    MaybeRetire();
  }
  void MaybeRetire() {
    if (!closing_ || retired_ || opening_ || effects_ || unknown_browser_) return;
    if (controller_admitted_ && !browser_exited_) return;
    // Only physical collection exit can settle an abandoned host promise.
    for (uint32_t id : scripts_) Emit(Kind::kReply, id, "refused");
    scripts_.clear();
    // No controller was admitted, or the EXACT original environment reported
    // original browser collection exit. Cooperative JS/Close is never proof.
    view_.Reset(); controller_.Reset();
    if (environment5_) environment5_->remove_BrowserProcessExited(exit_token_);
    environment5_.Reset(); environment_.Reset(); acks_.clear();
    if (!Emit(Kind::kRetired, 0, nonce_)) return;
    retired_ = true; PostQuitMessage(0);
  }
  HANDLE input_, output_;
  std::string nonce_;
  std::wstring directory_;
  std::string html_;
  HWND window_ = nullptr;
  std::thread reader_;
  std::mutex queue_mutex_;
  std::deque<Frame> queue_;
  size_t queued_bytes_ = 0;
  std::atomic<bool> input_failed_{false}, reader_stopping_{false};
  bool started_ = false, opening_ = false, controller_admitted_ = false;
  bool browser_admitted_ = false, document_admitted_ = false, document_served_ = false;
  bool ready_ = false, closing_ = false, retired_ = false, faulted_ = false;
  bool unknown_browser_ = false, browser_exited_ = false;
  UINT32 browser_pid_ = 0;
  uint32_t effects_ = 0, commands_ = 0, message_id_ = 0;
  std::set<uint32_t> acks_, scripts_;
  ComPtr<ICoreWebView2Environment> environment_;
  ComPtr<ICoreWebView2Environment5> environment5_;
  ComPtr<ICoreWebView2Controller> controller_;
  ComPtr<ICoreWebView2> view_;
  EventRegistrationToken exit_token_{};
};
}  // namespace

int wmain(int argc, wchar_t** argv) {
  if (argc != 5) return 1;
  auto parse_handle = [](const wchar_t* value) -> HANDLE {
    wchar_t* end = nullptr; const unsigned long long integer = wcstoull(value, &end, 10);
    if (!integer || !end || *end) return nullptr;
    return reinterpret_cast<HANDLE>(static_cast<uintptr_t>(integer));
  };
  const HANDLE input = parse_handle(argv[1]), output = parse_handle(argv[2]);
  const std::string nonce = owned_code::Utf8(argv[3]);
  if (!input || !output || !owned_code::Nonce(nonce) || !argv[4][0] ||
      GetFileType(input) != FILE_TYPE_PIPE || GetFileType(output) != FILE_TYPE_PIPE) return 1;
  if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) return 1;
  Host host(input, output, nonce, argv[4]);
  const int result = host.Run();
  CoUninitialize(); return result;
}
