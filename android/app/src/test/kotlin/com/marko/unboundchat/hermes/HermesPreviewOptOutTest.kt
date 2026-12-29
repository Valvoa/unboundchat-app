// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.Rule
import org.junit.rules.TemporaryFolder

class HermesPreviewOptOutTest {
    @get:Rule val temporary = TemporaryFolder()
    private val signal = HermesSignal(
        HermesSignalKind.WAKE, "unbound_relay_event", "gw-private", "conversation", "event", 2, "final", e2e = true,
    )
    private val hint = HermesE2eWake("gw-private", "ab".repeat(16), 1, 2).signal()
    private val preview = HermesPreview("event", "final", "Title", "Sender", "Content", null)
    private val owner = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    private val successor = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
    private val now = System.currentTimeMillis()

    @Before fun resetDelivery() {
        HermesPreviewDelivery.clearShown()
        HermesPreviewDelivery.clearDismissedForTest()
    }

    @Test fun playPreviewsOffWithCloseLost() = closesWithLostCall("device_choice_at_handoff")
    @Test fun fossPreviewsOffWithCloseLost() = closesWithLostCall("device_choice_at_handoff")
    @Test fun playDeviceSignOutWithCloseLost() = closesWithLostCall("cutover_at_handoff")
    @Test fun fossDeviceSignOutWithCloseLost() = closesWithLostCall("cutover_at_handoff")
    @Test fun playGlobalSignOutWithCloseLost() = closesWithLostCall("cutover_at_handoff")
    @Test fun fossGlobalSignOutWithCloseLost() = closesWithLostCall("cutover_at_handoff")

    private fun closesWithLostCall(decision: String) {
        val marker = File(temporary.newFolder(), "hermes_preview_veto")
        marker.writeText("on\nnone\n")
        val fixture = Fixture(account = "old-account")
        val legacy = signal.copy(gatewayId = "legacy", e2e = false)
        val origin = "https://hermes.unboundchat.net"
        assertTrue(fixture.store.setEnabled(true))
        assertTrue(fixture.store.set(HermesPreviewCredential("legacy", "device", "fixture", now + 60_000, origin)))
        assertTrue(fixture.store.receive(legacy))
        val job = requireNotNull(fixture.store.job(legacy, now))
        val fetchedLegacy = requireNotNull(fixture.store.credential(job, now))
        val record = fixture.record.encoded
        val payloads = listOf(decision, "none").mapNotNull(::decodeHandoff)
        assertTrue(payloads.isNotEmpty())
        val posts = mutableListOf<Submission>()
        fun submit(candidate: HermesSignal) {
            submitHermesPreview({ true }, { readHermesPreviewVeto(marker) }) { posts += fixture.submission(candidate) }
        }
        marker.writeText(if (decision == "device_choice_at_handoff") "off\nnone\n" else "on\nterminal\n")
        assertEquals(record, fixture.record.encoded)
        fixture.restart { readHermesPreviewVeto(marker) }
        assertEquals(null, fixture.store.credential(job, now))
        for ((candidate, _) in payloads) submit(candidate)
        submit(job.signal.copy(gatewayId = fetchedLegacy.gatewayId))
        assertEquals("private notify attempts after durable decision with close lost", 0, posts.size)
    }

    @Test fun finalReadFollowsExistsAndAllowsOnlyOneInFlightSubmission() {
        val marker = File(temporary.newFolder(), "hermes_preview_veto")
        marker.writeText("on\nnone\n")
        var attempts = 0
        assertFalse(submitHermesPreview({
            marker.writeText("off\nnone\n")
            true
        }, { readHermesPreviewVeto(marker) }) { attempts++ })
        assertEquals(0, attempts)

        marker.writeText("on\nnone\n")
        assertTrue(submitHermesPreview({ true }, {
            val admitted = readHermesPreviewVeto(marker)
            marker.writeText("off\nnone\n")
            admitted
        }) { attempts++ })
        assertFalse(submitHermesPreview({ true }, { readHermesPreviewVeto(marker) }) { attempts++ })
        assertEquals(1, attempts)
    }

