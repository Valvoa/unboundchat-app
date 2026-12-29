// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import org.junit.Assert.*
import org.junit.Test

class HermesPreviewPolicyTest {
    private val signal = HermesSignal(HermesSignalKind.WAKE, "unbound_relay_event", "g", "c", "e", 2, "final")
    private val credential = HermesPreviewCredential("g", "d", "secret", 100, "https://relay.test")
    private val json = """{"eventId":"e","class":"final","title":"Title","sender":"Sender","text":"Text","mediaKind":null}"""

    @Test fun `local preview validates exact shape types and code point bounds`() {
        val args = mapOf("gatewayId" to "g", "channelId" to "c", "eventId" to "e",
            "eventClass" to "final", "title" to "Title", "sender" to "", "text" to "Hello")
        assertNotNull(HermesPreviewPolicy.localPreview(args))
        for (key in listOf("gatewayId", "channelId", "eventId", "eventClass", "title", "sender")) {
            assertNull(HermesPreviewPolicy.localPreview(args - key))
            assertNull(HermesPreviewPolicy.localPreview(args + (key to 1)))
        }
        for ((key, value) in listOf("gatewayId" to "", "eventId" to "x".repeat(201),
            "eventClass" to "tool", "title" to "x".repeat(81), "sender" to "x".repeat(41),
            "text" to "x".repeat(161), "mediaKind" to "secret.pdf", "extra" to "no")) {
            assertNull(HermesPreviewPolicy.localPreview(args + (key to value)))
        }
        assertNotNull(HermesPreviewPolicy.localPreview(args + ("text" to "😀".repeat(160))))
    }

    @Test fun `generation changes only when stored value changes`() {
        val generation = "old"
        assertEquals(generation, HermesPreviewPolicy.generationAfter(generation, credential, credential.copy()))
        assertEquals(generation, HermesPreviewPolicy.generationAfter(generation, true, true))
        assertEquals(generation, HermesPreviewPolicy.generationAfter(generation, null, null))
        assertNotEquals(generation, HermesPreviewPolicy.generationAfter(generation, credential, credential.copy(credential = "new")))
        assertNotEquals(generation, HermesPreviewPolicy.generationAfter(generation, true, false))
        assertNotEquals(generation, HermesPreviewPolicy.generationAfter(generation, credential, null))
    }

    @Test fun `display strips C0 C1 bidi and zero width controls`() {
        val controls = (0..31).filterNot { Character.isWhitespace(it) } +
            (127..159).filterNot { Character.isWhitespace(it) || it == 0x85 } +
            (0x202a..0x202e) + (0x2066..0x2069) +
            listOf(0x200e, 0x200f, 0x061c, 0x200b, 0x200c, 0x200d, 0x2060, 0xfeff)
        for (code in controls) {
            assertEquals("control $code", "AB",
                HermesPreviewPolicy.sanitize("A${code.toChar()}B", 80, "Generic"))
        }
    }

    @Test fun `display collapses whitespace including newlines and unicode spaces`() {
        assertEquals("A B C", HermesPreviewPolicy.sanitize(" \tA\r\n\u0085\u00a0 B\u2028\u2029\u2003C  ", 80, "Generic"))
    }

    @Test fun `display caps by code point without splitting emoji`() {
        for (cap in listOf(40, 80, 160)) {
            val prefix = "x".repeat(cap - 1)
            assertEquals(prefix + "😀", HermesPreviewPolicy.sanitize(prefix + "😀z", cap, "Generic"))
        }
    }

    @Test fun `empty cleaned fields use their generic fallback`() {
        for (fallback in listOf("Generic title", "Generic line")) {
            assertEquals(fallback, HermesPreviewPolicy.sanitize("\u0000\u0080\u202e\u200b\n ", 80, fallback))
        }
    }

