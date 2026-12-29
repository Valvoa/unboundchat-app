// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Non-exported target of the Hermes alert deleteIntent. Only the system, via
 * this app's immutable PendingIntent, can deliver it; it carries the exact
 * signal fields of the alert the user swiped away.
 */
class HermesNotificationDismissReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION = "com.marko.unboundchat.hermes.DISMISS_EVENT"
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION) return
        val extras = intent.extras ?: return
        val e2e = extras.getString(HermesNotificationIntent.MARKER_KEY) == HermesE2eWake.INTENT_MARKER
        val fields = buildMap {
            for (key in extras.keySet()) {
                if (e2e && key == HermesNotificationIntent.MARKER_KEY) continue
                put(key, extras.getString(key) ?: return)
            }
        }
        val signal = HermesSignalParser.parseData(fields)?.copy(e2e = e2e) ?: return
        HermesPreviewNotifier(context).dismissed(signal)
    }
}
