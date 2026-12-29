// SPDX-License-Identifier: MIT
package com.marko.unboundchat.google

import android.accounts.Account
import android.content.Context
import com.google.android.gms.auth.api.identity.AuthorizationRequest
import com.google.android.gms.auth.api.identity.AuthorizationResult
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.Scope
import com.google.android.gms.tasks.Task
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Passive authorization only. No resolution PendingIntent is ever launched. */
class GoogleConnectorAuthorizationChannel(context: Context, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "com.marko.unboundchat/google_connector_authorization")
    private val client = Identity.getAuthorizationClient(context.applicationContext)
    private val pending = mutableSetOf<GoogleAuthorizationTaskOwner<MethodChannel.Result>>()
    private var closed = false

    fun start() { channel.setMethodCallHandler(this) }

    fun dispose() {
        if (closed) return
        closed = true
        channel.setMethodCallHandler(null)
        val abandoned = pending.toList()
        pending.clear()
        abandoned.forEach { it.revokeReply()?.error("unavailable", null, null) }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (closed) { result.error("unavailable", null, null); return }
        if (call.method != "authorizeWithoutResolution") { result.notImplemented(); return }
        val scopes = call.argument<List<String>>("scopes")
        if (scopes.isNullOrEmpty() || scopes.size > 32 || scopes.any { it.length > 512 || !it.startsWith("https://www.googleapis.com/auth/") }) {
            result.error("invalid_request", null, null)
            return
        }
        val accountEmail = call.argument<Any>("accountEmail")
        if (accountEmail != null &&
            (accountEmail !is String || accountEmail.isBlank() || accountEmail.length > 254)) {
            result.error("invalid_request", null, null)
            return
        }
        pending.removeAll { it.isSettled }
        val owner = GoogleAuthorizationTaskOwner.acquire(result)
        if (owner == null) { result.error("unavailable", null, null); return }
        val request = try {
            val builder = AuthorizationRequest.builder().setRequestedScopes(scopes.map(::Scope))
            if (accountEmail is String) builder.setAccount(Account(accountEmail, "com.google"))
            builder.build()
        } catch (error: Exception) {
            // No SDK dispatch has occurred; this one admission is refundable.
            owner.complete()?.error("invalid_request", null, null)
            return
        }
        pending.add(owner)
        try {
            client.authorize(request).addOnCompleteListener { task ->
                // The callback captures only this exact owner and scope list.
                // Retired engines cannot publish; actual Task settlement
                // still releases its process-shared slot after reconstruction.
                val reply = owner.complete() ?: return@addOnCompleteListener
                publishAuthorizationResult(reply, task, scopes)
            }
        } catch (error: Exception) {
            // No Task handle/settlement was received. Keep the exact bounded
            // unknown admission; failure or engine disposal is not proof.
            owner.revokeReply()?.error("unavailable", null, null)
        }
    }

    private companion object {
        fun publishAuthorizationResult(result: MethodChannel.Result, task: Task<AuthorizationResult>, scopes: List<String>) {
            if (!task.isSuccessful) {
                result.error("unavailable", null, null)
                return
            }
            val authorization = task.result
            if (authorization.hasResolution()) {
                result.success(mapOf("hasResolution" to true))
                return
            }
            // SDK-derived account identity is proof; persisted hints are not.
            @Suppress("DEPRECATION")
            val account = authorization.toGoogleSignInAccount()
            if (account?.id.isNullOrEmpty() || account?.email.isNullOrEmpty() ||
                authorization.accessToken.isNullOrEmpty()) {
                result.error("not_connected", null, null)
                return
            }
            result.success(mapOf(
                "hasResolution" to false,
                "id" to account?.id,
                "email" to account?.email,
                "accessToken" to authorization.accessToken.takeIf {
                    authorization.grantedScopes.containsAll(scopes)
                },
                "grantedScopes" to authorization.grantedScopes,
            ))
        }
    }
}
