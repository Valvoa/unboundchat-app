// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import io.flutter.plugin.common.MethodChannel
import com.google.firebase.FirebaseApp
import com.google.firebase.installations.FirebaseInstallations
import com.google.firebase.installations.FirebaseInstallationsException
import com.google.firebase.messaging.FirebaseMessaging
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GooglePlayServicesNotAvailableException
import com.google.android.gms.common.GooglePlayServicesRepairableException

/** Distribution-owned registration; shared queues and privacy fences stay in main. */
internal object HermesPushRegistration {
    fun detach() {}
    fun attach(messenger: io.flutter.plugin.common.BinaryMessenger) {}
    fun emit(event: Map<String, Any>) {}

    fun handle(context: android.content.Context, call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result): Boolean = false
    fun currentInstallationId(context: android.content.Context, result: MethodChannel.Result) {
        var failureStage = "fcm_registration_rejected"
        val registration = try {
            // Do not depend on provider startup ordering in a secondary engine.
            // A keyless build cannot initialize Firebase: distinguish it from an
            // SDK state exception, without exporting options or exception text.
            if (FirebaseApp.initializeApp(context.applicationContext) == null) {
                result.error("fcm_bad_config", null, null)
                return
            }
            val messaging = FirebaseMessaging.getInstance()
            val installations = FirebaseInstallations.getInstance()
            messaging.register().continueWithTask { task ->
                if (!task.isSuccessful) {
                    throw task.exception
                        ?: IllegalStateException("FCM registration failed")
                }
                failureStage = "fcm_installation_id_failed"
                installations.id
            }
        } catch (error: IllegalStateException) {
            result.error("fcm_sdk_state_invalid", null, null)
            return
        } catch (error: Exception) {
            result.error(failureCode(error, failureStage), null, null)
            return
        }
        registration.addOnCompleteListener { task ->
            if (!task.isSuccessful) {
                result.error(failureCode(task.exception, failureStage), null, null)
                return@addOnCompleteListener
            }
            val installationId = task.result
            if (installationId.isNullOrEmpty()) {
                result.error("fcm_installation_id_empty", null, null)
            } else {
                result.success(installationId)
            }
        }
    }

    // Fixed SDK status codes only; exception text can include provider data.
    internal fun failureCode(error: Throwable?, fallback: String): String {
        var cause = error
        var exceptionCode = fallback
        repeat(4) {
            val current = cause ?: return exceptionCode
            if (current is java.util.concurrent.TimeoutException ||
                current is java.net.SocketTimeoutException) {
                return "fcm_timeout"
            }
            val playServicesStatus = when (current) {
                is GooglePlayServicesNotAvailableException -> current.errorCode
                is GooglePlayServicesRepairableException -> current.connectionStatusCode
                else -> null
            }
            if (playServicesStatus != null) {
                return when (playServicesStatus) {
                    ConnectionResult.SERVICE_MISSING -> "fcm_play_services_missing"
                    ConnectionResult.SERVICE_VERSION_UPDATE_REQUIRED -> "fcm_play_services_outdated"
                    ConnectionResult.SERVICE_DISABLED -> "fcm_play_services_disabled"
                    ConnectionResult.SERVICE_INVALID -> "fcm_play_services_invalid"
                    ConnectionResult.TIMEOUT -> "fcm_timeout"
                    else -> "fcm_play_services_unavailable"
                }
            }
            if (current is FirebaseInstallationsException) {
                return when (current.status) {
                    FirebaseInstallationsException.Status.BAD_CONFIG -> "fcm_bad_config"
                    FirebaseInstallationsException.Status.UNAVAILABLE -> "fcm_service_unavailable"
                    FirebaseInstallationsException.Status.TOO_MANY_REQUESTS -> "fcm_too_many_requests"
                    else -> fallback
                }
            }
            if (current is java.io.IOException) {
                when (current.message) {
                    "SERVICE_NOT_AVAILABLE" -> return "fcm_service_unavailable"
                    "INVALID_PARAMETERS" -> return "fcm_request_invalid"
                    "INSTANCE_ID_RESET" -> return "fcm_instance_reset"
                    "MISSING_INSTANTIATION_ID" -> return "fcm_missing_installation_id"
                    "AUTHENTICATION_FAILED", "AUTHENTICATION_FAILED_OR_MISSING" -> return "fcm_authentication_failed"
                    "TOO_MANY_REGISTRATIONS" -> return "fcm_too_many_registrations"
                    "MISSING_INSTANCEID_SERVICE" -> return "fcm_play_services_missing"
                    "TIMEOUT" -> return "fcm_timeout"
                }
            }
            // Fixed exception families preserve useful type information without
            // exporting arbitrary messages or obfuscated application class names.
            exceptionCode = when (current) {
                is java.io.IOException -> "fcm_io_exception"
                is SecurityException -> "fcm_security_exception"
                is IllegalArgumentException -> "fcm_illegal_argument_exception"
                is IllegalStateException -> "fcm_illegal_state_exception"
                else -> exceptionCode
            }
            cause = current.cause
        }
        return exceptionCode
    }
}
