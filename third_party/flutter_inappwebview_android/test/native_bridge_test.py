"""Compile the real bridge with tiny Android ports; no SDK downloads or device."""
from pathlib import Path
import subprocess
import tempfile

PACKAGE = 'com.pichillilorenzo.flutter_inappwebview_android'
ROOT = Path(__file__).resolve().parents[1]
SOURCES = {
    'android/os/Build.java': '''package android.os; public class Build { public static class VERSION { public static int SDK_INT = 34; } public static class VERSION_CODES { public static final int LOLLIPOP=21, KITKAT=19; } }''',
    'android/os/Handler.java': '''package android.os; import java.util.*; public class Handler { public static final List<Runnable> queue=new ArrayList<>(); public static boolean accepting=true; public Handler(Object looper) {} public boolean post(Runnable run) { if(!accepting)return false; queue.add(run); return true; } public static void drain(){ while(!queue.isEmpty())queue.remove(0).run(); } }''',
    'android/util/Log.java': '''package android.util; import java.util.*; public class Log { public static final List<String> lines=new ArrayList<>(); public static int w(String tag,String text){lines.add(text);return 0;} public static int e(String tag,String text){lines.add(text);return 0;} public static int e(String tag,String text,Throwable error){throw new AssertionError("unexpected parse");} }''',
    'android/webkit/JavascriptInterface.java': 'package android.webkit; public @interface JavascriptInterface {}',
    'android/webkit/ValueCallback.java': 'package android.webkit; public interface ValueCallback<T> {void onReceiveValue(T value);}',
    'androidx/annotation/NonNull.java': 'package androidx.annotation; public @interface NonNull {}',
    'androidx/annotation/Nullable.java': 'package androidx.annotation; public @interface Nullable {}',
    'org/json/JSONException.java': 'package org.json; public class JSONException extends Exception {}',
    'org/json/JSONArray.java': '''package org.json; public class JSONArray {public JSONArray(String value) throws JSONException {throw new AssertionError("unexpected parse");} public JSONObject getJSONObject(int i) throws JSONException {return null;}}''',
    'org/json/JSONObject.java': '''package org.json; public class JSONObject {public String getString(String key) throws JSONException {return "";} public boolean has(String key){return false;} public Object get(String key) throws JSONException{return null;} public static String quote(String value){return "\\\""+value+"\\\"";} }''',
    PACKAGE.replace('.', '/') + '/print_job/PrintJobSettings.java': f'package {PACKAGE}.print_job; public class PrintJobSettings {{public boolean handledByClient;}}',
    PACKAGE.replace('.', '/') + '/print_job/PrintJobController.java': f'package {PACKAGE}.print_job; public class PrintJobController {{public void disposeNoCancel(){{}}}}',
    PACKAGE.replace('.', '/') + '/plugin_scripts_js/JavaScriptBridgeJS.java': f'package {PACKAGE}.plugin_scripts_js; public class JavaScriptBridgeJS {{public static String JAVASCRIPT_BRIDGE_NAME="bridge";}}',
    PACKAGE.replace('.', '/') + '/webview/WebViewChannelDelegate.java': f'''package {PACKAGE}.webview; import java.util.*; public class WebViewChannelDelegate {{public final List<CallJsHandlerCallback> callbacks=new ArrayList<>(); public final List<String> events=new ArrayList<>(); public void onConsoleMessage(String text,int level){{events.add(text);}} public void onPrintRequest(String url,String id,PrintRequestCallback cb){{}} public void onCallJsHandler(String name,String args,CallJsHandlerCallback cb){{callbacks.add(cb);}} public static class CallJsHandlerCallback {{ public void defaultBehaviour(Object json){{}} public void error(String code,String message,Object details){{}} }} public static class PrintRequestCallback {{public boolean nonNullSuccess(Boolean handled){{return true;}} public void defaultBehaviour(Boolean handled){{}} public void error(String code,String message,Object details){{}}}} }}''',
    PACKAGE.replace('.', '/') + '/webview/in_app_webview/InAppWebView.java': f'''package {PACKAGE}.webview.in_app_webview; import java.util.*; import android.webkit.ValueCallback; import {PACKAGE}.webview.WebViewChannelDelegate; import {PACKAGE}.print_job.*; public class InAppWebView {{ public Object floatingContextMenu; public WebViewChannelDelegate channelDelegate=new WebViewChannelDelegate(); public Plugin plugin; public Map<String,ValueCallback<String>> callAsyncJavaScriptCallbacks=new HashMap<>(), evaluateJavaScriptContentWorldCallbacks=new HashMap<>(); public Object getWebViewLooper(){{return null;}} public void hideContextMenu(){{}} public String printCurrentPage(PrintJobSettings settings){{return "";}} public String getUrl(){{return "";}} public void evaluateJavascript(String source,ValueCallback<String> cb){{}} public void loadUrl(String url){{}} public static class Plugin {{public Manager printJobManager;}} public static class Manager {{public Map<String,PrintJobController> jobs;}} }}''',
    'BridgeTest.java': f'''import android.os.Handler; import android.util.Log; import {PACKAGE}.webview.*; import {PACKAGE}.webview.in_app_webview.InAppWebView;
public class BridgeTest {{
  static void check(boolean ok){{if(!ok)throw new AssertionError();}}
  public static void main(String[] args){{
    InAppWebView view=new InAppWebView(); JavaScriptBridgeInterface bridge=new JavaScriptBridgeInterface(view);
    String secret="private-password-keys";
    bridge._callHandler("desktopRfb","1",secret+"A".repeat(87389));
    check(Handler.queue.size()==1); Handler.drain(); check(view.channelDelegate.callbacks.isEmpty());
    check(view.channelDelegate.events.contains("unbound_bridge_blocked:bridge_argument_limit"));
    bridge._callHandler("otherHandler","1","A".repeat(1048577)); check(Handler.queue.isEmpty());
    for(int i=0;i<10000;i++)bridge._callHandler("desktopRfb","2","[\\\"AQ==\\\"]");
    check(Handler.queue.size()==9); Handler.drain(); check(view.channelDelegate.callbacks.size()==8);
    check(view.channelDelegate.events.contains("unbound_bridge_blocked:bridge_pending_limit"));
    // Draining Java's queue does not free calls still waiting for Dart.
    bridge._callHandler("otherHandler","3","[]"); check(Handler.queue.isEmpty());
    view.channelDelegate.callbacks.get(0).defaultBehaviour(null);
    view.channelDelegate.callbacks.get(0).defaultBehaviour(null);
    bridge._callHandler("desktopRfb","4","[]"); Handler.drain(); check(view.channelDelegate.callbacks.size()==9);
    bridge._callHandler("desktopRfb","5","[]"); check(Handler.queue.isEmpty());
    view.channelDelegate.callbacks.get(1).error("test_code",secret,null);
    bridge._callHandler("desktopRfb","6","[]"); Handler.drain(); check(view.channelDelegate.callbacks.size()==10);
    bridge._callHandler("desktopRfb","not-an-id",secret); Handler.drain();
    check(view.channelDelegate.events.contains("unbound_bridge_blocked:bridge_invalid_call"));
    view.channelDelegate.callbacks.get(2).defaultBehaviour(null); Handler.accepting=false;
    bridge._callHandler("desktopRfb","7","[]"); Handler.accepting=true;
    bridge._callHandler("desktopRfb","8","[]"); Handler.drain(); check(view.channelDelegate.callbacks.size()==11);
    bridge.dispose(); for(var callback:view.channelDelegate.callbacks)callback.defaultBehaviour(null);
    check(Log.lines.stream().anyMatch(line->line.contains("bridge_queue_unavailable")));
    InAppWebView hideView=new InAppWebView(); JavaScriptBridgeInterface hide=new JavaScriptBridgeInterface(hideView);
    for(int i=0;i<10000;i++)hide._hideContextMenu();
    check(Handler.queue.size()==9); Handler.drain();
    check(hideView.channelDelegate.events.contains("unbound_bridge_blocked:bridge_pending_limit"));
    hide.dispose();
    for(String line:Log.lines)check(!line.contains(secret));
    check(Log.lines.stream().anyMatch(line->line.contains("webview.bridge.blocked") && line.contains("BridgeLimit")));
    System.out.println("NATIVE_BRIDGE PASS: oversize, flood, async slots, fixed events, disposal and post failure");
  }}
}}''',
}
with tempfile.TemporaryDirectory(prefix='native-bridge-', dir=ROOT / 'test') as temp:
    root = Path(temp)
    paths = []
    for name, source in SOURCES.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(source)
        paths.append(str(path))
    bridge = ROOT / 'android/src/main/java' / PACKAGE.replace('.', '/') / 'webview/JavaScriptBridgeInterface.java'
    subprocess.run(['javac', '-d', temp, *paths, str(bridge)], check=True)
    subprocess.run(['java', '-cp', temp, 'BridgeTest'], check=True)
