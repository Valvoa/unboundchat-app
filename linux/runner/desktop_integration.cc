// SPDX-License-Identifier: MIT
#include "desktop_integration.h"

#include <dlfcn.h>
#include <gio/gio.h>

#include <memory>

namespace {
constexpr char kWatcher[] = "org.kde.StatusNotifierWatcher";

void respond_available(FlMethodCall* call, gboolean available) {
  g_autoptr(FlValue) value = fl_value_new_bool(available);
  fl_method_call_respond_success(call, value, nullptr);
}

// The audioplayers plugin builds `playbin` and throws a C++ exception through
// a GLib callback when it cannot, which aborts the process. Probe the exact
// call it makes, in this process and against the same registry, so Dart can
// refuse to build a player instead. `gst_element_factory_find` is not enough:
// it reads the registry cache, which can list a plugin that no longer loads.
//
// libgstreamer is opened at runtime rather than linked, so the runner adds no
// load-time dependency of its own. A missing or unusable library becomes a
// probe failure that Dart treats as "no audio", never an abort. The handle is
// never closed: GStreamer cannot be unloaded after gst_init.
using GstInitCheck = gboolean (*)(int*, char***, GError**);
using GstElementFactoryMake = gpointer (*)(const gchar*, const gchar*);
using GstObjectRefSink = gpointer (*)(gpointer);
using GstObjectUnref = void (*)(gpointer);

void respond_audio_probe_failed(FlMethodCall* call, const gchar* stage) {
  // Dart owns the content-free diagnostic; only a stable stage token crosses.
  fl_method_call_respond_error(call, "probe_failed", stage, nullptr, nullptr);
}

void handle_audio_backend_available(FlMethodCall* call) {
  void* gstreamer = dlopen("libgstreamer-1.0.so.0", RTLD_NOW | RTLD_LOCAL);
  if (gstreamer == nullptr) {
    respond_audio_probe_failed(call, "library_missing");
    return;
  }
  auto init_check =
      reinterpret_cast<GstInitCheck>(dlsym(gstreamer, "gst_init_check"));
  auto factory_make = reinterpret_cast<GstElementFactoryMake>(
      dlsym(gstreamer, "gst_element_factory_make"));
  auto ref_sink =
      reinterpret_cast<GstObjectRefSink>(dlsym(gstreamer, "gst_object_ref_sink"));
  auto unref =
      reinterpret_cast<GstObjectUnref>(dlsym(gstreamer, "gst_object_unref"));
  if (init_check == nullptr || factory_make == nullptr ||
      ref_sink == nullptr || unref == nullptr) {
    respond_audio_probe_failed(call, "symbol_missing");
    return;
  }
  g_autoptr(GError) error = nullptr;
  if (!init_check(nullptr, nullptr, &error)) {
    respond_audio_probe_failed(call, "init_failed");
    return;
  }
  gpointer playbin = factory_make("playbin", nullptr);
  if (playbin == nullptr) {
    respond_available(call, FALSE);
    return;
  }
  // The new element is floating; sink it so the release is unambiguous.
  unref(ref_sink(playbin));
  respond_available(call, TRUE);
}

void host_checked(GObject* source, GAsyncResult* result, gpointer user_data) {
  g_autoptr(FlMethodCall) call = FL_METHOD_CALL(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source), result, &error);
  gboolean available = FALSE;
  if (reply != nullptr) {
    g_autoptr(GVariant) value = nullptr;
    g_variant_get(reply, "(v)", &value);
    if (g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN)) {
      available = g_variant_get_boolean(value);
    }
  }
  respond_available(call, available);
}