    @Test fun terminalRetiresUnprovenAuthorityAndCanBeReplayed() {
        for ((prior, next) in listOf("old-account" to "old-account", null to null, "old-account" to null)) {
            val fixture = Fixture(account = prior)
            val lateFetch = fixture.captureRecovery()
            assertTrue("cutover must retire the authority actually present",
                fixture.store.admitOwner(next, successor, null, deviceEnabled = true, terminal = true))
            lateFetch()
            assertTrue(fixture.posts.isEmpty())
            assertTrue(fixture.genericPosts.isEmpty())
            assertFalse(fixture.depart())
            assertTrue(fixture.store.admitOwner(next, successor, null, deviceEnabled = true, terminal = true))
            fixture.restart()
            assertTrue("fresh candidate after commit without marker clear",
                fixture.store.admitOwner(next, owner, successor, deviceEnabled = true, terminal = true))
        }
        for (prior in listOf(null, "old-account")) {
            val record = Record()
            val store = HermesPreviewStore(record, "https://hermes.unboundchat.net")
            if (prior != null) assertTrue(store.setAccount(prior))
            assertTrue("fresh or pre-fix account-only record",
                store.admitOwner(prior, successor, null, deviceEnabled = true, terminal = true))
        }
        val ownerless = Record()
        val store = HermesPreviewStore(ownerless, "https://hermes.unboundchat.net")
        ownerless.failInvalidation = true
        assertFalse(store.setDeviceChoice(false, true))
        ownerless.failInvalidation = false
        assertTrue("ownerless fail-closed record",
            store.admitOwner(null, successor, null, deviceEnabled = true, terminal = true))

        var terminal = false
        val marked = HermesPreviewStore(Record(), "https://hermes.unboundchat.net", hasTerminalVeto = { terminal })
        assertFalse(marked.admitOwner(null, successor, null, deviceEnabled = true, terminal = true))
        terminal = true
        assertTrue(marked.admitOwner(null, successor, null, deviceEnabled = true, terminal = true))
    }

    @Test fun unreadableRecordRecoversOnlyOnForegroundAdmission() {
        val origin = "https://hermes.unboundchat.net"
        val fixture = Fixture(account = "old-account")
        val saved = fixture.record.encoded
        fixture.record.readFailure = true
        fixture.restart()
        fixture.record.operations.clear()
        assertTrue(fixture.store.receive(signal))
        assertFalse(fixture.store.allowsLocal(signal))
        assertEquals(saved, fixture.record.encoded)
        assertTrue(fixture.record.operations.isEmpty())
        assertFalse(fixture.store.admitOwner("old-account", successor, null, deviceEnabled = true))
        assertEquals(listOf("read"), fixture.record.operations)
        fixture.record.readFailure = false
        assertTrue(fixture.store.admitOwner("old-account", successor, null, deviceEnabled = true))
        assertTrue(fixture.store.isE2e("gw-private"))

        val record = Record().apply { encoded = "broken" }
        val store = HermesPreviewStore(record, origin)
        record.operations.clear()
        assertTrue(store.admitOwner("old-account", successor, null, deviceEnabled = true))
        assertEquals(listOf("read", "key", "record", "write", "write"), record.operations)
        assertFalse(JSONObject(record.writes.first()).getBoolean("enabled"))

        for (failedStep in listOf("key", "record", "write")) {
            val failed = Record().apply { encoded = "broken"; failure = failedStep }
            val unrepaired = HermesPreviewStore(failed, origin)
            assertFalse(failedStep, unrepaired.admitOwner("old-account", successor, null, deviceEnabled = true))
            assertFalse(unrepaired.acceptsOwner("old-account", successor))
            assertFalse(unrepaired.vetoAllows())
            assertTrue(failed.writes.isEmpty())
            failed.failure = null
            assertTrue(unrepaired.admitOwner("old-account", successor, null, deviceEnabled = true))
            assertFalse(JSONObject(failed.writes.first()).getBoolean("enabled"))
        }
    }

    @Test fun failedRequiredRotationKeepsRecordClosedUntilRetried() {
        val fixture = Fixture(account = "old-account")
        val origin = "https://hermes.unboundchat.net"
        assertTrue(fixture.store.set(HermesPreviewCredential("legacy", "device", "fixture", now + 60_000, origin)))
        fixture.record.failure = "key"
        assertFalse(fixture.depart())
        assertFalse(fixture.store.vetoAllows())
        assertEquals(0, JSONObject(fixture.record.encoded!!).getJSONObject("credentials").length())
        assertFalse(fixture.clear(emptyMap<String, Any>()))
        fixture.record.failure = null
        assertTrue(fixture.clear(emptyMap<String, Any>()))
        assertTrue(fixture.store.vetoAllows())
    }

