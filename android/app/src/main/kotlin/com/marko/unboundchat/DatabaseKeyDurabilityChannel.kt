// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** Uses only the application context, so host detach cannot lose a flush. */
internal class DatabaseKeyDurabilityChannel(context: Context, messenger: BinaryMessenger) :
    MethodChannel.MethodCallHandler {
    private val app = context.applicationContext
    private val main = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(messenger, "com.marko.unboundchat/database_key_durability")

    fun start() = channel.setMethodCallHandler(this)

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "flush") {
            result.notImplemented()
            return
        }
        io.execute {
            try {
                var saved = true
                // flutter_secure_storage 10.3.1 FlutterSecureStorageConfig.java:
                // data default at :15, :175-176; wrapped-key default at :184-187.
                // NamespacedConfigSource.java:33-35 holds cipher markers;
                // StorageCipherFactory.java:30-38 assumes legacy ciphers if lost.
                for (file in arrayOf(
                    "FlutterSecureKeyStorage",
                    "FlutterSecureStorageConfiguration:FlutterSecureStorage",
                    "FlutterSecureStorage",
                )) {
                    // An empty commit() waits for queued apply() writes and
                    // writes synchronously while the disk generation is older
                    // than memory (AOSP SharedPreferencesImpl.writeToFile), so
                    // no foreign key enters the plugin's files.
                    val committed = app.getSharedPreferences(file, Context.MODE_PRIVATE)
                        .edit()
                        .commit()
                    saved = committed && saved
                }
                main.post { result.success(saved) }
            } catch (error: RuntimeException) {
                // Dart records the typed failure and refuses database creation.
                main.post { result.error("key_not_durable", null, null) }
            }
        }
    }

    private companion object {
        val io = Executors.newSingleThreadExecutor()
    }
}
