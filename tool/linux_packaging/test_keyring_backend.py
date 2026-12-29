# SPDX-License-Identifier: MIT
"""Exercise the shipped libsecret backend with a deterministic, offline OS shim.

No DBus connection, installed app, browser, or real keyring is ever opened.
"""
from pathlib import Path
import resource
import shutil
import subprocess
import tempfile
import unittest

resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

ROOT = Path(__file__).resolve().parents[2]
INCLUDES = ROOT / ('linux/flutter/ephemeral/.plugin_symlinks/'
                   'flutter_secure_storage_linux/linux/include')

SECRET_SHIM = r'''
#pragma once
#include <cstdlib>
#include <cstring>
#include <cassert>
#include <string>
#include <map>
using gchar = char;
using gint = int;
struct GHashTable { std::string account; };
struct GError {};
struct GList {};
struct SecretService {};
struct SecretCollection {};
enum SecretServiceFlags { SECRET_SERVICE_OPEN_SESSION=1,
                          SECRET_SERVICE_LOAD_COLLECTIONS=2 };
enum SecretCollectionFlags { SECRET_COLLECTION_NONE };
enum { SECRET_SCHEMA_NONE=0, SECRET_SCHEMA_DONT_MATCH_NAME=2,
       SECRET_SCHEMA_ATTRIBUTE_STRING=0 };
struct SecretSchema {
  const char* name; int flags;
  struct { const char* name; int type; } attributes[32];
};
#define SECRET_COLLECTION_DEFAULT "default"
#define _GLIB_CLEANUP(f)
#define g_autoptr(T) T*
inline bool available=true, has_collection=true, locked=false;
inline bool lookup_error=false, unlock_succeeds=false;
inline int lookups=0;
inline bool check_namespace=false;
inline std::string expected_schema="default", expected_label;
inline std::map<std::pair<std::string, std::string>, std::string> records;
inline auto find_record(const SecretSchema* schema, GHashTable* attributes) {
  for (auto it = records.begin(); it != records.end(); ++it) {
    if (it->first.second == attributes->account &&
        ((schema->flags & SECRET_SCHEMA_DONT_MATCH_NAME) ||
         it->first.first == schema->name)) return it;
  }
  return records.end();
}
inline void check_schema(const SecretSchema* schema) {
  if (check_namespace) {
    assert(std::string(schema->name) == expected_schema);
    assert(schema->flags == SECRET_SCHEMA_DONT_MATCH_NAME);
    assert(std::string(schema->attributes[0].name) == "account");
    assert(schema->attributes[0].type == SECRET_SCHEMA_ATTRIBUTE_STRING);
  }
}
inline SecretService service;
inline SecretCollection collection;
inline SecretService* secret_service_get_sync(SecretServiceFlags, void*, GError**) {
  return available ? &service : nullptr;
}
inline SecretCollection* secret_collection_for_alias_sync(
    SecretService*, const char*, SecretCollectionFlags, void*, GError** err) {
  if (lookup_error) *err = new GError;
  return has_collection && !lookup_error ? &collection : nullptr;
}
inline bool secret_collection_get_locked(SecretCollection*) { return locked; }
inline GList* g_list_append(void*, void*) { return nullptr; }
inline void g_list_free(GList*) {}
inline void g_object_unref(void*) {}
inline void* g_object_ref(void* p) { return p; }
inline void g_list_free_full(GList*, void (*)(void*)) {}
inline int secret_service_unlock_sync(SecretService*, GList*, void*, GList**, GError**) {
  return unlock_succeeds ? 1 : 0;
}
inline void secret_password_free(char* p) { free(p); }
inline char* secret_password_lookupv_sync(const SecretSchema* schema, GHashTable* attributes, void*, GError**) {
  check_schema(schema);
  ++lookups;
  auto it = find_record(schema, attributes);
  return it == records.end() ? nullptr : strdup(it->second.c_str());
}
inline bool secret_password_storev_sync(const SecretSchema* schema, GHashTable* attributes, const char*,
                                      const char* label, const char* value, void*, GError**) {
  check_schema(schema);
  if (check_namespace) {
    assert(std::string(label) == expected_label);
    auto it = find_record(schema, attributes);
    if (it != records.end()) it->second = value;
    else records[{schema->name, attributes->account}] = value;
  }
  has_collection = true; return true;
}
'''

