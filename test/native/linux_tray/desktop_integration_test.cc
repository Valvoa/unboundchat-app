// SPDX-License-Identifier: MIT
#include <gio/gio.h>
#include <functional>
#include "../../../linux/runner/desktop_integration.cc"

unsigned unavailable = 0;
static bool host = true;
static bool wrong_type = false;
static bool fail_query = false;
static unsigned queries = 0;
static bool hold_next = false;
static GDBusMethodInvocation* held = nullptr;
static void get_property(GDBusConnection*, const gchar*, const gchar*,
                         const gchar*, const gchar*, GVariant*,
                         GDBusMethodInvocation* invocation, gpointer) {
  ++queries;
  if (hold_next) {
    hold_next = false;
    held = G_DBUS_METHOD_INVOCATION(g_object_ref(invocation));
    return;
  }
  if (fail_query) {
    g_dbus_method_invocation_return_dbus_error(invocation,
        "org.freedesktop.DBus.Error.Failed", "fixture");
    return;
  }
  g_dbus_method_invocation_return_value(invocation, g_variant_new("(v)",
      wrong_type ? g_variant_new_string("invalid") : g_variant_new_boolean(host)));
}
static void spin_until(std::function<bool()> done) {
  auto deadline = g_get_monotonic_time() + 2500000;
  while (!done() && g_get_monotonic_time() < deadline) {
    while (g_main_context_iteration(nullptr, FALSE)) {}
    g_usleep(1000);
  }
  g_assert_true(done());
}
static void drain() {
  auto deadline = g_get_monotonic_time() + 100000;
  while (g_get_monotonic_time() < deadline) {
    while (g_main_context_iteration(nullptr, FALSE)) {}
    g_usleep(1000);
  }
}
int main() {
  g_autoptr(GTestDBus) bus = g_test_dbus_new(G_TEST_DBUS_NONE);
  g_test_dbus_up(bus);
  g_autoptr(GApplication) app = g_application_new("com.example.TrayTest", G_APPLICATION_NON_UNIQUE);
  g_assert_true(g_application_register(app, nullptr, nullptr));
  auto* connection = g_application_get_dbus_connection(app);
  g_autoptr(GDBusNodeInfo) info = g_dbus_node_info_new_for_xml(
      "<node><interface name='org.freedesktop.DBus.Properties'>"
      "<method name='Get'><arg type='s' direction='in'/>"
      "<arg type='s' direction='in'/><arg type='v' direction='out'/>"
      "</method></interface></node>", nullptr);
  const GDBusInterfaceVTable vtable = {get_property, nullptr, nullptr, {nullptr}};
  auto registration = g_dbus_connection_register_object(connection, "/StatusNotifierWatcher", info->interfaces[0], &vtable, nullptr, nullptr, nullptr);
  g_assert_cmpuint(registration, !=, 0);
  bool owned = false;
  auto owner = g_bus_own_name_on_connection(connection, kWatcher, G_BUS_NAME_OWNER_FLAGS_NONE,
      [](GDBusConnection*, const gchar*, gpointer data) { *static_cast<bool*>(data) = true; }, nullptr, &owned, nullptr);
  spin_until([&] { return owned; });
  auto* view = G_OBJECT(g_object_new(G_TYPE_OBJECT, nullptr));
  register_desktop_integration(view);
  drain();
  unavailable = 0;
  // Other hosts still registered: no restore notification.
  g_dbus_connection_emit_signal(connection, nullptr, "/StatusNotifierWatcher", kWatcher,
                                "StatusNotifierHostUnregistered", nullptr, nullptr);
  drain();
  g_assert_cmpuint(unavailable, ==, 0);
  // The watcher keeps its name when the last host leaves.
  host = false;
  g_dbus_connection_emit_signal(connection, nullptr, "/StatusNotifierWatcher", kWatcher,
                                "StatusNotifierHostUnregistered", nullptr, nullptr);
  g_print("Checking: last host removed while watcher remains owned\n");
  spin_until([] { return unavailable > 0; });
  g_assert_true(owned);
  // Property-only changes (including invalidation) also trigger a fresh query.
  unavailable = 0;
  const gchar* invalidated[] = {"IsStatusNotifierHostRegistered", nullptr};
  g_dbus_connection_emit_signal(connection, nullptr, "/StatusNotifierWatcher",
      "org.freedesktop.DBus.Properties", "PropertiesChanged",
      g_variant_new("(s@a{sv}@as)", kWatcher,
          g_variant_new_array(G_VARIANT_TYPE("{sv}"), nullptr, 0),
          g_variant_new_strv(invalidated, -1)), nullptr);
  spin_until([] { return unavailable > 0; });
  for (int mode = 0; mode < 3; ++mode) {
    host = mode == 0;
    wrong_type = mode == 1;
    fail_query = mode == 2;
    auto* call = G_OBJECT(g_object_new(G_TYPE_OBJECT, nullptr));
    handle_method(nullptr, call, nullptr);
    spin_until([&] { return g_object_get_data(call, "answer") != nullptr; });
    g_assert_cmpint(GPOINTER_TO_INT(g_object_get_data(call, "answer")), ==, mode == 0 ? 2 : 1);
    g_object_unref(call);
  }
  // Monitoring failures and timeout conservatively request restoration too.
  for (int mode = 0; mode < 3; ++mode) {
    unavailable = 0;
    wrong_type = mode == 0;
    fail_query = mode == 1;
    hold_next = mode == 2;
    g_dbus_connection_emit_signal(connection, nullptr, "/StatusNotifierWatcher", kWatcher,
                                  "StatusNotifierHostUnregistered", nullptr, nullptr);
    spin_until([] { return unavailable > 0; });
    if (held) {
      g_dbus_method_invocation_return_value(held, g_variant_new("(v)", g_variant_new_boolean(true)));
      g_clear_object(&held);
    }
  }
  wrong_type = fail_query = false;
  // A signal during an in-flight query must not be lost to an old success.
  unavailable = 0;
  hold_next = true;
  g_dbus_connection_emit_signal(connection, nullptr, "/StatusNotifierWatcher", kWatcher,
                                "StatusNotifierHostRegistered", nullptr, nullptr);
  spin_until([] { return held != nullptr; });
  g_dbus_connection_emit_signal(connection, nullptr, "/StatusNotifierWatcher", kWatcher,
                                "StatusNotifierHostUnregistered", nullptr, nullptr);
  drain();
  g_dbus_method_invocation_return_value(held, g_variant_new("(v)", g_variant_new_boolean(true)));
  g_clear_object(&held);
  spin_until([] { return unavailable > 0; });
  // Watcher ownership loss still restores; reappearance reattaches signals.
  unavailable = 0;
  g_bus_unown_name(owner);
  spin_until([] { return unavailable > 0; });
  owned = false;
  owner = g_bus_own_name_on_connection(connection, kWatcher, G_BUS_NAME_OWNER_FLAGS_NONE,
      [](GDBusConnection*, const gchar*, gpointer data) { *static_cast<bool*>(data) = true; }, nullptr, &owned, nullptr);
  spin_until([&] { return owned; });
  drain();
  // Destroy the view while a query is outstanding, then finish it late.
  hold_next = true;
  g_dbus_connection_emit_signal(connection, nullptr, "/StatusNotifierWatcher", kWatcher,
                                "StatusNotifierHostUnregistered", nullptr, nullptr);
  spin_until([] { return held != nullptr; });
  auto before = unavailable;
  g_object_unref(view);
  g_dbus_method_invocation_return_value(held, g_variant_new("(v)", g_variant_new_boolean(false)));
  g_clear_object(&held);
  g_dbus_connection_emit_signal(connection, nullptr, "/StatusNotifierWatcher", kWatcher,
                                "StatusNotifierHostUnregistered", nullptr, nullptr);
  drain();
  g_assert_cmpuint(unavailable, ==, before);
  g_bus_unown_name(owner);
  g_dbus_connection_unregister_object(connection, registration);
  // Process teardown closes the private test bus; no desktop bus is used.
  g_test_dbus_stop(bus);
  g_print("PASS: native tray host removal, properties, errors, timeout, stale replies, ownership and pending cleanup\n");
}
