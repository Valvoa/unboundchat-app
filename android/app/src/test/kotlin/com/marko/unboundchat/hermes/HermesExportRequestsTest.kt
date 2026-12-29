// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import org.junit.Assert.*
import org.junit.Test

class HermesExportRequestsTest {
    private class Op(val name: String) {
        override fun toString() = name
    }
    private class Host(val name: String) {
        val launched = mutableListOf<Int>()
        override fun toString() = name
    }

    private var clock = 1_000L
    private val busy = mutableListOf<Boolean>()
    private val requests = HermesExportRequests<Op, Host>({ clock }) { busy.add(it) }

    private fun launch(op: Op): Int {
        var code = -1
        assertTrue(requests.launch(op) { host, request ->
            host.launched.add(request)
            code = request
        })
        return code
    }

    private fun live(code: Int): Op {
        val delivery = requests.result(code)
        assertTrue("expected a live result, got $delivery", delivery is HermesExportRequests.Delivery.Live)
        return (delivery as HermesExportRequests.Delivery.Live).op
    }

    @Test fun pickerResultCompletesTheRequestInTheRecreatedHost() {
        val first = Host("destroyed")
        requests.attach(first)
        val save = Op("save")
        requests.admit(save)
        val code = launch(save)
        assertEquals(listOf(code), first.launched)

        // Don't keep activities: the host goes while DocumentsUI is open. That
        // ends nothing; the engine stays owned by the in-flight export.
        requests.detach(first)
        assertNull(requests.host)
        assertTrue(requests.busy)
        assertSame(save, requests.waiting)
        assertTrue(requests.awaitsPicker(save))

        val recreated = Host("recreated")
        requests.attach(recreated)
        assertSame(save, live(code))
        assertNull(requests.waiting)
        assertTrue("file I/O still runs after the result", requests.busy)
        assertNull("nothing left to close", requests.finish(save))
        assertFalse(requests.busy)
        assertEquals(listOf(true, false), busy)
    }

    @Test fun cancelledPickerLeavesOnlyAStaleCodeThatNeverCompletesANewerRequest() {
        // N11: the picker's result was lost (or will come late). A cancel must
        // free the request at once instead of answering every later export busy.
        requests.attach(Host("a"))
        val lost = Op("lost")
        requests.admit(lost)
        val lostCode = launch(lost)
        requests.detach(requests.host!!)
        assertEquals(lostCode, requests.finish(lost))
        assertFalse(requests.busy)
        assertTrue(requests.canAdmit())

        requests.attach(Host("b"))
        val next = Op("next")
        requests.admit(next)
        val nextCode = launch(next)
        assertNotEquals(lostCode, nextCode)
        assertSame(HermesExportRequests.Delivery.Stale, requests.result(lostCode))
        assertSame(next, requests.waiting)
        assertSame(next, live(nextCode))
    }

    @Test fun everyTerminalOutcomeClearsTheInFlightState() {
        requests.attach(Host("host"))
        val outcomes = mapOf<String, (Op) -> Unit>(
            "result" to { op -> live(launch(op)); requests.finish(op) },
            "failed_before_launch" to { op -> requests.finish(op) },
            "cancelled" to { op -> launch(op); assertNotNull(requests.finish(op)) },
            "timed_out" to { op ->
                launch(op)
                assertNull(requests.overdue())
                clock += HermesExportRequests.PICKER_DEADLINE_MS
                assertSame(op, requests.overdue())
                requests.finish(op)
                assertNull(requests.overdue())
            },
        )
        for ((outcome, end) in outcomes) {
            val op = Op(outcome)
            assertTrue(outcome, requests.canAdmit())
            requests.admit(op)
            assertFalse(outcome, requests.canAdmit())
            end(op)
            assertNull(outcome, requests.waiting)
            assertFalse(outcome, requests.busy)
            assertTrue(outcome, requests.canAdmit())
            assertTrue(outcome, requests.inFlight().isEmpty())
        }
        val destroyed = Op("engine_destroyed")
        requests.admit(destroyed)
        launch(destroyed)
        assertEquals(listOf(destroyed), requests.dispose())
        assertFalse(requests.busy)
        assertNull(requests.waiting)
        assertNull(requests.host)
    }

    @Test fun failedLaunchFreesItsCodeAndForeignCodesFallThrough() {
        requests.attach(Host("host"))
        val op = Op("save")
        requests.admit(op)
        try {
            requests.launch(op) { _, _ -> throw IllegalStateException("no DocumentsUI") }
            fail()
        } catch (_: IllegalStateException) {
        }
        assertFalse(requests.awaitsPicker(op))
        assertSame(HermesExportRequests.Delivery.Foreign, requests.result(HermesExportRequests.BASE))
        assertSame(HermesExportRequests.Delivery.Foreign, requests.result(4242))
    }

    @Test fun noHostMeansNoLaunch() {
        val op = Op("save")
        requests.admit(op)
        assertFalse(requests.launch(op) { _, _ -> fail("no host to launch from") })
    }

    @Test fun staleCodesExpireSoTheBandCannotStayExhausted() {
        requests.attach(Host("host"))
        repeat(HermesExportRequests.CODES) {
            val op = Op("lost$it")
            requests.admit(op)
            launch(op)
            assertNotNull(requests.finish(op))
        }
        val blocked = Op("blocked")
        requests.admit(blocked)
        assertFalse(requests.launch(blocked) { _, _ -> fail() })
        requests.finish(blocked)

        clock += HermesExportRequests.STALE_RETENTION_MS
        val later = Op("later")
        requests.admit(later)
        val code = launch(later)
        assertSame(later, live(code))
    }

    @Test fun twoExportsAtMostAndOnlyOneWaitingOnAPicker() {
        requests.attach(Host("host"))
        val save = Op("save")
        requests.admit(save)
        live(launch(save)) // Now writing; the next export may start.
        val share = Op("share")
        assertTrue(requests.canAdmit())
        requests.admit(share)
        assertFalse(requests.canAdmit())
        requests.finish(share)
        requests.finish(save)
        assertEquals(listOf(true, false), busy)
    }
}
