// SPDX-License-Identifier: MIT
#include <cassert>
#include <cstdint>
#include <string>
#include <vector>
#include <iostream>
using DWORD = unsigned long;
using UINT = unsigned;
using UINT_PTR = uintptr_t;
constexpr int CF_UNICODETEXT=1, CF_LOCALE=2, CF_TEXT=3, CF_OEMTEXT=4;
constexpr unsigned kExpiryMs=60000;
struct Memory { void* handle = this; void Transferred() { handle=nullptr; } };
struct Api {
  int fail_format=5, empty_calls=0, closes=0, arms=0;
  bool initial_failure=false, rollback_failure=false, close_failure=false;
  bool locked=false, secret=false, unrelated=true, zero_sequence=false;
  bool Open(void*) { locked=true; return true; }
  bool Empty() {
    assert(locked); ++empty_calls;
    if ((empty_calls==1 && initial_failure) ||
        (empty_calls==2 && rollback_failure)) return false;
    secret=false; unrelated=false; return true;
  }
  void* Put(int format, void* data) {
    assert(locked);
    if (format==fail_format) return nullptr;
    if (format==CF_UNICODETEXT) secret=true;
    return data;
  }
  DWORD Sequence() { assert(locked); return zero_sequence ? 0 : 12; }
  bool Close() { assert(locked); locked=false; ++closes; return !close_failure; }
  unsigned Now() { return 0; }
  UINT_PTR Arm(void*, UINT_PTR id, UINT) { ++arms; return id; }
};
struct Owner {
  Api* api_; void* owner_=this;
  bool transaction_=false, native_effect_=false, unknown_=false;
  std::string copy_; DWORD sequence_=0; unsigned deadline_=0;
  UINT_PTR timer_=0;
  bool StopTimer() { timer_=0; return true; }
  std::string Run() {
    Memory payload, ansi_payload, oem_payload, locale_payload, marker;
    int marker_format_=5;
    std::string nonce="synthetic", receipt;
    auto* copy=&receipt;
#include "production.inc"
};
int main() {
  for (int format : {CF_LOCALE, CF_TEXT, CF_OEMTEXT, 5}) {
    Api api; api.fail_format=format;
    Owner owner{&api};
    assert(owner.Run()=="unknown");
    assert(!api.secret && api.empty_calls==2 && api.closes==1 && api.arms==0);
    assert(owner.unknown_);
  }
  for (bool close_failure : {false,true}) {
    Api api; api.rollback_failure=!close_failure; api.close_failure=close_failure;
    Owner owner{&api};
    assert(owner.Run()=="unknown" && owner.unknown_);
    assert(api.empty_calls==2 && api.closes==1);
  }
  { Api api; api.initial_failure=true; Owner owner{&api};
    assert(owner.Run()=="unknown" && api.unrelated && api.empty_calls==1); }
  { Api api; api.fail_format=0; api.zero_sequence=true; Owner owner{&api};
    assert(owner.Run()=="unknown" && !api.secret); }
  { Api api; api.fail_format=0; Owner owner{&api};
    assert(owner.Run()=="copied" && api.secret && api.arms==1); }
  std::cout << "Clipboard publication regression: 9 cases passed\n";
}
