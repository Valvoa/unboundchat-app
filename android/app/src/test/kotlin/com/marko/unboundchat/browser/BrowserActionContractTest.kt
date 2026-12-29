// SPDX-License-Identifier: MIT
package com.marko.unboundchat.browser

import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener
import org.junit.Assert.*
import org.junit.Test

class BrowserActionContractTest {
    private fun request() = JSONObject().put("doc", "original").put("ref", "e1")
        .put("action", "click").put("expect", JSONObject().put("name", "Approved").put("role", "button"))
    private fun node() = JSONObject().put("ref", "e1").put("role", "button").put("name", "Approved").put("nativeMainFrame", true)
    private fun effect() = JSONObject().put("effect", "transmit").put("risk", "high")
        .put("action_url", "https://example.com/").put("method", "post")
        .put("enctype", "application/x-www-form-urlencoded").put("payload_fields", JSONArray())
    private fun approval() = JSONObject().put("url", "https://example.com/").put("method", "post")
        .put("enctype", "application/x-www-form-urlencoded")
        .put("digest", "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945")

    @Test fun firstReadyDoesNotRetireAnUndispatchedReadAfterCloseAndReopen() {
        val oldQueue = BrowserCallQueue<BrowserReplyOwner>()
        val old = BrowserReplyOwner("old", "old-document")
        oldQueue.offer(old)
        oldQueue.drain().forEach { assertTrue(it.settle()) }

        val nextQueue = BrowserCallQueue<BrowserReplyOwner>()
        val waiting = BrowserReplyOwner("new")
        nextQueue.offer(waiting)
        assertFalse(waiting.displacedBy("new-document"))
        assertFalse(waiting.settled)
        val dispatched = BrowserReplyOwner(waiting.id, "new-document")
        assertFalse(dispatched.displacedBy("new-document"))
        assertTrue(dispatched.displacedBy("replacement-document"))
        assertFalse(dispatched.accepts("old", "old-document", true))
        assertTrue(dispatched.accepts("new", "new-document", true))
    }

    @Test fun dispatchedThenDisplacedThenCommittedReportsObservedNavigation() {
        val owner = BrowserReplyOwner("click", "original")
        owner.recordInputDispatch()
        assertTrue(owner.displacedBy("replacement"))
        val receipt = owner.navigationResult("replacement", "https://example.com/arrived")!!
        assertEquals("OK", receipt.getString("code"))
        assertTrue(receipt.getBoolean("navigated"))
        assertEquals("replacement", receipt.getString("doc"))
        assertEquals("https://example.com/arrived", receipt.getString("url"))
        assertTrue(owner.settle())
        assertNull(owner.navigationResult("third", "https://example.com/later"))
    }

    @Test fun dispatchedWithoutCommitRemainsUnknownAtDeadline() {
        val owner = BrowserReplyOwner("click", "original")
        assertFalse(owner.awaitsNavigation("TIMEOUT"))
        owner.recordInputDispatch()
        assertTrue(owner.awaitsNavigation("TIMEOUT"))
        assertFalse(owner.awaitsNavigation("NOT_VISIBLE"))
        assertFalse(owner.awaitsNavigation("COVERED"))
        assertNull(owner.navigationResult("original", "https://example.com/"))
        assertTrue(owner.settle()) // the deadline owns the unknown terminal reply
        assertFalse(owner.awaitsNavigation("TIMEOUT"))
        assertNull(owner.navigationResult("replacement", "https://example.com/arrived"))
    }

    @Test fun refusedOrNeverDispatchedCannotBorrowNavigation() {
        val owner = BrowserReplyOwner("refused", "original")
        assertNull(owner.navigationResult("replacement", "https://example.com/arrived"))
        assertTrue(owner.settle()) // a refusal is terminal
        owner.recordInputDispatch() // late/foreign receipt has no authority
        assertNull(owner.navigationResult("replacement", "https://example.com/arrived"))
        assertEquals("STALE_REF", BrowserActionContract.reject("replacement", request(), node(), null))
        val waiting = BrowserReplyOwner("queued")
        assertNull(waiting.navigationResult("replacement", "https://example.com/arrived"))
    }