    @Test fun `wake expires only after ten minutes and invalid times fail closed`() {
        assertTrue(HermesPreviewPolicy.isFresh(1_000, 1_000))
        assertTrue(HermesPreviewPolicy.isFresh(1_000, 601_000))
        assertFalse(HermesPreviewPolicy.isFresh(1_000, 601_001))
        assertFalse(HermesPreviewPolicy.isFresh(1_000, 999))
        assertFalse(HermesPreviewPolicy.isFresh(-1, 1))
        assertFalse(HermesPreviewPolicy.isFresh(1, Long.MAX_VALUE))
    }

    @Test fun `http sends only preview auth and rejects non success without reading`() {
        val job = HermesPreviewJob(signal.copy(channelId = "a/b ?", eventId = "e"), "generation", 0)
        for (status in listOf(204, 301, 302, 401, 403, 404, 429, 500)) {
            val conn = Connection(status, json.toByteArray())
            val client = HermesPreviewHttpClient(open = { url ->
                assertFalse(url.toString().contains("secret"))
                assertTrue(url.query.contains("channel_id=a%2Fb%20%3F"))
                conn
            })
            assertNull(client.fetch(job, credential))
            assertEquals("HermesPreview secret", conn.getRequestProperty("Authorization"))
            assertFalse(conn.instanceFollowRedirects)
            assertEquals(0, conn.reads)
            assertTrue(conn.closed)
        }
    }

    @Test fun `only transient outcomes retry within the attempt and freshness limits`() {
        for (outcome in listOf("network_error", "timeout", "http_429", "http_503")) {
            assertTrue(HermesPreviewRetry.shouldRetry(outcome, 0, 0, 1))
        }
        for (outcome in listOf("http_204", "http_401", "http_other", "malformed_body", "http_5xx")) {
            assertFalse(HermesPreviewRetry.shouldRetry(outcome, 0, 0, 1))
        }
        assertFalse(HermesPreviewRetry.shouldRetry("http_429", 2, 0, 1))
        assertFalse(HermesPreviewRetry.shouldRetry("network_error", 0, 0, 600_001))
    }

    @Test fun `retry after seconds are capped and bad headers are ignored`() {
        assertEquals(60L, HermesPreviewRetry.retryAfterSeconds("120"))
        assertEquals(5L, HermesPreviewRetry.retryAfterSeconds("5"))
        assertEquals(null, HermesPreviewRetry.retryAfterSeconds("junk"))
        assertEquals(null, HermesPreviewRetry.retryAfterSeconds("-1"))
        val client = HermesPreviewHttpClient(open = { Connection(429, byteArrayOf(), retryAfter = "120") })
        assertNull(client.fetch(HermesPreviewJob(signal, "generation", 0), credential))
        assertEquals(60L, client.retryAfterSeconds)
    }

    @Test fun `http bounds actual bytes even without a content length`() {
        val job = HermesPreviewJob(signal, "generation", 0)
        val good = Connection(200, json.toByteArray())
        assertNotNull(HermesPreviewHttpClient(open = { good }).fetch(job, credential))
        val oversized = Connection(200, ByteArray(4097) { 32 })
        assertNull(HermesPreviewHttpClient(open = { oversized }).fetch(job, credential))
        assertTrue(oversized.closed)
    }

    @Test fun `total deadline disconnects a stalled request`() {
        val conn = Connection(200, json.toByteArray(), stall = true)
        val client = HermesPreviewHttpClient(open = { conn }, deadlineMillis = 100)
        assertNull(client.fetch(HermesPreviewJob(signal, "generation", 0), credential))
        assertTrue(conn.closed)
    }

    @Test fun `cancel closes an active connection and stops its result`() {
        val conn = Connection(200, json.toByteArray(), stall = true)
        val client = HermesPreviewHttpClient(open = { conn })
        val executor = java.util.concurrent.Executors.newSingleThreadExecutor()
        try {
            val result = executor.submit<HermesPreview?> {
                client.fetch(HermesPreviewJob(signal, "generation", 0), credential)
            }
            assertTrue(conn.entered.await(2, java.util.concurrent.TimeUnit.SECONDS))
            client.cancel()
            assertNull(result.get(2, java.util.concurrent.TimeUnit.SECONDS))
            assertTrue(conn.closed)
        } finally { executor.shutdownNow() }
    }

