// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.os.Build

internal object HermesNotificationChannels {
    const val CHANNEL_ID = "hermes_wake"

    fun ensureDirectBoot(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        manager.createNotificationChannel(NotificationChannel(CHANNEL_ID,
            context.getString(com.marko.unboundchat.R.string.hermes_direct_boot_channel_name),
            NotificationManager.IMPORTANCE_HIGH).apply {
                description = context.getString(com.marko.unboundchat.R.string.hermes_direct_boot_channel_description)
            })
    }

    fun update(context: Context, create: Boolean) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val strings = HermesNotificationStrings.preferences(context)
        val name = HermesNotificationStrings.read(strings, "channel_name")
        // Reuse the existing channel so the user's importance choice survives.
        val channel = manager.getNotificationChannel(CHANNEL_ID)
            ?: if (create) NotificationChannel(
                CHANNEL_ID, name, NotificationManager.IMPORTANCE_HIGH,
            ) else return
        channel.name = name
        channel.description = HermesNotificationStrings.read(strings, "channel_description")
        manager.createNotificationChannel(channel)
    }
}
