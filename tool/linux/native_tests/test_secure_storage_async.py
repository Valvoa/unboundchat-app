#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Offline native scheduling/backend contracts; never opens the real keyring."""
import json
import os
from pathlib import Path
import shlex
import resource
import shutil
import subprocess
import tempfile

resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

ROOT = Path(__file__).resolve().parents[3]
BUILD = ROOT / "build" / "secure-storage-native-test"
BUILD.mkdir(parents=True, exist_ok=True)
ENV = {**os.environ, "TMPDIR": str(BUILD)}
flutter = shutil.which("flutter")
if flutter is None:
    raise SystemExit("Native secure-storage contract requires the pinned Flutter "
                     "SDK on PATH; run it through tool/build_linux.dart.")
FLUTTER = Path(flutter).resolve().parents[1]
ENGINE = FLUTTER / "bin/cache/artifacts/engine/linux-x64"
CONFIG = ROOT / ".dart_tool/package_config.json"
PACKAGE = next(p for p in json.loads(CONFIG.read_text())["packages"]
               if p["name"] == "flutter_secure_storage_linux")
from urllib.parse import unquote, urlparse
PLUGIN = Path(unquote(urlparse(PACKAGE["rootUri"]).path))
if not PLUGIN.is_absolute():
    PLUGIN = CONFIG.parent / PLUGIN
INCLUDES = PLUGIN / "linux/include"

# A deterministic backend validates ordering and failures without DBus, GTK
# windows, secret values, or the developer's real OS keyring.
FAKE = r'''
#include <json.hpp>
#include <map>
#include <string>
#include <stdexcept>
class SecretStorage {
 public:
  std::map<std::string, std::string> records;
  bool locked = false, unavailable = false, failed_write = false, malformed = false;
  void setLabel(const char*) {}
  void addAttribute(const char*, const char*) {}
  void Check() {
    if (locked) throw "KeyringLocked";
    if (unavailable) throw "KeyringUnavailable";
  }
  std::string getItem(const char* key) { Check(); return records[key]; }
  nlohmann::json readFromKeyring() {
    Check();
    if (malformed) return {{"bad", 1}};
    return records;
  }
  bool addItem(const char* key, const char* value) {
    Check(); if (failed_write) return false; records[key] = value; return true;
  }
  bool storeToKeyring(nlohmann::json rows) {
    Check(); if (failed_write) return false;
    records = rows.get<std::map<std::string, std::string>>(); return true;
  }
  bool deleteKeyring() { Check(); records.clear(); return true; }
};
'''
TEST = r'''
#include <atomic>
#include <cassert>
#include <chrono>
#include <thread>
#include <vector>
#include "linux/secure_storage/flutter_secure_storage_linux_plugin.cc"

int main() {
  const auto main_thread = std::this_thread::get_id();
  std::atomic<bool> release{false}, entered{false};
  int completed = 0, ticks = 0;
  std::vector<int> order;
  guint heartbeat = g_timeout_add(1, [](gpointer data) -> gboolean {
    ++*static_cast<int*>(data); return G_SOURCE_CONTINUE;
  }, &ticks);
  // A separate releaser makes the synchronous negative control terminate.
  std::thread releaser([&]() {
    while (!entered.load()) std::this_thread::yield();
    std::this_thread::sleep_for(std::chrono::milliseconds(40));
    release = true;
  });
  for (int i = 0; i < 32; ++i) {
    auto work = [&, i]() {
      if (i == 0) {
        entered = true;
        while (!release.load()) std::this_thread::yield();
      }
      order.push_back(i);
    };
    auto done = [&]() {
      assert(std::this_thread::get_id() == main_thread);
      ++completed;
    };
#ifdef SYNCHRONOUS_CONTROL
    work(); done();
#else
    queue.Submit(work, done);
#endif
  }
  while (completed < 32) g_main_context_iteration(nullptr, TRUE);
  releaser.join();
  g_source_remove(heartbeat);
  assert(ticks > 0 && "keyring work blocked the platform main context");
  for (int i = 0; i < 32; ++i) assert(order.at(i) == i);

  auto execute = [](const char* operation) {
    auto r = std::make_shared<Request>(nullptr);
    r->method = operation; r->key = "synthetic"; r->value = "fixture";
    Run(r); return r;
  };
  assert(execute("write")->error.empty());
  assert(execute("read")->value == "fixture");
  assert(execute("containsKey")->contains);
  assert(execute("readAll")->rows.size() == 1);
  assert(execute("delete")->error.empty());
  assert(!execute("containsKey")->contains);
  assert(execute("deleteAll")->error.empty());
  keyring.locked = true;
  for (auto op : {"read", "write", "readAll", "delete", "deleteAll", "containsKey"})
    assert(execute(op)->error == "KeyringLocked");
  keyring.locked = false; keyring.unavailable = true;
  for (auto op : {"read", "write", "readAll", "delete", "deleteAll", "containsKey"})
    assert(execute(op)->error == "KeyringUnavailable");
  keyring.unavailable = false; keyring.failed_write = true;
  assert(execute("write")->error == "StorageError");
  keyring.failed_write = false; keyring.malformed = true;
  assert(execute("readAll")->error == "StorageError");
}
'''

