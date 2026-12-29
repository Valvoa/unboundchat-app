// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GooglePlayServicesNotAvailableException
import com.google.firebase.installations.FirebaseInstallationsException
import java.io.IOException
import java.net.SocketTimeoutException
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeoutException
import org.junit.Assert.*
import org.junit.Test

class HermesPushRegistrationTest {
    private val fallback = "fcm_registration_rejected"

    @Test fun `known SDK tokens survive task wrappers without exposing messages`() {
        val cases = mapOf(
            "SERVICE_NOT_AVAILABLE" to "fcm_service_unavailable",
            "INVALID_PARAMETERS" to "fcm_request_invalid",
            "INSTANCE_ID_RESET" to "fcm_instance_reset",
            "MISSING_INSTANTIATION_ID" to "fcm_missing_installation_id",
            "AUTHENTICATION_FAILED" to "fcm_authentication_failed",
            "AUTHENTICATION_FAILED_OR_MISSING" to "fcm_authentication_failed",
            "TOO_MANY_REGISTRATIONS" to "fcm_too_many_registrations",
            "MISSING_INSTANCEID_SERVICE" to "fcm_play_services_missing",
            "TIMEOUT" to "fcm_timeout",
        )
        for ((token, code) in cases) {
            val error = IOException(token)
            assertEquals(code, HermesPushRegistration.failureCode(error, fallback))
            assertEquals(code, HermesPushRegistration.failureCode(
                ExecutionException("PRIVATE_WRAPPER_CANARY", error), fallback))
        }
    }

    @Test fun `installation statuses keep their existing diagnoses`() {
        for ((status, code) in mapOf(
            FirebaseInstallationsException.Status.BAD_CONFIG to "fcm_bad_config",
            FirebaseInstallationsException.Status.UNAVAILABLE to "fcm_service_unavailable",
            FirebaseInstallationsException.Status.TOO_MANY_REQUESTS to "fcm_too_many_requests",
        )) {
            val error = FirebaseInstallationsException(status)
            assertEquals(code, HermesPushRegistration.failureCode(error, fallback))
        }
    }

    @Test fun `Play services availability uses numeric status only`() {
        for ((status, code) in mapOf(
            ConnectionResult.SERVICE_MISSING to "fcm_play_services_missing",
            ConnectionResult.SERVICE_VERSION_UPDATE_REQUIRED to "fcm_play_services_outdated",
            ConnectionResult.SERVICE_DISABLED to "fcm_play_services_disabled",
            ConnectionResult.SERVICE_INVALID to "fcm_play_services_invalid",
            ConnectionResult.TIMEOUT to "fcm_timeout",
            ConnectionResult.SERVICE_UPDATING to "fcm_play_services_unavailable",
        )) {
            assertEquals(code, HermesPushRegistration.failureCode(
                GooglePlayServicesNotAvailableException(status), fallback))
        }
    }

    @Test fun `typed timeouts stay distinct even through task wrappers`() {
        for (error in listOf(TimeoutException("PRIVATE_CANARY"), SocketTimeoutException("PRIVATE_CANARY"))) {
            assertEquals("fcm_timeout", HermesPushRegistration.failureCode(error, fallback))
            assertEquals("fcm_timeout", HermesPushRegistration.failureCode(ExecutionException(error), fallback))
        }
    }

    @Test fun `unknown messages export only fixed exception families`() {
        for ((error, code) in listOf(
            IOException("SERVICE_NOT_AVAILABLE PRIVATE_CANARY") to "fcm_io_exception",
            IOException("PRIVATE_CANARY") to "fcm_io_exception",
            SecurityException("PRIVATE_CANARY") to "fcm_security_exception",
            IllegalArgumentException("PRIVATE_CANARY") to "fcm_illegal_argument_exception",
            IllegalStateException("PRIVATE_CANARY") to "fcm_illegal_state_exception",
        )) {
            assertEquals(code, HermesPushRegistration.failureCode(error, fallback))
            assertEquals(code, HermesPushRegistration.failureCode(ExecutionException(error), fallback))
        }
    }

    @Test fun `unknown causes preserve registration or installation stage and traversal is bounded`() {
        assertEquals(fallback, HermesPushRegistration.failureCode(null, fallback))
        val error = Exception("PRIVATE_CANARY")
        assertEquals(fallback, HermesPushRegistration.failureCode(error, fallback))
        assertEquals("fcm_installation_id_failed", HermesPushRegistration.failureCode(error, "fcm_installation_id_failed"))
        val cycle = Exception("PRIVATE_CANARY")
        error.initCause(cycle)
        cycle.initCause(error)
        assertEquals(fallback, HermesPushRegistration.failureCode(error, fallback))
        val nested = IOException("PRIVATE_WRAPPER", IOException("AUTHENTICATION_FAILED"))
        assertEquals("fcm_authentication_failed", HermesPushRegistration.failureCode(nested, fallback))
    }
}
