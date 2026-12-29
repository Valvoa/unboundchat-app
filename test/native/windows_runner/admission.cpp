// SPDX-License-Identifier: MIT
#include <atomic>
#include <cassert>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cwctype>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <regex>
#include <string>
#include <thread>
#include <vector>
#define APIENTRY
#define _In_
#define _In_opt_
using DWORD=unsigned long;
using ULONGLONG=unsigned long long;
using HANDLE=void*;
using HINSTANCE=void*;
using HWND=void*;
using WPARAM=uintptr_t;
using LPARAM=intptr_t;
using DWORD_PTR=uintptr_t;
constexpr bool FALSE=false;
constexpr DWORD ERROR_SUCCESS=0, ERROR_TIMEOUT=1460;
thread_local DWORD native_error=0;
void SetLastError(DWORD error) { native_error=error; }
DWORD GetLastError() { return native_error; }
constexpr DWORD WAIT_OBJECT_0=0, WAIT_ABANDONED=128, WAIT_TIMEOUT=258;
constexpr int ATTACH_PARENT_PROCESS=0, COINIT_APARTMENTTHREADED=0;
constexpr int SW_SHOW=1, SW_RESTORE=2, WM_USER=1024, WM_COPYDATA=74;
constexpr int SMTO_ABORTIFHUNG=2, SMTO_BLOCK=1;
struct MSG {};
struct COPYDATASTRUCT { uintptr_t dwData; DWORD cbData; void* lpData; };
namespace {
std::mutex lock;
struct Mutex { std::thread::id owner; };
std::map<std::wstring,std::unique_ptr<Mutex>> mutexes;
struct Window { std::wstring identity; bool visible=false, iconic=true; };
std::vector<std::unique_ptr<Window>> windows;
std::atomic<bool> quit=false;
std::atomic<int> creates=0, forwards=0, shows=0, restores=0, foregrounds=0;
std::atomic<int> discoverers=0, ready=0;
bool fail_open=false, fail_send=false;
DWORD send_error=ERROR_TIMEOUT;
thread_local bool bypass=false;
thread_local ULONGLONG ticks=0;
thread_local std::wstring path=L"C:\\install-a\\app.exe";
}
bool AttachConsole(int) { return true; }
bool IsDebuggerPresent() { return false; }
void CreateAndAttachConsole() {}
DWORD GetEnvironmentVariableW(const wchar_t*, wchar_t* output, DWORD) {
  if (bypass) { output[0]=L'1'; return 1; } return 0;
}
DWORD GetModuleFileNameW(void*,wchar_t* output,DWORD capacity) {
  assert(path.size()<capacity); path.copy(output,path.size()); return path.size();
}
HANDLE CreateMutexW(void*,bool,const wchar_t* name) {
  if (fail_open) return nullptr;
  std::lock_guard<std::mutex> guard(lock);
  auto& item=mutexes[name]; if (!item) item=std::make_unique<Mutex>();
  return item.get();
}
DWORD WaitForSingleObject(HANDLE handle,DWORD) {
  std::lock_guard<std::mutex> guard(lock);
  auto* item=static_cast<Mutex*>(handle);
  if (item->owner==std::thread::id()) {
    item->owner=std::this_thread::get_id(); return WAIT_OBJECT_0;
  }
  return WAIT_TIMEOUT;
}
bool ReleaseMutex(HANDLE handle) {
  std::lock_guard<std::mutex> guard(lock);
  auto* item=static_cast<Mutex*>(handle);
  assert(item->owner==std::this_thread::get_id()); item->owner={}; return true;
}
bool CloseHandle(HANDLE) { return true; }
ULONGLONG GetTickCount64() { return ticks; }
void Sleep(DWORD ms) { ticks+=ms*20; std::this_thread::sleep_for(std::chrono::milliseconds(1)); }
HWND FindWindow(const wchar_t*,const wchar_t*) {
  // Pin the old cold-launch race: both discover before either creates a HWND.
  ++discoverers;
  while (discoverers<2) std::this_thread::yield();
  return nullptr;
}
HWND FindWindowExW(HWND,HWND after,const wchar_t*,const wchar_t*) {
  std::lock_guard<std::mutex> guard(lock);
  bool next=!after;
  for (auto& window: windows) {
    if (next) return window.get();
    if (window.get()==after) next=true;
  }
  return nullptr;
}
HANDLE GetPropW(HWND hwnd,const wchar_t* identity) {
  std::lock_guard<std::mutex> guard(lock);
  return static_cast<Window*>(hwnd)->identity==identity ? hwnd : nullptr;
}
bool SetPropW(HWND hwnd,const wchar_t* identity,HANDLE) {
  std::lock_guard<std::mutex> guard(lock);
  static_cast<Window*>(hwnd)->identity=identity; ++ready; return true;
}
bool IsWindowVisible(HWND hwnd) { return static_cast<Window*>(hwnd)->visible; }
bool IsIconic(HWND hwnd) { return static_cast<Window*>(hwnd)->iconic; }
void ShowWindow(HWND hwnd,int mode) {
  auto* window=static_cast<Window*>(hwnd);
  if (mode==SW_SHOW) { ++shows; window->visible=true; }
  if (mode==SW_RESTORE) { ++restores; window->iconic=false; }
}
void ShowWindowAsync(HWND hwnd,int mode) { ShowWindow(hwnd,mode); }
void SetForegroundWindow(HWND) { ++foregrounds; }
void SendAppLink(HWND) { ++forwards; }
int SendMessageTimeoutW(HWND hwnd,int message,WPARAM sender,LPARAM payload,
                       int flags,int timeout,DWORD_PTR*) {
  assert(message==WM_COPYDATA && sender==reinterpret_cast<WPARAM>(hwnd));
  assert(flags==(SMTO_ABORTIFHUNG|SMTO_BLOCK) && timeout==2000);
  auto* data=reinterpret_cast<COPYDATASTRUCT*>(payload);
  assert(data->dwData==WM_USER+2 && data->cbData==24);
  assert(std::string(static_cast<char*>(data->lpData))=="unboundchat://synthetic");
  if (fail_send) { SetLastError(send_error); return 0; }
  ++forwards; return 1;
}
void CoInitializeEx(void*,int) {}
void CoUninitialize() {}
int GetMessage(MSG*,void*,int,int) {
  while (!quit) std::this_thread::sleep_for(std::chrono::milliseconds(1));
  return 0;
}
void TranslateMessage(MSG*) {}
void DispatchMessage(MSG*) {}
std::vector<std::string> GetCommandLineArguments() { return {"unboundchat://synthetic"}; }
namespace flutter {
struct DartProject {
  explicit DartProject(const wchar_t*) {}
  void set_dart_entrypoint_arguments(std::vector<std::string>) {}
};
}
struct Win32Window { struct Point { Point(int,int) {} }; struct Size { Size(int,int) {} }; };
struct FlutterWindow {
  HWND hwnd=nullptr;
  explicit FlutterWindow(const flutter::DartProject&) {}
  bool Create(const wchar_t*,Win32Window::Point,Win32Window::Size) {
    ++creates;
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
    std::lock_guard<std::mutex> guard(lock);
    windows.push_back(std::make_unique<Window>()); hwnd=windows.back().get(); return true;
  }
  void SetQuitOnClose(bool) {}
  HWND GetHandle() { return hwnd; }
};
#include "production.inc"
int Launch() { return wWinMain(nullptr,nullptr,nullptr,0); }
void Reset() {
  windows.clear(); mutexes.clear(); creates=0; forwards=0; shows=0;
  restores=0; foregrounds=0; quit=false; discoverers=0; ready=0; ticks=0;
}
int main() {
  int first=-1, second=-1;
  std::thread a([&] { first=Launch(); });
  std::thread b([&] { second=Launch(); });
  const auto deadline=std::chrono::steady_clock::now()+std::chrono::seconds(2);
  while (forwards==0 && creates<2 && std::chrono::steady_clock::now()<deadline)
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  quit=true; a.join(); b.join();
  assert(first==0 && second==0 && creates==1 && forwards==1);
  assert(shows==1 && restores==1 && foregrounds==1);
  Reset(); quit=true;
  bypass=true; assert(Launch()==0 && creates==1 && mutexes.empty()); bypass=false;
  Reset(); quit=true; fail_open=true;
  assert(Launch()==EXIT_FAILURE && creates==0); fail_open=false;
  Reset();
  std::thread owner([&] { first=Launch(); });
  while (ready==0) std::this_thread::yield();
  fail_send=true;
  assert(Launch()==EXIT_FAILURE && creates==1 && forwards==0);
  send_error=ERROR_SUCCESS;
  assert(Launch()==EXIT_FAILURE && creates==1 && forwards==0);
  fail_send=false; quit=true; owner.join();
  Reset(); quit=true;
  uint64_t hash=14695981039346656037ULL;
  for (wchar_t ch: path) { hash^=static_cast<uint64_t>(std::towlower(ch)); hash*=1099511628211ULL; }
  auto name=L"Local\\UnboundChat.Instance."+std::to_wstring(hash);
  HANDLE held=CreateMutexW(nullptr,FALSE,name.c_str());
  assert(WaitForSingleObject(held,0)==WAIT_OBJECT_0);
  std::thread waiting([&] { second=Launch(); }); waiting.join();
  assert(second==EXIT_FAILURE && creates==0);
  std::thread other([&] { path=L"C:\\install-b\\app.exe"; second=Launch(); }); other.join();
  assert(second==EXIT_SUCCESS && creates==1);
  assert(ReleaseMutex(held));
  std::cout << "Instance admission regression: 7 cases passed\n";
}