    private class Connection(private val status: Int, private val bytes: ByteArray,
        private val stall: Boolean = false, private val retryAfter: String? = null) :
        javax.net.ssl.HttpsURLConnection(java.net.URL("https://relay.test")) {
        @Volatile var closed = false
        var reads = 0
        val entered = java.util.concurrent.CountDownLatch(1)
        private val released = java.util.concurrent.CountDownLatch(1)
        override fun disconnect() { closed = true; released.countDown() }
        override fun usingProxy() = false
        override fun connect() {}
        override fun getCipherSuite() = "test"
        override fun getLocalCertificates(): Array<java.security.cert.Certificate>? = null
        override fun getServerCertificates(): Array<java.security.cert.Certificate> = emptyArray()
        override fun getContentLengthLong() = -1L
        override fun getResponseCode(): Int {
            entered.countDown()
            if (stall) released.await(2, java.util.concurrent.TimeUnit.SECONDS)
            return status
        }
        override fun getInputStream(): java.io.InputStream { reads++; return bytes.inputStream() }
        override fun getHeaderField(name: String?): String? = if (name == "Retry-After") retryAfter else null
    }

    @Test fun `origin and expiry fail closed`() {
        assertTrue(HermesPreviewPolicy.validCredential(credential, "https://relay.test", 99))
        assertFalse(HermesPreviewPolicy.validCredential(credential, "https://other.test", 99))
        assertFalse(HermesPreviewPolicy.validCredential(credential, "https://relay.test", 100))
        for (origin in listOf("http://relay.test", "https://relay.test/", "https://user@relay.test", "https://relay.test?x=1")) {
            assertFalse(HermesPreviewPolicy.validCredential(credential.copy(relayOrigin = origin), origin, 1))
        }
        assertFalse(HermesPreviewPolicy.validCredential(credential.copy(credential = "x".repeat(513)), "https://relay.test", 1))
        assertFalse(HermesPreviewPolicy.validCredential(credential.copy(credential = "x\r\ny"), "https://relay.test", 1))
    }

    @Test fun `generic precedes scheduling and stale wakes do neither`() {
        val calls = mutableListOf<String>()
        HermesPreviewDelivery.deliver(signal, { true }, { calls.add("generic") }, { calls.add("schedule") })
        assertEquals(listOf("generic", "schedule"), calls)
        calls.clear()
        HermesPreviewDelivery.deliver(signal, { false }, { calls.add("generic") }, { calls.add("schedule") })
        assertTrue(calls.isEmpty())
    }

    @Test fun `duplicate and out of order cursors never become newest`() {
        assertFalse(HermesPreviewPolicy.isNewer(2, 2))
        assertFalse(HermesPreviewPolicy.isNewer(1, 2))
        assertTrue(HermesPreviewPolicy.isNewer(3, 2))
        assertTrue(HermesPreviewPolicy.isNewer(0, null))
    }

    @Test fun `malformed oversized or mismatched bodies keep generic`() {
        assertNotNull(HermesPreviewHttpClient.decode(json.toByteArray(), signal))
        for (value in listOf("not json", json + "garbage", json.replace("\"eventId\":", "eventId:"),
            json.replace("\"eventId\":\"e\"", "\"eventId\":\"e\",\"eventId\":\"e\""), json.replace("\"Text\"", "42"),
            json.replace("\"final\"", "\"tool\""), json.replace("\"e\"", "\"old\""),
            json.replace("Title", "x".repeat(81)), json.replace("Sender", "x".repeat(41)),
            json.replace("Text", "x".repeat(161)), json.replace("Text", "x".repeat(3900)), json.replace("null", "\"filename.pdf\""),
            json + " ".repeat(4096))) {
            assertNull(HermesPreviewHttpClient.decode(value.toByteArray(), signal))
        }
        assertNull(HermesPreviewHttpClient.decode(byteArrayOf(0xc3.toByte(), 0x28), signal))
        for (kind in listOf("image", "video", "audio", "voice", "document")) {
            assertNotNull(HermesPreviewHttpClient.decode(json.replace("null", "\"$kind\"").toByteArray(), signal))
        }
    }
}
