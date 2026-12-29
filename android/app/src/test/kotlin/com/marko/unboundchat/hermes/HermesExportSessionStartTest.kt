// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import org.junit.Assert.*
import org.junit.Test

class HermesExportSessionStartTest {
    private var clock = 10_000L
    private var attempts = 0
    private var failuresLeft = 0
    private val start = HermesExportSessionStart({
        attempts++
        if (failuresLeft > 0) {
            failuresLeft--
            throw HermesMediaExportController.Rejected("cleanup_failed")
        }
    }, { clock })

    @Test fun aFailedStartIsRetriedByALaterBind() {
        // One transient failure used to block bindOwner for the channel's life.
        failuresLeft = 1
        assertFalse(start.ensure())
        clock += HermesExportSessionStart.FIRST_RETRY_MS
        assertTrue(start.ensure())
        assertEquals(2, attempts)
    }

    @Test fun bindsInsideTheBackoffFailFastWithoutAnotherAttempt() {
        failuresLeft = Int.MAX_VALUE
        assertFalse(start.ensure())
        repeat(100) { assertFalse(start.ensure()) }
        assertEquals("no busy loop", 1, attempts)
        clock += HermesExportSessionStart.FIRST_RETRY_MS - 1
        assertFalse(start.ensure())
        assertEquals(1, attempts)
        clock += 1
        assertFalse(start.ensure())
        assertEquals(2, attempts)
    }

    @Test fun persistentFailureBacksOffToABoundedInterval() {
        failuresLeft = Int.MAX_VALUE
        val gaps = mutableListOf<Long>()
        var last = clock
        start.ensure()
        repeat(9) {
            val before = attempts
            // Bounded: a start that never retries must fail, not hang the run.
            var steps = 0
            while (attempts == before && steps++ < 1_000) {
                clock += 100
                start.ensure()
            }
            assertNotEquals("no retry within 100 s", before, attempts)
            gaps.add(clock - last)
            last = clock
        }
        assertEquals(listOf(1_000L, 2_000L, 4_000L, 8_000L, 16_000L, 32_000L, 60_000L, 60_000L, 60_000L), gaps)
    }

    @Test fun aStartedSessionIsNeverStartedAgain() {
        assertTrue(start.ensure())
        clock += HermesExportSessionStart.MAX_RETRY_MS
        assertTrue(start.ensure())
        assertEquals(1, attempts)
    }

    @Test fun aSettledPartitionCleanupUnblocksWithoutAnotherStart() {
        failuresLeft = Int.MAX_VALUE
        assertFalse(start.ensure())
        start.settled()
        assertTrue(start.ensure())
        assertEquals(1, attempts)
    }
}
