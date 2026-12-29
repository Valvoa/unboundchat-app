// SPDX-License-Identifier: MIT
package com.marko.unboundchat.schedule

import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.*
import org.junit.Test

class AgentScheduleMethodsTest {
    private class Reply : MethodChannel.Result {
        var replies = 0
        var value: Any? = null
        var unknown = false
        override fun success(result: Any?) { replies++; value = result }
        override fun error(code: String, message: String?, details: Any?) { fail(code) }
        override fun notImplemented() { replies++; unknown = true }
    }

    @Test fun bothEngineRoutesRearmAndRemoveThroughTheSameAuthority() {
        var registered = false
        var registrations = 0
        var removals = 0
        val methods = AgentScheduleMethods(
            register = { registered = true; registrations++ },
            unregister = { registered = false; removals++ },
            timeZone = { "Europe/Zagreb" },
        )
        for (engine in listOf("foreground", "headless")) {
            val register = Reply()
            methods.handle(MethodCall("register", null), register)
            assertTrue(engine, registered)
            assertEquals(1, register.replies)
            assertFalse(register.unknown)
            val zone = Reply()
            methods.handle(MethodCall("timeZone", null), zone)
            assertEquals("Europe/Zagreb", zone.value)
            val remove = Reply()
            methods.handle(MethodCall("unregister", null), remove)
            assertFalse(engine, registered)
            assertEquals(1, remove.replies)
        }
        assertEquals(2, registrations)
        assertEquals(2, removals)
    }

    @Test fun workerCompletionIsNotConsumedBySharedRegistrationRouter() {
        var mutations = 0
        val methods = AgentScheduleMethods(
            register = { mutations++ }, unregister = { mutations++ }, timeZone = { "UTC" },
        )
        val reply = Reply()
        methods.handle(MethodCall("complete", mapOf("success" to true)), reply)
        assertTrue(reply.unknown)
        assertEquals(1, reply.replies)
        assertEquals(0, mutations)
    }
}