    @Test fun erasureRotatesBeforeTheCompanionClearCanBecomeANoop() {
        val origin = "https://hermes.unboundchat.net"
        for (closeFirst in listOf(true, false)) {
            val fixture = Fixture(account = "old-account")
            assertTrue(fixture.store.set(HermesPreviewCredential("legacy", "device", "fixture", now + 60_000, origin)))
            fixture.record.operations.clear()
            if (closeFirst) assertTrue(fixture.depart()) else assertTrue(fixture.clear(emptyMap<String, Any>()))
            assertEquals("first erasure rotates the credential key", 1, fixture.record.operations.count { it == "key" })
            if (closeFirst) assertTrue(fixture.clear(emptyMap<String, Any>())) else assertTrue(fixture.depart())
            assertEquals(1, fixture.record.operations.count { it == "key" })
        }
    }

    @Test fun erasureDiscardsUnreadableRecordWithoutRereadingIt() {
        val erase = listOf<(HermesPreviewStore) -> Boolean>(
            { it.setDeviceChoice(false, false) },
            { it.setAccount("incoming-account") },
            { it.clear(null) },
            { it.admitOwner(null, successor, null, deviceEnabled = true, terminal = true) },
        )
        for (action in erase) {
            val record = Record().apply { encoded = "broken" }
            val store = HermesPreviewStore(record, "https://hermes.unboundchat.net")
            record.operations.clear()
            assertTrue(action(store))
            assertEquals(listOf("key", "record"), record.operations.take(2))
            assertFalse("erasure may not attempt to decrypt", "read" in record.operations)
        }
    }

    @Test fun ordinaryRestartPreservesBothAuthoritiesWithoutRemint() {
        val fixture = Fixture(account = "old-account")
        val legacy = signal.copy(gatewayId = "legacy", e2e = false)
        val origin = "https://hermes.unboundchat.net"
        assertTrue(fixture.store.setEnabled(true))
        assertTrue(fixture.store.set(HermesPreviewCredential("legacy", "device", "fixture", now + 60_000, origin)))
        assertTrue(fixture.store.receive(legacy))
        assertTrue(fixture.store.receive(signal))
        val legacyJob = requireNotNull(fixture.store.job(legacy, now))
        val e2eJob = requireNotNull(fixture.store.job(signal, now))
        fixture.restart()
        assertTrue(fixture.store.setAccount("old-account"))
        assertTrue(fixture.store.admitOwner("old-account", successor, null, deviceEnabled = true))
        assertEquals("fixture", fixture.store.credential(legacyJob, now)?.credential)
        assertTrue(fixture.store.allowsE2e(e2eJob))
    }

    @Test fun rearmingTheSameAccountDoesNotRestoreErasedLegacyCredentials() {
        val fixture = Fixture(account = "old-account")
        val legacy = signal.copy(gatewayId = "legacy", e2e = false)
        val origin = "https://hermes.unboundchat.net"
        val credential = HermesPreviewCredential("legacy", "device", "fixture", now + 60_000, origin)
        assertTrue(fixture.store.setEnabled(true))
        assertTrue(fixture.store.set(credential))
        assertTrue(fixture.store.receive(legacy))
        val previous = requireNotNull(fixture.store.job(legacy, now))
        assertTrue(fixture.depart())
        assertTrue(fixture.store.admitOwner("old-account", successor, owner, deviceEnabled = true))
        assertFalse(fixture.depart())
        assertTrue(fixture.store.receive(legacy))
        assertEquals(null, fixture.store.job(legacy, now))
        assertTrue(fixture.store.set(credential))
        assertEquals(null, fixture.store.credential(previous, now))
        assertTrue(fixture.store.job(legacy, now) != null)
    }

    private fun captureDirectory(): File = listOf(File("../../build"), File("../build"), File("build"))
        .map { File(it, "hermes-preview-handoff") }.first { it.isDirectory }

    private fun readHandoff(name: String, directory: File = captureDirectory()): Map<*, *> =
        JSONObject(File(directory, "$name.json").readText()).let { channelValue(it) as Map<*, *> }

    private fun channelValue(value: Any): Any? = when (value) {
        JSONObject.NULL -> null
        is JSONObject -> value.keys().asSequence().associateWith { channelValue(value.get(it)) }
        is JSONArray -> (0 until value.length()).map { channelValue(value.get(it)) }
        else -> value
    }

    private fun decodeHandoff(name: String): Pair<HermesSignal, HermesPreview>? {
        val complete = decodeHermesPreviewComplete(readHandoff(name), false, "gw-vector")
        if (name == "none") assertEquals("shown", complete.outcome)
        else assertEquals("http_204", complete.outcome)
        return complete.preview
    }

