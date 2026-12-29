// SPDX-License-Identifier: MIT
package com.marko.unboundchat.google

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** No Google client exists in FOSS, even if a stale Dart caller reaches us. */
class GoogleConnectorAuthorizationChannel(
    @Suppress("UNUSED_PARAMETER") context: Context,
    messenger: BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, "com.marko.unboundchat/google_connector_authorization")

    fun start() {
        channel.setMethodCallHandler { _, result ->
            result.error("unavailable", null, null)
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }
}