    @Test fun forgedInputReceiptsCannotGrantNavigation() {
        fun rejected(id: String = "operation", doc: String = "original", main: Boolean = true,
                     seq: Any? = 7L, expected: Long = 7, method: String = "act", action: String = "click",
                     settled: Boolean = false) {
            val owner = BrowserReplyOwner("operation", "original")
            if (settled) owner.settle()
            assertFalse(owner.receiveInput(id, doc, main, seq, expected, method, action))
            assertNull(owner.navigationResult("replacement", "https://example.com/"))
        }
        rejected(id = "other-operation")
        rejected(doc = "other-document")
        rejected(main = false)
        rejected(seq = 6) // replayed sequence
        rejected(seq = 8) // future sequence
        rejected(seq = "7")
        rejected(seq = 7.5)
        rejected(seq = 7.0)
        rejected(seq = null)
        rejected(seq = 0, expected = 0) // never dispatched
        rejected(method = "snapshot")
        for (action in listOf("hover", "check", "select", "scroll", "scrollIntoView", "unknown")) rejected(action = action)
        rejected(settled = true) // after refusal, cancellation or deadline
        for (action in listOf("click", "press", "fill", "type")) {
            val owner = BrowserReplyOwner("operation", "original")
            assertTrue(owner.receiveInput("operation", "original", true, 7, 7, "act", action))
            assertFalse(owner.receiveInput("operation", "original", true, 7, 7, "act", action))
            assertNotNull(owner.navigationResult("replacement", "https://example.com/"))
        }
    }

    @Test fun providerFeatureIsRequiredWithNoPageWorldFallback() {
        assertFalse(BrowserActionContract.actionsAvailable(false))
        assertTrue(BrowserActionContract.actionsAvailable(true))
    }

    @Test fun exactDocumentAndTargetAreRequired() {
        assertNull(BrowserActionContract.reject("original", request(), node(), null))
        assertEquals("STALE_REF", BrowserActionContract.reject("replaced", request(), node(), null))
        assertEquals("STALE_REF", BrowserActionContract.reject("original", request(), null, null))
        assertEquals("STALE_REF", BrowserActionContract.reject("original", request(), node().put("ref", "e2"), null))
        assertEquals("STALE_REF", BrowserActionContract.reject("original", request(), node().put("name", "Changed"), null))
        assertEquals("STALE_REF", BrowserActionContract.reject("original", request(), node().put("role", "link"), null))
    }

    @Test fun childFramesCannotBorrowTheMainFrameOwner() {
        assertEquals("FRAME_UNAVAILABLE", BrowserActionContract.reject("original", request(), node().put("nativeMainFrame", false), null))
    }

    @Test fun nullSensitivityIsNotASecretClassification() {
        assertNull(BrowserActionContract.reject("original", request().put("action", "type"), node(), null))
        assertNull(BrowserActionContract.reject("original", request().put("action", "type"), node().put("sensitive", JSONObject.NULL), null))
    }

    @Test fun sensitiveInputCannotBorrowClickApproval() {
        assertEquals("NEEDS_USER", BrowserActionContract.reject("original", request().put("action", "type"), node().put("sensitive", "credential"), null))
    }

    @Test fun secretFieldsPermitNavigationKeysAndSelectionButNeverEditing() {
        val secret = node().put("sensitive", "credential")
        for (key in listOf("x", " ", "Space", "Backspace", "Delete")) {
            assertEquals(key, "NEEDS_USER", BrowserActionContract.reject("original",
                request().put("action", "press").put("key", key), secret, null))
        }
        for (key in listOf("Enter", "Tab", "Escape", "ArrowDown", "ArrowUp", "ArrowLeft", "ArrowRight", "Home", "End", "PageDown", "PageUp")) {
            assertNull(key, BrowserActionContract.reject("original",
                request().put("action", "press").put("key", key), secret, null))
        }
        assertNull(BrowserActionContract.reject("original", request().put("action", "select"), secret, null))
    }

