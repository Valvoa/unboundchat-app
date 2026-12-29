// SPDX-License-Identifier: MIT
// Linux adapter for flutter_secure_storage_linux 3.0.1 (BSD-3-Clause).
// Keep its channel, OS namespace, libsecret backend and JSON representation.
// libsecret's synchronous calls run on one FIFO worker, while Flutter values
// and responses stay on the platform thread. Native failure codes are fixed.
#include <flutter_secure_storage_linux/flutter_secure_storage_linux_plugin.h>
#ifdef UNBOUND_SECURE_STORAGE_TEST_BACKEND
#include <Secret.hpp>
#else
#include "Secret.hpp"
#endif
#include <flutter_linux/flutter_linux.h>
#include <cstring>
#include <memory>
#include <string>

#include "serial_task_queue.h"

struct _FlutterSecureStorageLinuxPlugin {
  GObject parent_instance;
};
G_DEFINE_TYPE(FlutterSecureStorageLinuxPlugin, flutter_secure_storage_linux_plugin,
              g_object_get_type())

static SecretStorage keyring;
static SerialTaskQueue queue;

struct Request {
  std::string method, key, value, error;
  nlohmann::json rows;
  bool contains = false;
  FlMethodCall* call;
  explicit Request(FlMethodCall* source)
      : call(source == nullptr ? nullptr : FL_METHOD_CALL(g_object_ref(source))) {}
  ~Request() { if (call != nullptr) g_object_unref(call); }
};

static void Run(const std::shared_ptr<Request>& request) {
  // Never pass backend exception text (which can contain private input) across
  // the platform channel. Dart owns structured failure diagnostics.
  try {
    const auto& method = request->method;
    if (method == "read") {
      request->value = keyring.getItem(request->key.c_str());
    } else if (method == "readAll") {
      request->rows = keyring.readFromKeyring();
      for (const auto& row : request->rows.items()) {
        // Validate on the worker, so corrupt records become channel errors.
        row.value().get<std::string>();
      }
    } else if (method == "containsKey") {
      request->contains = keyring.readFromKeyring().contains(request->key);
    } else if (method == "write") {
      if (!keyring.addItem(request->key.c_str(), request->value.c_str())) {
        request->error = "StorageError";
      }
    } else if (method == "delete") {
      // The upstream deleteItem catches errors. Preserve fail-closed reporting
      // by doing its same read/erase/store without that swallowing boundary.
      auto rows = keyring.readFromKeyring();
      if (!rows.is_null()) {
        rows.erase(request->key);
        if (!keyring.storeToKeyring(rows)) request->error = "StorageError";
      }
    } else if (method == "deleteAll") {
      if (!keyring.deleteKeyring()) request->error = "StorageError";
    }
  } catch (const gchar* error) {
    request->error = std::strcmp(error, "KeyringLocked") == 0
                         ? "KeyringLocked"
                         : std::strcmp(error, "KeyringUnavailable") == 0
                               ? "KeyringUnavailable" : "StorageError";
  } catch (const std::exception&) {
    request->error = "StorageError";
  }
}

static void Complete(const std::shared_ptr<Request>& request) {
  if (!request->error.empty()) {
    fl_method_call_respond_error(request->call, request->error.c_str(),
                                 "Secure storage unavailable", nullptr, nullptr);
    return;
  }
  g_autoptr(FlValue) result = nullptr;
  if (request->method == "read" && !request->value.empty()) {
    result = fl_value_new_string(request->value.c_str());
  } else if (request->method == "containsKey") {
    result = fl_value_new_bool(request->contains);
  } else if (request->method == "readAll") {
    result = fl_value_new_map();
    for (const auto& row : request->rows.items()) {
      fl_value_set_string_take(result, row.key().c_str(),
          fl_value_new_string(row.value().get<std::string>().c_str()));
    }
  }
  fl_method_call_respond_success(request->call, result, nullptr);
}

static void Handle(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const std::string method = fl_method_call_get_name(call);
  if (method != "read" && method != "readAll" && method != "containsKey" &&
      method != "write" && method != "delete" && method != "deleteAll") {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  FlValue* args = fl_method_call_get_args(call);
  if (fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    fl_method_call_respond_error(call, "Bad arguments", "Expected map",
                                 nullptr, nullptr);
    return;
  }
  FlValue* key = fl_value_lookup_string(args, "key");
  FlValue* value = fl_value_lookup_string(args, "value");
  const bool needs_key = method == "read" || method == "write" ||
                         method == "delete" || method == "containsKey";
  if ((needs_key && (!key || fl_value_get_type(key) != FL_VALUE_TYPE_STRING)) ||
      (method == "write" &&
       (!value || fl_value_get_type(value) != FL_VALUE_TYPE_STRING))) {
    fl_method_call_respond_error(call, "Bad arguments", "Expected key/value",
                                 nullptr, nullptr);
    return;
  }
  auto request = std::make_shared<Request>(call);
  request->method = method;
  if (needs_key) request->key = fl_value_get_string(key);
  if (method == "write") request->value = fl_value_get_string(value);
  queue.Submit([request]() { Run(request); },
               [request]() { Complete(request); });
}

static void flutter_secure_storage_linux_plugin_class_init(
    FlutterSecureStorageLinuxPluginClass*) {}
static void flutter_secure_storage_linux_plugin_init(
    FlutterSecureStorageLinuxPlugin*) {}

void flutter_secure_storage_linux_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  g_autofree gchar* label =
      g_strdup_printf("%s/FlutterSecureStorage", APPLICATION_ID);
  g_autofree gchar* account = g_strdup_printf("%s.secureStorage", APPLICATION_ID);
  keyring.setLabel(label);
  keyring.addAttribute("account", account);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar),
      "plugins.it_nomads.com/flutter_secure_storage", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, Handle, nullptr, nullptr);
}