void handle_method(FlMethodChannel* channel, FlMethodCall* call,
                   gpointer user_data) {
  if (g_strcmp0(fl_method_call_get_name(call), "audioBackendAvailable") == 0) {
    handle_audio_backend_available(call);
    return;
  }
  if (g_strcmp0(fl_method_call_get_name(call), "isTrayAvailable") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  GDBusConnection* connection = g_application_get_dbus_connection(
      g_application_get_default());
  if (connection == nullptr) {
    respond_available(call, FALSE);
    return;
  }
  g_dbus_connection_call(
      connection, kWatcher, "/StatusNotifierWatcher",
      "org.freedesktop.DBus.Properties", "Get",
      g_variant_new("(ss)", kWatcher, "IsStatusNotifierHostRegistered"),
      G_VARIANT_TYPE("(v)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 1000, nullptr,
      host_checked, g_object_ref(call));
}

// The view owns the subscriptions; pending queries retain only this state.
struct TrayWatch : std::enable_shared_from_this<TrayWatch> {
  explicit TrayWatch(FlMethodChannel* value)
      : channel(FL_METHOD_CHANNEL(g_object_ref(value))),
        cancellable(g_cancellable_new()) {}
  ~TrayWatch() {
    g_clear_object(&connection);
    g_object_unref(cancellable);
    g_object_unref(channel);
  }

  FlMethodChannel* channel;
  GCancellable* cancellable;
  GDBusConnection* connection = nullptr;
  guint watch = 0;
  guint host_signals = 0;
  guint property_signals = 0;
  guint64 generation = 0;
  bool active = true;
  bool pending = false;
};

void notify_unavailable(TrayWatch* state) {
  // Dart's showWindow owns the exported operation/failure diagnostics.
  fl_method_channel_invoke_method(state->channel, "onTrayUnavailable", nullptr,
                                 nullptr, nullptr, nullptr);
}

void recheck_host(TrayWatch* state);

struct HostCheck {
  std::shared_ptr<TrayWatch> state;
  guint64 generation;
};

void availability_checked(GObject* source, GAsyncResult* result,
                         gpointer user_data) {
  std::unique_ptr<HostCheck> check(static_cast<HostCheck*>(user_data));
  auto* state = check->state.get();
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source), result, &error);
  state->pending = false;
  if (!state->active) return;
  // A later signal or owner change supersedes this reply. Coalesce bursts
  // without allowing an old success to mask the disappearance of a host.
  if (state->generation != check->generation) {
    recheck_host(state);
    return;
  }
  gboolean available = FALSE;
  if (reply != nullptr) {
    g_autoptr(GVariant) value = nullptr;
    g_variant_get(reply, "(v)", &value);
    if (g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN)) {
      available = g_variant_get_boolean(value);
    }
  }
  if (!available) notify_unavailable(state);
}

void recheck_host(TrayWatch* state) {
  if (state->pending || state->connection == nullptr) return;
  state->pending = true;
  g_dbus_connection_call(
      state->connection, kWatcher, "/StatusNotifierWatcher",
      "org.freedesktop.DBus.Properties", "Get",
      g_variant_new("(ss)", kWatcher, "IsStatusNotifierHostRegistered"),
      G_VARIANT_TYPE("(v)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 1000,
      state->cancellable, availability_checked,
      new HostCheck{state->shared_from_this(), state->generation});
}

void host_changed(GDBusConnection* connection, const gchar* sender,
                  const gchar* path, const gchar* interface,
                  const gchar* signal, GVariant* parameters, gpointer user_data) {
  auto* state = static_cast<TrayWatch*>(user_data);
  if (g_strcmp0(interface, kWatcher) == 0 &&
      g_strcmp0(signal, "StatusNotifierHostRegistered") != 0 &&
      g_strcmp0(signal, "StatusNotifierHostUnregistered") != 0) {
    return;
  }
  ++state->generation;
  recheck_host(state);
}

void clear_subscriptions(TrayWatch* state) {
  ++state->generation;
  if (state->connection == nullptr) return;
  g_dbus_connection_signal_unsubscribe(state->connection, state->host_signals);
  g_dbus_connection_signal_unsubscribe(state->connection,
                                       state->property_signals);
  g_clear_object(&state->connection);
}

void watcher_appeared(GDBusConnection* connection, const gchar* name,
                      const gchar* owner, gpointer user_data) {
  auto* state = static_cast<TrayWatch*>(user_data);
  clear_subscriptions(state);
  state->connection = G_DBUS_CONNECTION(g_object_ref(connection));
  state->host_signals = g_dbus_connection_signal_subscribe(
      connection, owner, kWatcher, nullptr, "/StatusNotifierWatcher", nullptr,
      G_DBUS_SIGNAL_FLAGS_NONE, host_changed, state, nullptr);
  state->property_signals = g_dbus_connection_signal_subscribe(
      connection, owner, "org.freedesktop.DBus.Properties", "PropertiesChanged",
      "/StatusNotifierWatcher", kWatcher, G_DBUS_SIGNAL_FLAGS_NONE,
      host_changed, state, nullptr);
  recheck_host(state);
}

void watcher_lost(GDBusConnection* connection, const gchar* name,
                  gpointer user_data) {
  auto* state = static_cast<TrayWatch*>(user_data);
  clear_subscriptions(state);
  notify_unavailable(state);
}

void release_watch(gpointer user_data) {
  std::unique_ptr<std::shared_ptr<TrayWatch>> owner(
      static_cast<std::shared_ptr<TrayWatch>*>(user_data));
  auto* state = owner->get();
  state->active = false;
  g_bus_unwatch_name(state->watch);
  clear_subscriptions(state);
  g_cancellable_cancel(state->cancellable);
}
}  // namespace

void register_desktop_integration(FlView* view) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "com.marko.unboundchat/desktop", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, handle_method, nullptr,
                                            nullptr);
  auto state = std::make_shared<TrayWatch>(channel);
  state->watch = g_bus_watch_name(
      G_BUS_TYPE_SESSION, kWatcher, G_BUS_NAME_WATCHER_FLAGS_NONE, watcher_appeared,
      watcher_lost, state.get(), nullptr);
  g_object_set_data_full(G_OBJECT(view), "unboundchat-tray-watch",
                        new std::shared_ptr<TrayWatch>(state), release_watch);
}