    @Test fun approvalMustMatchTheRetainedPayloadExactly() {
        assertEquals("NEEDS_USER", BrowserActionContract.reject("original", request(), node(), effect()))
        assertNull(BrowserActionContract.reject("original", request().put("approvedSubmit", approval()), node(), effect()))
        for (field in listOf("url", "method", "enctype", "digest")) {
            assertEquals(field, "STALE_REF", BrowserActionContract.reject("original",
                request().put("approvedSubmit", approval().put(field, "changed")), node(), effect()))
        }
        assertEquals("STALE_REF", BrowserActionContract.reject("original", request().put("approvedSubmit", approval()), node(),
            effect().put("payload_fields", JSONArray("[[\"x\",\"changed\"]]"))))
    }

    @Test fun invalidPayloadClassificationCannotBorrowApproval() {
        assertEquals("INVALID", BrowserActionContract.reject("original", request().put("approvedSubmit", approval()),
            node(), effect().put("code", "INVALID")))
    }

    @Test fun confirmedNonPostPaymentUsesDesktopAdmissionRule() {
        // The facade confirms payment risk, but attaches approvedSubmit only for POST transmit.
        assertNull(BrowserActionContract.reject("original", request(), node(),
            effect().put("effect", "toggle").put("risk", "payment").put("method", "get")))
        assertNull(BrowserActionContract.reject("original", request().put("action", "type"),
            node().put("sensitive", "personal"), null))
        assertEquals("NEEDS_USER", BrowserActionContract.reject("original", request().put("action", "type"),
            node().put("sensitive", "payment"), null))
    }

    @Test fun approvedFocusedEnterUsesTheClassifiedKeyBeforeAddingTargetRef() {
        val input = JSONObject().put("doc", "original").put("action", "press").put("key", "Enter")
        val classified = mapOf(BrowserActionContract.effectKey(input) to effect())
        val retained = BrowserActionContract.effectForAct(input, node(), classified)
        assertSame(classified.values.single(), retained)
        assertEquals("e1", input.getString("ref"))
        input.remove("expect")
        input.put("approvedSubmit", approval())
        assertNull(BrowserActionContract.reject("original", input, node(), retained))
    }

    @Test fun repliesMustMatchIdDocumentAndMainFrameAndSettleOnlyOnce() {
        val owner = BrowserReplyOwner("one", "document")
        assertFalse(owner.accepts("two", "document", true))
        assertFalse(owner.accepts("one", "changed", true))
        assertFalse(owner.accepts("one", "document", false))
        assertFalse(owner.settled)
        assertTrue(owner.accepts("one", "document", true))
        assertTrue(owner.settle())
        assertFalse(owner.accepts("one", "document", true))
        assertFalse(owner.settle())
    }

    @Test fun lateReplyCannotSettleTheNextQueuedOwner() {
        val queue = BrowserCallQueue<BrowserReplyOwner>(2)
        val first = BrowserReplyOwner("first", "doc")
        val next = BrowserReplyOwner("next", "doc")
        queue.offer(first); queue.offer(next)
        assertTrue(first.settle()) // deadline, dialog still open
        assertTrue(queue.remove(first))
        assertSame(next, queue.active)
        assertFalse(queue.active!!.accepts("first", "doc", true))
        assertFalse(next.settled)
        assertTrue(next.accepts("next", "doc", true))
    }

