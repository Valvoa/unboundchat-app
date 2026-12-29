// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.UserManager
import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequest
import androidx.work.WorkManager
import androidx.work.WorkManagerInitializer
import androidx.startup.AppInitializer
import com.marko.unboundchat.R

/** Only this adapter may run before unlock: resources, OS notifications and tiny DE state. */
internal object HermesDirectBoot {
    const val PREFERENCES = "hermes_direct_boot"
    const val TAG = "hermes_direct_boot"
    const val ID = 1
    private var unlockReceiver: BroadcastReceiver? = null
    private var admission: java.util.concurrent.Future<*>? = null
    private val lock get() = HermesPreviewPolicy.lock

    fun unlocked(context: Context): Boolean = Build.VERSION.SDK_INT < Build.VERSION_CODES.N ||
        context.getSystemService(UserManager::class.java).isUserUnlocked

    fun preferences(context: Context) =
        context.createDeviceProtectedStorageContext().getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)

    fun receive(context: Context, message: () -> Boolean = { true }): Boolean = guarded(context, lockedFallback = true) {
        if (!unlocked(context) && !message()) {
            HermesWakeDiagnostics.recordDirectBoot(context, "payload_invalid")
            true
        } else {
            if (unlocked(context)) workManager(context)
            HermesDirectBootPolicy(AndroidPort(context)).receive()
        }
    }

    fun afterUnlock(context: Context) = guarded(context, lockedFallback = false) {
        if (unlocked(context)) workManager(context)
        HermesDirectBootPolicy(AndroidPort(context)).afterUnlock()
        false
    }

    fun recovered(context: Context) = guarded(context, lockedFallback = false) {
        HermesDirectBootPolicy(AndroidPort(context)).recovered()
    }

    private fun guarded(context: Context, lockedFallback: Boolean, action: () -> Boolean): Boolean = synchronized(lock) {
        try { action() } catch (error: Exception) {
            HermesWakeDiagnostics.recordDirectBoot(context, "direct_boot_failed")
            android.util.Log.w("HermesWake", "wake.direct_boot.failed errorType=Exception")
            // Never fall through to CE storage after a failed locked-path operation.
            lockedFallback && !unlocked(context)
        }
    }

    fun observeUnlock(context: Context) {
        guarded(context, lockedFallback = false) { observeUnlockGuarded(context); false }
    }

    private fun observeUnlockGuarded(context: Context) = synchronized(lock) {
        if (unlockReceiver != null || unlocked(context)) return@synchronized
        val app = context.applicationContext
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (intent.action != Intent.ACTION_USER_UNLOCKED) return
                recoverAsync(this, context)
                try { app.unregisterReceiver(this) } catch (error: RuntimeException) {
                    HermesWakeDiagnostics.recordDirectBoot(context, "direct_boot_failed")
                }
                synchronized(lock) { unlockReceiver = null }
            }
        }
        if (Build.VERSION.SDK_INT >= 33) app.registerReceiver(receiver,
            IntentFilter(Intent.ACTION_USER_UNLOCKED), Context.RECEIVER_NOT_EXPORTED)
        else app.registerReceiver(receiver, IntentFilter(Intent.ACTION_USER_UNLOCKED))
        unlockReceiver = receiver
        // Cover unlock between the first check and registering the receiver.
        if (unlocked(context)) afterUnlock(context)
    }

    fun recoverAsync(receiver: BroadcastReceiver, context: Context) {
        val pending = receiver.goAsync()
        Thread {
            try {
                afterUnlock(context.applicationContext)
                val accepted = synchronized(lock) { admission }
                // Keep the broadcast alive until enqueue is durable, with a bounded wait.
                accepted?.get(5, java.util.concurrent.TimeUnit.SECONDS)
            } catch (error: java.util.concurrent.TimeoutException) {
                HermesWakeDiagnostics.recordDirectBoot(context, "direct_boot_recovery_timed_out")
            } catch (error: Exception) {
                HermesWakeDiagnostics.recordDirectBoot(context, "direct_boot_failed")
            } finally { pending.finish() }
        }.start()
    }

    private fun workManager(context: Context): WorkManager {
        check(unlocked(context))
        // A process started in Direct Boot skipped CE-only Startup providers.
        // Startup's own registry also makes this safe in an ordinary warm process.
        return AppInitializer.getInstance(context).initializeComponent(WorkManagerInitializer::class.java)
    }

    private class AndroidPort(private val context: Context) : HermesDirectBootPolicy.Port {
        private val prefs get() = preferences(context)
        private val manager get() = context.getSystemService(NotificationManager::class.java)
        override fun unlocked() = HermesDirectBoot.unlocked(context)
        override fun pending() = prefs.getBoolean("pending", false)
        override fun pending(value: Boolean) { check(prefs.edit().putBoolean("pending", value).commit()) }
        override fun observeUnlock() = HermesDirectBoot.observeUnlock(context)
        override fun enabled(): Boolean = manager.areNotificationsEnabled() &&
            (Build.VERSION.SDK_INT < Build.VERSION_CODES.O ||
                manager.getNotificationChannel(HermesNotificationChannels.CHANNEL_ID)?.importance != NotificationManager.IMPORTANCE_NONE)
        override fun post() {
            // Existing channels retain the user's settings; never read CE translations here.
            HermesNotificationChannels.ensureDirectBoot(context)
            val intent = Intent(Intent.ACTION_MAIN).setClassName(context, "com.marko.unboundchat.MainActivity")
                .addCategory(Intent.CATEGORY_LAUNCHER)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            val tap = PendingIntent.getActivity(context, ID, intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
                Notification.Builder(context, HermesNotificationChannels.CHANNEL_ID)
            else @Suppress("DEPRECATION") Notification.Builder(context)
            val notification = builder.setSmallIcon(context.applicationInfo.icon)
                .setContentTitle(context.applicationInfo.loadLabel(context.packageManager))
                .setContentText(context.getString(R.string.hermes_direct_boot_new_message))
                .setContentIntent(tap).setCategory(Notification.CATEGORY_MESSAGE)
                .setVisibility(Notification.VISIBILITY_PUBLIC).setOnlyAlertOnce(true)
                .setAutoCancel(true).build()
            manager.notify(TAG, ID, notification)
        }
        override fun cancel() = manager.cancel(TAG, ID)
        override fun record(reason: String) = HermesWakeDiagnostics.recordDirectBoot(context, reason)
        override fun recover() {
            val queue = HermesAndroidFcmNative.queue(context)
            check(queue.resync() || queue.pending().any { it.kind == HermesSignalKind.RESYNC })
            val work = OneTimeWorkRequest.Builder(HermesDirectBootRecoveryWorker::class.java)
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()).build()
            // Receiver work remains tiny; WorkManager owns network and Flutter after unlock.
            val accepted = workManager(context).enqueueUniqueWork(TAG, ExistingWorkPolicy.KEEP, work).result
            admission = accepted
            accepted.addListener({
                try { accepted.get() } catch (error: Exception) {
                    HermesWakeDiagnostics.recordDirectBoot(context, "direct_boot_failed")
                }
            }, { task -> task.run() })
            HermesAndroidFcmNative.emit(HermesSignal(HermesSignalKind.RESYNC).platformMap())
        }
    }
}

/** LOCKED_BOOT installs a dynamic unlock listener; BOOT_COMPLETED survives process death. */
class HermesDirectBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_LOCKED_BOOT_COMPLETED -> HermesDirectBoot.observeUnlock(context)
            Intent.ACTION_BOOT_COMPLETED -> HermesDirectBoot.recoverAsync(this, context)
        }
    }
}
