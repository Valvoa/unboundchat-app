package com.pichillilorenzo.flutter_inappwebview_android.webview;

import android.os.Build;
import android.os.Handler;
import android.util.Log;
import android.webkit.JavascriptInterface;
import android.webkit.ValueCallback;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;

import com.pichillilorenzo.flutter_inappwebview_android.print_job.PrintJobController;
import com.pichillilorenzo.flutter_inappwebview_android.print_job.PrintJobSettings;
import com.pichillilorenzo.flutter_inappwebview_android.webview.in_app_webview.InAppWebView;
import com.pichillilorenzo.flutter_inappwebview_android.plugin_scripts_js.JavaScriptBridgeJS;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.HashSet;
import java.util.Set;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;

public class JavaScriptBridgeInterface {
  private static final String LOG_TAG = "JSBridgeInterface";
  private volatile InAppWebView inAppWebView;
  private static final int MAX_PENDING_CALLS = 8;
  private static final int MAX_ARGUMENT_CHARS = 1048576;
  private static final int MAX_DESKTOP_ARGUMENT_CHARS = 87388;
  private final AtomicInteger pendingCalls = new AtomicInteger();
  private final Set<String> reportedRejections = new HashSet<>();

  private void rejectCall(final String code) {
    // At most one tiny diagnostic per reason per view, even under a flood.
    synchronized (reportedRejections) {
      if (!reportedRejections.add(code)) return;
    }
    final String message = "unbound_bridge_blocked:" + code;
    Log.w(LOG_TAG, "{\"event\":\"webview.bridge.blocked\",\"errorCode\":\"" + code + "\",\"errorType\":\"BridgeLimit\"}");
    final InAppWebView view = inAppWebView;
    if (view != null) new Handler(view.getWebViewLooper()).post(() -> {
      if (inAppWebView != null && inAppWebView.channelDelegate != null) {
        inAppWebView.channelDelegate.onConsoleMessage(message, 3);
      }
    });
  }
  
  public JavaScriptBridgeInterface(InAppWebView inAppWebView) {
    this.inAppWebView = inAppWebView;
  }

  @JavascriptInterface
  public void _hideContextMenu() {
    final InAppWebView view = inAppWebView;
    if (view == null) return;
    // This second JS entrypoint shares the budget, so it cannot flood the
    // same native queue while _callHandler is bounded.
    if (pendingCalls.incrementAndGet() > MAX_PENDING_CALLS) {
      pendingCalls.decrementAndGet(); rejectCall("bridge_pending_limit"); return;
    }
    final Handler handler = new Handler(view.getWebViewLooper());
    if (!handler.post(() -> {
      try {
        if (inAppWebView != null && inAppWebView.floatingContextMenu != null) {
          inAppWebView.hideContextMenu();
        }
      } finally { pendingCalls.decrementAndGet(); }
    })) {
      pendingCalls.decrementAndGet(); rejectCall("bridge_queue_unavailable");
    }
  }