    @Test fun replacedDocumentReleasesSnapshotWithoutWaitingForItsDeadline() {
        val queue = BrowserCallQueue<BrowserReplyOwner>()
        val snapshot = BrowserReplyOwner("snapshot", "old-document")
        val waiting = BrowserReplyOwner("next-read", "new-document")
        queue.offer(snapshot); queue.offer(waiting)
        // The ready callback retires the old owner before dispatching the
        // queued read against the newly announced private document.
        assertTrue(snapshot.settle())
        assertTrue(queue.remove(snapshot))
        assertSame(waiting, queue.active)
        assertFalse(snapshot.accepts("snapshot", "old-document", true))
        assertFalse(waiting.accepts("snapshot", "old-document", true))
        assertTrue(waiting.accepts("next-read", "new-document", true))
        assertFalse(snapshot.settle()) // late timeout cannot cancel next read
        assertFalse(waiting.settled)
    }

    @Test fun heldDialogQueuesCallsInOrderWithABoundAndStopDrainsAll() {
        val queue = BrowserCallQueue<BrowserReplyOwner>(2)
        val action = BrowserReplyOwner("dialog", "doc")
        val read = BrowserReplyOwner("snapshot", "doc")
        val later = BrowserReplyOwner("later", "doc")
        assertTrue(queue.offer(action)); assertTrue(queue.offer(read)); assertTrue(queue.offer(later))
        assertFalse(queue.offer(BrowserReplyOwner("overflow", "doc")))
        assertSame(action, queue.active)
        assertTrue(action.settle()); assertTrue(queue.remove(action))
        assertSame(read, queue.active)
        val closed = queue.drain()
        assertEquals(listOf(read, later), closed)
        closed.forEach { assertTrue(it.settle()); assertFalse(it.settle()) }
        assertNull(queue.active)
    }

    @Test fun queuedDeadlineDoesNotReleaseTheActiveOwner() {
        val queue = BrowserCallQueue<BrowserReplyOwner>()
        val action = BrowserReplyOwner("action", "doc")
        val read = BrowserReplyOwner("read", "doc")
        queue.offer(action); queue.offer(read)
        assertTrue(read.settle()); assertFalse(queue.remove(read))
        assertSame(action, queue.active)
        assertFalse(action.settled)
    }

    @Test fun onlyOneOutcomeCanReleaseTheOwner() {
        for (first in listOf("reply", "stop", "timeout", "navigation")) {
            val owner = BrowserReplyOwner()
            assertTrue(first, owner.settle())
            assertFalse("late result after $first", owner.settle())
            assertTrue(owner.settled)
        }
    }

    @Test fun everyNativeReplyIsOneJsonText() {
        // A bare string page result would reach Dart unquoted and fail
        // jsonDecode with an untyped FormatException.
        for (value in listOf<Any?>("Ready", "a \"quoted\" line\nnext", "", "123", null, JSONObject.NULL, true, 7, 2.5,
                JSONObject().put("code", "OK"), JSONArray().put("e1"))) {
            val reply = BrowserActionContract.replyJson(value)
            val decoded = JSONTokener(reply).nextValue()
            when (value) {
                null, JSONObject.NULL -> assertEquals(JSONObject.NULL, decoded)
                // org.json would also read a bare word; Dart's jsonDecode does not.
                is String -> {
                    assertTrue(reply, reply.startsWith("\"") && reply.endsWith("\""))
                    assertEquals(value, decoded as String)
                }
                // org.json reads decimals back as BigDecimal; compare the text.
                else -> assertEquals(value.toString(), decoded.toString())
            }
        }
    }

    @Test fun continuationTextDoesNotClearTheNativeTargetCache() {
        assertFalse(BrowserActionContract.shouldReplaceSnapshotCache(JSONObject().put("isContinuation", true)))
        assertTrue(BrowserActionContract.shouldReplaceSnapshotCache(JSONObject().put("scanChunk", true)))
        assertTrue(BrowserActionContract.shouldReplaceSnapshotCache(JSONObject()))
    }

}