    @Test fun dartCompleteCaptureMatchesProductionDecoder() {
        val shown = readHandoff("none")
        assertEquals("shown", decodeHermesPreviewComplete(shown, false, "gw-vector").outcome)
        assertEquals("PRIVATE_DECRYPTED_ANSWER", requireNotNull(decodeHandoff("none")).second.text)
        for (name in listOf("device_choice_at_handoff", "cutover_at_handoff")) {
            val reply = readHandoff(name)
            val complete = decodeHermesPreviewComplete(reply, false, "gw-vector")
            assertEquals("http_204", complete.outcome)
            assertEquals(null, reply["preview"])
            assertEquals(null, complete.preview)
        }
        val recovery = readHandoff("recovery_cutover_at_handoff")
        val complete = decodeHermesPreviewComplete(recovery, true, "gw-vector")
        assertEquals("http_204", complete.outcome)
        assertEquals(emptyList<HermesRecoveredPreview>(), complete.recovered)
        val malformed = shown.entries.associate { it.key to it.value } + ("extra" to true)
        assertEquals("malformed_body", decodeHermesPreviewComplete(malformed, false, "gw-vector").outcome)
    }

    @Test fun missingCaptureFails() {
        org.junit.Assert.assertThrows(java.io.FileNotFoundException::class.java) {
            readHandoff("none", temporary.newFolder())
        }
    }

    @Test fun malformedCaptureFails() {
        val directory = temporary.newFolder()
        File(directory, "none.json").writeText("{")
        org.junit.Assert.assertThrows(org.json.JSONException::class.java) {
            readHandoff("none", directory)
        }
    }

    @Test fun `opt out closes before a held mirror and its companion clear`() {
        val fixture = Fixture()
        assertTrue(fixture.choice(false))
        assertTrue(fixture.clear(emptyMap<String, String>()))
        fixture.deliver()
        assertEquals("private submissions before the mirror", emptyList<Submission>(), fixture.posts)
        assertTrue(fixture.store.setE2eContext(null, listOf("gw-private"), false))
    }

    @Test fun `opt out closes after mirror failure through late enable and reload`() {
        val fixture = Fixture()
        assertTrue(fixture.choice(false))
        // A failed foreground mirror never invokes the context operation.
        fixture.deliver()
        assertEquals("private submissions after mirror failure", emptyList<Submission>(), fixture.posts)
        assertTrue(fixture.store.setE2eContext(null, listOf("gw-private"), true))
        fixture.restart()
        fixture.deliver()
        assertEquals("private submissions after late mirror and reload", emptyList<Submission>(), fixture.posts)
    }

    @Test fun `Guest with admitted context and device on publishes in either order`() {
        for (choiceFirst in listOf(false, true)) {
            val fixture = Fixture(seed = false)
            if (choiceFirst) assertTrue(fixture.choice(true))
            assertTrue(fixture.store.setE2eContext(null, listOf("gw-private"), true))
            if (!choiceFirst) assertTrue(fixture.choice(true))
            assertFalse(fixture.store.isEnabled())
            fixture.deliver()
            assertEquals(listOf(fixture.submission(signal)), fixture.posts)
        }
    }

    @Test fun `pre-field Guest record stays closed until saved choice reconciliation`() {
        val fixture = Fixture()
        fixture.record.encoded = JSONObject(fixture.record.encoded!!).apply {
            remove("devicePreviewsEnabled")
        }.toString()
        fixture.restart()
        fixture.deliver()
        assertEquals("private submissions from pre-field record", emptyList<Submission>(), fixture.posts)
        assertTrue(fixture.choice(true))
        fixture.deliver()
        assertEquals(listOf(fixture.submission(signal)), fixture.posts)
    }

    @Test fun `held recovery fetch cannot post after the departure close reply`() {
        val fixture = Fixture(account = "old-account")
        val releaseFetch = fixture.captureRecovery()
        assertTrue(fixture.depart())
        releaseFetch()
        assertEquals("generic submissions for the recovered event", emptyList<Submission>(), fixture.genericPosts)
        assertEquals("private submissions for the recovered event", emptyList<Submission>(), fixture.posts)
    }

