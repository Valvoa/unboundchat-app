// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.os.Bundle
import io.flutter.plugin.common.MethodChannel

/** Only opened for multiple installed distributors; labels come from Android. */
class HermesDistributorPicker : Activity() {
    private var selecting = false
    private var request = 0
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val message = intent.getStringExtra("message")
        if (message != null && message.length <= 512) {
            AlertDialog.Builder(this).setTitle(applicationInfo.loadLabel(packageManager))
                .setMessage(message).setPositiveButton(android.R.string.ok) { _, _ -> finish() }
                .setOnCancelListener { finish() }.show()
            return
        }
        request = intent.getIntExtra("request", 0)
        val choices = intent.getStringArrayExtra("choices") ?: emptyArray()
        if (pending == null || request != currentRequest || choices.size !in 2..32) { finish(); return }
        selecting = true
        host = java.lang.ref.WeakReference(this)
        val labels = try {
            choices.map { packageManager.getApplicationLabel(packageManager.getApplicationInfo(it, 0)) }.toTypedArray()
        } catch (error: android.content.pm.PackageManager.NameNotFoundException) {
            HermesUnifiedPushService.failed(this, "push_degraded", error)
            complete(null); finish(); return
        }
        AlertDialog.Builder(this)
            .setTitle(applicationInfo.loadLabel(packageManager))
            .setItems(labels) { _, index -> complete(choices[index]); finish() }
            .setNegativeButton(android.R.string.cancel) { _, _ -> complete(null); finish() }
            .setOnCancelListener { complete(null); finish() }
            .show()
    }
    override fun onDestroy() {
        if (selecting && request == currentRequest) complete(null)
        super.onDestroy()
    }
    companion object {
        private var pending: MethodChannel.Result? = null
        private var currentRequest = 0
        private var host: java.lang.ref.WeakReference<HermesDistributorPicker>? = null
        fun cancel() {
            complete(null)
            host?.get()?.finish()
            host = null
            currentRequest++
        }
        private fun complete(value: String?) { val result = pending; pending = null; result?.success(value) }
        fun open(context: Context, choices: List<String>, result: MethodChannel.Result) {
            if (pending != null) { result.success(null); return }
            pending = result
            currentRequest++
            try {
                context.startActivity(Intent(context, HermesDistributorPicker::class.java)
                    .putExtra("request", currentRequest).putExtra("choices", choices.toTypedArray()).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            } catch (error: RuntimeException) {
                HermesUnifiedPushService.failed(context, "push_failed", error)
                complete(null)
            }
        }
    }
}