TEST = r'''
#include <cassert>
#include <iostream>
#include "linux/secure_storage/Secret.hpp"
int main(int argc, char** argv) {
  assert(argc == 2);
  const std::string scenario = argv[1];
  SecretStorage store;
  if (scenario == "namespace" || scenario == "custom_namespace" ||
      scenario == "legacy_namespace") {
    check_namespace = true;
    // Match plugin initialization, including freeing its temporary label.
    expected_schema = scenario == "custom_namespace" ? std::string(128, 'n') : "default";
    const std::string account = "com.marko.unboundchat.secureStorage";
    const std::string old_schema = scenario == "legacy_namespace" ? "*" : expected_schema;
    records[{old_schema, account}] = R"({"synthetic":"existing-fixture"})";
    records[{old_schema, "other.application"}] = R"({"private":"other-fixture"})";
    SecretStorage namespaced(expected_schema.c_str());
    namespaced.addAttribute("account", "com.marko.unboundchat.secureStorage");
    for (const std::string label : {std::string("short"),
             std::string("com.marko.unboundchat/FlutterSecureStorage"),
             std::string(4096, 'x'), std::string("renamed")}) {
      expected_label = label;
      {
        std::string temporary_label = label;
        namespaced.setLabel(temporary_label.c_str());
      }
      assert(std::string(namespaced.getLabel()) == expected_label);
      assert(namespaced.getItem("synthetic") == "existing-fixture");
      assert(namespaced.addItem("new", "new-fixture"));
      assert(namespaced.getItem("new") == "new-fixture");
      assert(namespaced.getItem("synthetic") == "existing-fixture");
      assert(namespaced.getItem("private").empty());
      assert(records.size() == 2); // Update the legacy record; never duplicate it.
    }
    assert(namespaced.deleteKeyring());
    assert(namespaced.getItem("synthetic").empty());
    assert(records.at({old_schema, "other.application"}) ==
           R"({"private":"other-fixture"})");
  } else if (scenario == "fresh") {
    has_collection = false;
    assert(store.getItem("synthetic").empty());
    assert(!has_collection); // Read-only probes must not create a collection.
    assert(store.addItem("synthetic", "fixture"));
    assert(has_collection); // libsecret creates it on the first secure write.
  } else {
    if (scenario == "missing_service") available = false;
    if (scenario == "collection_error") lookup_error = true;
    if (scenario == "locked" || scenario == "unlocked") locked = true;
    if (scenario == "unlocked") unlock_succeeds = true;
    try {
      assert(store.getItem("synthetic").empty());
      assert(scenario == "unlocked" || scenario == "normal");
    } catch (const char* error) {
      assert(scenario != "unlocked" && scenario != "normal");
      assert(std::string(error) == (scenario == "locked"
          ? "KeyringLocked" : "KeyringUnavailable"));
      assert(lookups == 0);
    }
  }
  std::cout << scenario << ": PASS\n";
}
'''


class KeyringBackendTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build = ROOT / 'build/test'
        build.mkdir(parents=True, exist_ok=True)
        cls.temporary = tempfile.TemporaryDirectory(dir=build, prefix='keyring-')
        folder = Path(cls.temporary.name)
        (folder / 'libsecret').mkdir()
        (folder / 'libsecret/secret.h').write_text(SECRET_SHIM)
        (folder / 'FHashTable.hpp').write_text(
            '#include <libsecret/secret.h>\n'
            'class FHashTable { GHashTable attributes; public: '
            'GHashTable* getGHashTable() { return &attributes; } '
            'void insert(const char* key, const char* value) { '
            'if (std::string(key) == "account") attributes.account = value; } };\n')
        source = folder / 'test.cc'
        source.write_text(TEST)
        cls.binary = folder / 'test'
        compiler = shutil.which('clang++') or shutil.which('g++')
        if compiler is None:
            raise RuntimeError('Keyring backend contracts require clang++ or g++.')
        subprocess.run([compiler, '-std=c++17', '-I', str(folder), '-I', str(ROOT),
                        '-I', str(INCLUDES), str(source), '-o', str(cls.binary)],
                       check=True, capture_output=True)

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    def test_backend_without_desktop_state(self):
        for scenario in ('fresh', 'missing_service', 'collection_error',
                         'locked', 'unlocked', 'normal', 'namespace',
                         'custom_namespace', 'legacy_namespace'):
            with self.subTest(scenario=scenario):
                result = subprocess.run([str(self.binary), scenario],
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == '__main__':
    unittest.main()