    @Test fun `held recovery fetch cannot post after a scoped clear of its gateway`() {
        val fixture = Fixture(account = "old-account")
        val captured = requireNotNull(fixture.store.recoveryAuthority())
        val releaseFetch = fixture.captureRecovery()
        assertTrue(fixture.clear(mapOf("gatewayId" to "gw-private")))
        assertFalse(fixture.store.allowsRecovery(captured))
        releaseFetch()
        assertEquals("generic submissions for the recovered event", emptyList<Submission>(), fixture.genericPosts)
        assertEquals("private submissions for the recovered event", emptyList<Submission>(), fixture.posts)
    }

    @Test fun `held recovery fetch still posts after a scoped clear of another gateway`() {
        val fixture = Fixture(account = "old-account")
        val captured = requireNotNull(fixture.store.recoveryAuthority())
        val releaseFetch = fixture.captureRecovery()
        assertTrue(fixture.clear(mapOf("gatewayId" to "gw-other")))
        assertTrue(fixture.store.allowsRecovery(captured))
        releaseFetch()
        assertEquals(listOf(fixture.submission(signal)), fixture.genericPosts)
        assertEquals(listOf(fixture.submission(signal)), fixture.posts)
    }

    @Test fun `a retired mirror and close cannot change the Guest successor`() {
        val fixture = Fixture(account = "old-account")
        assertTrue(fixture.depart())
        assertFalse(fixture.store.acceptsOwner("old-account", owner))
        assertTrue(fixture.store.admitOwner(null, successor, owner))
        assertTrue(fixture.store.acceptsOwner(null, successor))
        assertFalse(fixture.store.acceptsOwner("old-account", owner))
        assertFalse(fixture.depart())
        assertTrue(fixture.store.acceptsOwner(null, successor))
    }

    @Test fun `Guest admission invalidates the predecessor held at the recovery boundary`() {
        val fixture = Fixture(account = "old-account")
        val releaseFetch = fixture.captureRecovery()
        assertTrue(fixture.store.admitOwner(null, successor, owner))
        releaseFetch()
        assertTrue(fixture.genericPosts.isEmpty())
        assertTrue(fixture.posts.isEmpty())
    }

    @Test fun `startup reconciles a close whose write and invalidations all failed`() {
        val fixture = Fixture(account = "old-account")
        fixture.record.failInvalidation = true
        val releaseFetch = fixture.captureRecovery()
        assertFalse(fixture.depart())
        assertEquals(listOf("write", "key", "record"), fixture.record.failures)
        releaseFetch()
        assertTrue(fixture.posts.isEmpty())
        fixture.restart()
        assertTrue(fixture.store.acceptsOwner("old-account", owner))
        fixture.record.failInvalidation = false
        assertTrue(fixture.store.admitOwner(null, successor, owner, deviceEnabled = true))
        assertTrue(fixture.store.admitOwner(null, successor, owner, deviceEnabled = true))
        assertFalse(fixture.store.acceptsOwner("old-account", owner))
        fixture.restart()
        assertFalse(fixture.store.acceptsOwner("old-account", owner))
    }

    @Test fun `an empty remint drain makes no record write`() {
        val fixture = Fixture(account = "old-account")
        fixture.record.operations.clear()
        assertEquals(emptyList<String>(), fixture.store.drainRemintRequests())
        assertTrue(fixture.record.operations.isEmpty())

        fixture.restart()
        fixture.record.operations.clear()
        assertEquals(emptyList<String>(), fixture.store.drainRemintRequests())
        assertTrue(fixture.record.operations.isEmpty())
    }

    @Test fun `a pending remint drains once with one write`() {
        val fixture = Fixture(account = "old-account")
        val origin = "https://hermes.unboundchat.net"
        assertTrue(fixture.store.set(HermesPreviewCredential("legacy", "device", "fixture", now + 60_000, origin)))
        fixture.store.requestRemint("legacy")
        fixture.record.operations.clear()
        assertEquals(listOf("legacy"), fixture.store.drainRemintRequests())
        assertEquals(listOf("write"), fixture.record.operations)

        fixture.restart()
        fixture.record.operations.clear()
        assertEquals(emptyList<String>(), fixture.store.drainRemintRequests())
        assertTrue(fixture.record.operations.isEmpty())
    }

    @Test fun `an empty drain still rewrites a record whose close and invalidations failed`() {
        val fixture = Fixture(account = "old-account")
        fixture.record.failInvalidation = true
        assertFalse(fixture.depart())
        fixture.record.failInvalidation = false
        fixture.record.operations.clear()
        assertEquals(emptyList<String>(), fixture.store.drainRemintRequests())
        assertEquals(listOf("write"), fixture.record.operations)

        fixture.restart()
        assertFalse(fixture.store.acceptsOwner("old-account", owner))
    }

