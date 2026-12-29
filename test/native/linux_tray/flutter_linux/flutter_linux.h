// SPDX-License-Identifier: MIT
#pragma once
#include <gio/gio.h>
using FlMethodCall = GObject;
using FlMethodChannel = GObject;
using FlView = GObject;
using FlStandardMethodCodec = GObject;
using FlValue = GVariant;
#define FL_METHOD_CALL(x) G_OBJECT(x)
#define FL_METHOD_CHANNEL(x) G_OBJECT(x)
#define FL_METHOD_CODEC(x) (x)
G_DEFINE_AUTOPTR_CLEANUP_FUNC(FlMethodCall, g_object_unref)
G_DEFINE_AUTOPTR_CLEANUP_FUNC(FlMethodChannel, g_object_unref)
G_DEFINE_AUTOPTR_CLEANUP_FUNC(FlStandardMethodCodec, g_object_unref)
G_DEFINE_AUTOPTR_CLEANUP_FUNC(FlValue, g_variant_unref)
extern unsigned unavailable;
inline FlValue* fl_value_new_bool(gboolean value) { return g_variant_ref_sink(g_variant_new_boolean(value)); }
inline void fl_method_call_respond_success(FlMethodCall* call, FlValue* value, void*) {
  g_object_set_data(call, "answer", GINT_TO_POINTER(g_variant_get_boolean(value) ? 2 : 1));
}
inline const char* fl_method_call_get_name(FlMethodCall*) { return "isTrayAvailable"; }
inline void fl_method_call_respond_not_implemented(FlMethodCall*, void*) {}
inline void fl_method_channel_invoke_method(FlMethodChannel*, const char* method, void*, void*, void*, void*) {
  g_assert_cmpstr(method, ==, "onTrayUnavailable");
  ++unavailable;
}
inline FlStandardMethodCodec* fl_standard_method_codec_new() { return G_OBJECT(g_object_new(G_TYPE_OBJECT, nullptr)); }
inline GObject* fl_view_get_engine(FlView* view) { return view; }
inline GObject* fl_engine_get_binary_messenger(GObject* engine) { return engine; }
inline FlMethodChannel* fl_method_channel_new(GObject*, const char*, GObject*) { return G_OBJECT(g_object_new(G_TYPE_OBJECT, nullptr)); }
inline void fl_method_channel_set_method_call_handler(FlMethodChannel*, void (*)(FlMethodChannel*, FlMethodCall*, gpointer), void*, void*) {}