  @JavascriptInterface
  public void _callHandler(final String handlerName, final String _callHandlerID, final String args) {
    if (inAppWebView == null) {
      return;
    }

    // Check lengths before posting, copying, decoding JSON, or retaining args.
    // Every handler shares this budget; changing a name cannot bypass it.
    if (handlerName == null || handlerName.length() > 256 ||
        _callHandlerID == null || _callHandlerID.length() > 32 ||
        !_callHandlerID.matches("[0-9]+")) {
      rejectCall("bridge_invalid_call"); return;
    }
    final boolean sensitive = handlerName.equals("desktopRfb") || handlerName.equals("desktopStatus");
    final int limit = sensitive ? MAX_DESKTOP_ARGUMENT_CHARS : MAX_ARGUMENT_CHARS;
    if (args == null || args.length() > limit) {
      rejectCall("bridge_argument_limit"); return;
    }
    if (pendingCalls.incrementAndGet() > MAX_PENDING_CALLS) {
      pendingCalls.decrementAndGet(); rejectCall("bridge_pending_limit"); return;
    }
    final AtomicBoolean outstanding = new AtomicBoolean(true);
    final Runnable release = () -> {
      if (outstanding.compareAndSet(true, false)) pendingCalls.decrementAndGet();
    };

    // java.lang.RuntimeException: Methods marked with @UiThread must be executed on the main thread.
    // https://github.com/pichillilorenzo/flutter_inappwebview/issues/98
    final InAppWebView view = inAppWebView;
    if (view == null) { release.run(); return; }
    final Handler handler = new Handler(view.getWebViewLooper());
    final boolean posted = handler.post(new Runnable() {
      @Override
      public void run() {
        boolean waitingForDart = false;
        try {
          if (inAppWebView == null) {
            // The webview has already been disposed, ignore.
            return;
          }

          if (handlerName.equals("onPrintRequest") && Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            PrintJobSettings settings = new PrintJobSettings();
            settings.handledByClient = true;
            final String printJobId = inAppWebView.printCurrentPage(settings);
            if (inAppWebView != null && inAppWebView.channelDelegate != null) {
              inAppWebView.channelDelegate.onPrintRequest(inAppWebView.getUrl(), printJobId, new WebViewChannelDelegate.PrintRequestCallback() {
                @Override
                public boolean nonNullSuccess(@NonNull Boolean handledByClient) {
                  return !handledByClient;
                }

                @Override
                public void defaultBehaviour(@Nullable Boolean handledByClient) {
                  if (inAppWebView != null && inAppWebView.plugin != null && inAppWebView.plugin.printJobManager != null) {
                    PrintJobController printJobController = inAppWebView.plugin.printJobManager.jobs.get(printJobId);
                    if (printJobController != null) {
                      printJobController.disposeNoCancel();
                    }
                  }
                }

                @Override
                public void error(String errorCode, @Nullable String errorMessage, @Nullable Object errorDetails) {
                  Log.e(LOG_TAG, errorCode + ", " + ((errorMessage != null) ? errorMessage : ""));
                  defaultBehaviour(null);
                }
              });
            }
            return;
          } else if (handlerName.equals("callAsyncJavaScript")) {
            try {
              JSONArray arguments = new JSONArray(args);
              JSONObject jsonObject = arguments.getJSONObject(0);
              String resultUuid = jsonObject.getString("resultUuid");
              ValueCallback<String> callAsyncJavaScriptCallback = inAppWebView.callAsyncJavaScriptCallbacks.get(resultUuid);
              if (callAsyncJavaScriptCallback != null) {
                callAsyncJavaScriptCallback.onReceiveValue(jsonObject.toString());
                inAppWebView.callAsyncJavaScriptCallbacks.remove(resultUuid);
              }
            } catch (JSONException e) {
              Log.e(LOG_TAG, "", e);
            }
            return;
          } else if (handlerName.equals("evaluateJavaScriptWithContentWorld")) {
            try {
              JSONArray arguments = new JSONArray(args);
              JSONObject jsonObject = arguments.getJSONObject(0);
              String resultUuid = jsonObject.getString("resultUuid");
              ValueCallback<String> evaluateJavaScriptCallback = inAppWebView.evaluateJavaScriptContentWorldCallbacks.get(resultUuid);
              if (evaluateJavaScriptCallback != null) {
                evaluateJavaScriptCallback.onReceiveValue(jsonObject.has("value") ? jsonObject.get("value").toString() : "null");
                inAppWebView.evaluateJavaScriptContentWorldCallbacks.remove(resultUuid);
              }
            } catch (JSONException e) {
              Log.e(LOG_TAG, "", e);
            }
            return;
          }

          if (inAppWebView.channelDelegate != null) {
            // invoke flutter javascript handler and send back flutter data as a JSON Object to javascript
            inAppWebView.channelDelegate.onCallJsHandler(handlerName, args, new WebViewChannelDelegate.CallJsHandlerCallback() {
              @Override
              public void defaultBehaviour(@Nullable Object json) {
                release.run();
                if (inAppWebView == null) {
                  // The webview has already been disposed, ignore.
                  return;
                }
                String sourceCode = "if (window." + JavaScriptBridgeJS.JAVASCRIPT_BRIDGE_NAME + "[" + _callHandlerID + "] != null) { " +
                  "window." + JavaScriptBridgeJS.JAVASCRIPT_BRIDGE_NAME + "[" + _callHandlerID + "].resolve(" + json + "); " +
                  "delete window." + JavaScriptBridgeJS.JAVASCRIPT_BRIDGE_NAME + "[" + _callHandlerID + "]; " +
                "}";
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT) {
                  inAppWebView.evaluateJavascript(sourceCode, (ValueCallback<String>) null);
                }
                else {
                  inAppWebView.loadUrl("javascript:" + sourceCode);
                }
              }

              @Override
              public void error(String errorCode, @Nullable String errorMessage, @Nullable Object errorDetails) {
                release.run();
                String message = sensitive ? "desktop_bridge_callback_failed"
                    : errorCode + ((errorMessage != null) ? ", " + errorMessage : "");
                if (sensitive) {
                  Log.e(LOG_TAG, "{\"event\":\"webview.bridge.failed\",\"errorCode\":\"desktop_bridge_callback_failed\",\"errorType\":\"BridgeCallback\"}");
                } else {
                  Log.e(LOG_TAG, message);
                }

                if (inAppWebView == null) {
                  // The webview has already been disposed, ignore.
                  return;
                }

                String sourceCode = "if (window." + JavaScriptBridgeJS.JAVASCRIPT_BRIDGE_NAME + "[" + _callHandlerID + "] != null) { " +
                        "window." + JavaScriptBridgeJS.JAVASCRIPT_BRIDGE_NAME + "[" + _callHandlerID + "].reject(new Error(" + JSONObject.quote(message) + ")); " +
                        "delete window." + JavaScriptBridgeJS.JAVASCRIPT_BRIDGE_NAME + "[" + _callHandlerID + "]; " +
                        "}";
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.KITKAT) {
                  inAppWebView.evaluateJavascript(sourceCode, (ValueCallback<String>) null);
                }
                else {
                  inAppWebView.loadUrl("javascript:" + sourceCode);
                }
              }
            });
            // Keep the slot until Dart replies, not just until this Runnable ends.
            waitingForDart = true;
          }
        } finally { if (!waitingForDart) release.run(); }
      }
    });
    if (!posted) { release.run(); rejectCall("bridge_queue_unavailable"); }
  }

  public void dispose() {
    inAppWebView = null;
  }
}