if shutil.which("pkg-config") is None:
    raise SystemExit("Native secure-storage contract requires pkg-config; run it "
                     "in localhost/unboundchat-linux-toolchain:24.04.")
if shutil.which("clang++") is None:
    raise SystemExit("Native secure-storage contract requires clang++; run it "
                     "in localhost/unboundchat-linux-toolchain:24.04.")
pkg_config = subprocess.run(
    ["pkg-config", "--cflags", "--libs", "gtk+-3.0", "libsecret-1"],
    capture_output=True, text=True)
if pkg_config.returncode != 0:
    raise SystemExit("Native secure-storage contract requires GTK 3 and libsecret "
                     "development files; run it in "
                     "localhost/unboundchat-linux-toolchain:24.04.\n" +
                     pkg_config.stderr)
flags = shlex.split(pkg_config.stdout)
cflags = shlex.split(subprocess.check_output(
    ["pkg-config", "--cflags", "gtk+-3.0", "libsecret-1"], text=True))
with tempfile.TemporaryDirectory(dir=BUILD) as temp:
    folder = Path(temp)
    (folder / "Secret.hpp").write_text(FAKE)
    source = folder / "test.cc"
    source.write_text(TEST)
    common = ["clang++", "-std=c++14", "-Wall", "-Werror", "-pthread",
              '-DAPPLICATION_ID="com.marko.unboundchat"',
              "-DFLUTTER_PLUGIN_IMPL", "-I", str(folder),
              "-I", str(ROOT), "-I", str(INCLUDES), "-I", str(ENGINE)]
    # Compile the real adapter against its real installed backend as well.
    subprocess.run(common[0:7] + ["-I", str(INCLUDES), "-I", str(ENGINE),
        "-fsyntax-only", str(ROOT / "linux/secure_storage/flutter_secure_storage_linux_plugin.cc")]
        + cflags, check=True, env=ENV)
    for control in (True, False):
        binary = folder / ("sync" if control else "async")
        command = common + ["-DUNBOUND_SECURE_STORAGE_TEST_BACKEND"] + (["-DSYNCHRONOUS_CONTROL"] if control else [])
        subprocess.run(command + [str(source), "-L", str(ENGINE),
            "-lflutter_linux_gtk", "-Wl,-rpath," + str(ENGINE),
            "-o", str(binary)] + flags, check=True, env=ENV)
        result = subprocess.run([str(binary)], capture_output=True, env=ENV,
                                timeout=10)
        if control:
            assert result.returncode != 0, "negative control failed to catch UI blocking"
        else:
            assert result.returncode == 0, result.stderr.decode()
subprocess.run(["python3", str(ROOT / "tool/linux_packaging/test_keyring_backend.py")],
               check=True, env=ENV)
print("All native secure-storage contracts passed (synchronous control failed as expected).")
