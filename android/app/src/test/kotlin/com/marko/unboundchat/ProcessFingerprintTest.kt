// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

class ProcessFingerprintTest {
    @Test fun engineRecreationKeepsTheSameProcessIdentity() {
        val firstEngine = processFingerprint(101, 5000L, 3)
        val nextEngine = processFingerprint(101, 5000L, 3)
        assertEquals(firstEngine, nextEngine)
        // Flutter's codec delivers every value as a Dart int; compare numerically.
        assertEquals(
            mapOf("pid" to 101L, "startElapsedRealtimeMs" to 5000L, "bootCount" to 3L),
            nextEngine.mapValues { it.value.toLong() },
        )
    }

    @Test fun reusedPidDoesNotMatchANewProcessOrBoot() {
        val first = processFingerprint(101, 5000L, 3)
        assertNotEquals(first, processFingerprint(102, 5000L, 3))
        assertNotEquals(first, processFingerprint(101, 6000L, 3))
        assertNotEquals(first, processFingerprint(101, 5000L, 4))
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsAMissingBootIdentity() {
        processFingerprint(101, 5000L, -1)
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsAnInvalidPid() {
        processFingerprint(0, 5000L, 3)
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsAnInvalidStartTime() {
        processFingerprint(101, -1L, 3)
    }
}
