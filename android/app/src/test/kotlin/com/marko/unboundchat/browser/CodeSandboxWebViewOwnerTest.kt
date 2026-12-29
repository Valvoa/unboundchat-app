// SPDX-License-Identifier: MIT
package com.marko.unboundchat.browser

import org.junit.Assert.*
import org.junit.Test

class CodeSandboxWebViewOwnerTest {
    private class FakeWebView : CodeSandboxWebViewOwner.View {
        var blank: (() -> Unit)? = null
        val calls = mutableListOf<String>()
        var renderer = "terminated"
        var rendererFailure: Exception? = null
        var destroyFailure: Exception? = null
        override fun awaitBlank(onFinished: () -> Unit) { blank = onFinished }
        override fun terminateRenderer(): String {
            calls.add("terminate")
            rendererFailure?.let { throw it }
            return renderer
        }
        override fun removeFromParent() { calls.add("detach") }
        override fun destroy() {
            calls.add("destroy")
            destroyFailure?.let { throw it }
        }
        override fun dropReferences() { calls.add("drop") }
    }

    @Test fun neverReplyingDisposalForcesNativeDestructionBeforeConfirmation() {
        val view = FakeWebView()
        val owner = CodeSandboxWebViewOwner()
        owner.attach(view)
        owner.beginDisposal { /* Renderer never completes its blank load. */ }
        var confirmed = false
        owner.observe(onError = { throw it }) {
            assertEquals(listOf("terminate", "detach", "destroy", "drop"), view.calls)
            assertEquals(true, it["retired"])
            assertEquals(true, it["forced"])
            confirmed = true
        }
        assertFalse(confirmed)
        assertFalse(owner.retired)
        val receipt = owner.retire(force = true)
        assertTrue(confirmed)
        assertTrue(owner.retired)
        assertSame(receipt, owner.retire(force = true))
        view.blank!!() // A late plugin callback cannot destroy again.
        assertEquals(listOf("terminate", "detach", "destroy", "drop"), view.calls)
    }

    @Test fun normalDisposalWaitsForBlankAndNeverTerminatesRenderer() {
        val view = FakeWebView()
        val owner = CodeSandboxWebViewOwner()
        owner.attach(view)
        var disposals = 0
        owner.beginDisposal { disposals++ }
        owner.beginDisposal { disposals++ }
        assertEquals(1, disposals)
        assertFalse(owner.retired)
        view.blank!!()
        assertTrue(owner.retired)
        assertEquals(listOf("detach", "destroy", "drop"), view.calls)
        owner.observe(onError = { throw it }) { assertEquals(false, it["forced"]) }
    }

    @Test fun unavailableOrRefusedRendererStillDestroysTheView() {
        for (outcome in listOf("unavailable", "not_running", "refused")) {
            val view = FakeWebView().also { it.renderer = outcome }
            val owner = CodeSandboxWebViewOwner()
            owner.attach(view)
            assertEquals(outcome, owner.retire(force = true)["renderer"])
            assertEquals(listOf("terminate", "detach", "destroy", "drop"), view.calls)
        }
    }

    @Test fun rendererErrorIsReportedWithoutSkippingDestruction() {
        val view = FakeWebView().also { it.rendererFailure = IllegalStateException() }
        val owner = CodeSandboxWebViewOwner()
        owner.attach(view)
        val result = owner.retire(force = true)
        assertEquals("error", result["renderer"])
        assertEquals("IllegalStateException", result["rendererErrorType"])
        assertEquals(listOf("terminate", "detach", "destroy", "drop"), view.calls)
    }

    @Test fun failedDestructionRetainsOwnershipAndCanBeRetried() {
        val view = FakeWebView().also { it.destroyFailure = IllegalStateException() }
        val owner = CodeSandboxWebViewOwner()
        owner.attach(view)
        var confirmed = false
        owner.observe(onError = { throw it }) { confirmed = true }
        assertThrows(IllegalStateException::class.java) { owner.retire(force = true) }
        assertFalse(owner.retired)
        assertFalse(confirmed)
        assertFalse(view.calls.contains("drop"))
        view.destroyFailure = null
        owner.retire(force = true)
        assertTrue(confirmed)
        assertEquals(1, view.calls.count { it == "terminate" })
        assertEquals(1, view.calls.count { it == "detach" })
    }

    @Test fun retirementBeforeCreationFencesLateAttachment() {
        val owner = CodeSandboxWebViewOwner()
        owner.retire(force = true)
        assertThrows(IllegalStateException::class.java) { owner.attach(FakeWebView()) }
    }

    @Test fun blankCallbackFailureIsReportedAndKeepsTheNativeTargetForForce() {
        val view = FakeWebView().also { it.destroyFailure = IllegalStateException() }
        val owner = CodeSandboxWebViewOwner()
        owner.attach(view)
        owner.beginDisposal {}
        var reported: Exception? = null
        owner.observe(onError = { reported = it }) { fail("Destruction was not confirmed") }
        view.blank!!()
        assertTrue(reported is IllegalStateException)
        assertFalse(owner.retired)
        view.destroyFailure = null
        assertEquals(true, owner.retire(force = true)["retired"])
        assertEquals(1, view.calls.count { it == "drop" })
    }
}