    @Test fun `departure cancels a preview posted while close was queued`() {
        val fixture = Fixture(account = "old-account")
        fixture.captureRecovery().invoke()
        assertEquals(listOf(fixture.submission(signal)), fixture.active.toList())
        assertTrue(fixture.depart())
        assertTrue(fixture.active.isEmpty())
        assertEquals(listOf(fixture.submission(signal)), fixture.cancelled)
    }

    private data class Submission(val tag: String, val id: Int, val event: String?)

    private class Record : HermesPreviewTestRecord {
        var encoded: String? = null
        var readFailure = false
        var failure: String? = null
        var failInvalidation = false
        val failures = mutableListOf<String>()
        val operations = mutableListOf<String>()
        val writes = mutableListOf<String>()
        override fun read(): String? {
            operations += "read"
            check(!readFailure)
            return encoded
        }
        override fun write(record: String): Boolean {
            operations += "write"
            if (failInvalidation || failure == "write") { failures += "write"; return false }
            writes += record
            encoded = record
            return true
        }
        override fun deleteKey() {
            operations += "key"
            if (failInvalidation || failure == "key") { failures += "key"; error("fixture key failure") }
        }
        override fun remove(): Boolean {
            operations += "record"
            if (failInvalidation || failure == "record") { failures += "record"; return false }
            encoded = null
            return true
        }
    }

    private inner class Fixture(val account: String? = null, seed: Boolean = true) {
        val record = Record()
        var store = HermesPreviewStore(record, "https://hermes.unboundchat.net")
        val posts = mutableListOf<Submission>()
        val genericPosts = mutableListOf<Submission>()
        val active = linkedSetOf<Submission>()
        val cancelled = mutableListOf<Submission>()
        private val alerts = mutableSetOf<Submission>()
        private val notifier = object : HermesPreviewNotifications {
            override fun exists(signal: HermesSignal) = submission(signal) in alerts
            override fun isForeground() = false
            override fun showsPreview(signal: HermesSignal) = submission(signal) in active
            override fun replace(signal: HermesSignal, preview: HermesPreview) {
                val submitted = submission(signal)
                posts += submitted
                active += submitted
            }
        }

        init {
            assertTrue(store.admitOwner(account, owner, null))
            if (seed) {
                assertTrue(store.setE2eContext(account, listOf("gw-private"), true))
                assertTrue(choice(true))
            }
        }

        fun submission(signal: HermesSignal) =
            Submission(notificationTagFor(signal), notificationIdFor(signal), signal.eventId)

        fun restart(vetoAllows: () -> Boolean = { true }) {
            store = HermesPreviewStore(record, "https://hermes.unboundchat.net", vetoAllows)
        }

        private fun privacyChanged(mutate: (HermesPreviewStore) -> Boolean): Boolean =
            synchronized(HermesPreviewPolicy.lock) {
                val saved = mutate(store)
                cancelled += active
                active.clear()
                alerts.clear()
                saved
            }

        fun choice(on: Boolean) =
            applyPreviewEnabled(mapOf("devicePreviewsEnabled" to on), false, { store }, ::privacyChanged)

        fun clear(args: Map<*, *>) = applyPreviewClear(args, { store }, ::privacyChanged)

        fun depart() = clear(mapOf("departure" to true, "account" to account, "ownerLifetime" to owner))

        fun deliver() {
            store.receive(signal)
            alerts += submission(signal)
            val job = HermesPreviewJob(signal, store.localGeneration(signal), now)
            val noLegacy = object : HermesPreviewTransport {
                override fun fetch(job: HermesPreviewJob, credential: HermesPreviewCredential): HermesPreview? =
                    error("legacy transport was used")
                override fun cancel() {}
            }
            HermesPreviewRunner(store, noLegacy, notifier) { now }
                .runE2e(job, { store.allowsE2e(job) }) { preview }
        }

        fun captureRecovery(): () -> Unit {
            val authority = requireNotNull(store.recoveryAuthority())
            return {
                publishHermesRecovery(store, authority,
                    listOf(HermesRecoveredPreview(signal, preview, hint)),
                    stopped = { false }, foreground = { false }, cancelWake = {},
                    generic = { candidate, _ ->
                        val submitted = submission(candidate)
                        genericPosts += submitted
                        alerts += submitted
                    },
                    notifier = { notifier })
            }
        }
    }
}
