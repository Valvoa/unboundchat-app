// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import org.json.JSONTokener
import java.net.URL
import java.net.URLEncoder
import java.io.ByteArrayOutputStream
import java.net.SocketTimeoutException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import javax.net.ssl.HttpsURLConnection

internal class HermesPreviewHttpClient(
    private val open: (URL) -> HttpsURLConnection = { it.openConnection() as HttpsURLConnection },
    private val deadlineMillis: Long = 10000,
) : HermesPreviewTransport {
    private val lock = Any()
    private var connection: HttpsURLConnection? = null
    @Volatile private var cancelled = false
    @Volatile override var lastOutcome: Pair<String, String>? = null
        private set
    @Volatile var retryAfterSeconds: Long? = null
        private set
    private fun noteRequest(outcome: String, reason: String = "unknown") {
        synchronized(lock) { if (!cancelled) lastOutcome = outcome to reason }
    }

    override fun cancel() {
        synchronized(lock) {
            cancelled = true
            connection?.disconnect()
        }
    }

    override fun fetch(job: HermesPreviewJob, credential: HermesPreviewCredential): HermesPreview? {
        if (cancelled) { lastOutcome = "stale_work" to "unknown"; return null }
        val executor = Executors.newSingleThreadExecutor()
        val request = executor.submit<HermesPreview?> { request(job, credential) }
        return try {
            request.get(deadlineMillis, TimeUnit.MILLISECONDS).also {
                if (it == null && cancelled) lastOutcome = "stale_work" to "unknown"
            }
        } catch (error: TimeoutException) {
            // Timeout means unknown; the generic alert is already visible.
            cancel()
            lastOutcome = "timeout" to "unknown"
            null
        } catch (error: InterruptedException) {
            cancel()
            lastOutcome = "stale_work" to "unknown"
            Thread.currentThread().interrupt()
            null
        } catch (error: java.util.concurrent.ExecutionException) {
            // No response can authorize replacement after a transport error.
            lastOutcome = (if (cancelled) "stale_work" else "network_error") to "unknown"
            null
        } finally {
            request.cancel(true)
            executor.shutdownNow()
        }
    }

    private fun request(job: HermesPreviewJob, credential: HermesPreviewCredential): HermesPreview? {
        val signal = job.signal
        fun encode(value: String) = URLEncoder.encode(value, "UTF-8").replace("+", "%20")
        val url = URL(credential.relayOrigin + "/v1/relay/gateways/" + encode(credential.gatewayId) +
            "/devices/" + encode(credential.deviceId) + "/notification-preview?channel_id=" +
            encode(requireNotNull(signal.channelId)) + "&event_id=" + encode(requireNotNull(signal.eventId)) +
            "&cursor=" + signal.cursor)
        val conn = open(url)
        synchronized(lock) {
            if (cancelled) { conn.disconnect(); return null }
            connection = conn
        }
        return try {
            conn.instanceFollowRedirects = false
            conn.connectTimeout = 4000
            conn.readTimeout = 4000
            conn.useCaches = false
            conn.setRequestProperty("Authorization", "HermesPreview ${credential.credential}")
            val status = conn.responseCode
            if (status != 200) {
                if (status == 429) retryAfterSeconds =
                    HermesPreviewRetry.retryAfterSeconds(conn.getHeaderField("Retry-After"))
                val outcome = when (status) {
                    204 -> "http_204"; 401 -> "http_401"; 429 -> "http_429"; 503 -> "http_503"
                    in 500..599 -> "http_5xx"
                    else -> "http_other"
                }
                noteRequest(outcome, HermesPreviewOutcome.reason(conn.getHeaderField("x-hermes-preview-reason")))
                return null
            }
            if (conn.contentLengthLong > MAX_BYTES) { noteRequest("malformed_body"); return null }
            val bytes = conn.inputStream.use { stream ->
                val output = ByteArrayOutputStream()
                val buffer = ByteArray(1024)
                while (!cancelled) {
                    val read = stream.read(buffer)
                    if (read < 0) break
                    if (output.size() + read > MAX_BYTES) { noteRequest("malformed_body"); return null }
                    output.write(buffer, 0, read)
                }
                output.toByteArray()
            }
            if (cancelled) null else decode(bytes, signal).also {
                noteRequest(if (it == null) "malformed_body" else "shown")
            }
        } catch (error: SocketTimeoutException) {
            // Keep the generic alert for an unknown network outcome.
            noteRequest("timeout")
            null
        } catch (error: java.io.IOException) {
            // Generic notification is the visible fallback for transport failure.
            noteRequest("network_error")
            null
        } finally {
            conn.disconnect()
            synchronized(lock) { if (connection === conn) connection = null }
        }
    }

    companion object {
        const val MAX_BYTES = 4096
        // Android's JSONObject accepts non-JSON syntax and duplicate keys. Validate a
        // flat, string-or-null object in one bounded pass before decoding strings.
        private fun fields(source: String): Map<String, String?>? {
            var index = 0
            fun whitespace() {
                while (index < source.length && source[index] in " \t\r\n") index++
            }
            fun consume(char: Char): Boolean {
                whitespace()
                if (index >= source.length || source[index] != char) return false
                index++
                return true
            }
            fun string(): String? {
                whitespace()
                val start = index
                if (index >= source.length || source[index++] != '"') return null
                while (index < source.length) {
                    val char = source[index++]
                    if (char == '"') return JSONTokener(source.substring(start, index)).nextValue() as? String
                    if (char.code < 32) return null
                    if (char == '\\') {
                        if (index >= source.length) return null
                        val escape = source[index++]
                        if (escape == 'u') {
                            repeat(4) {
                                if (index >= source.length || source[index++].digitToIntOrNull(16) == null) return null
                            }
                        } else if (escape !in "\"\\/bfnrt") return null
                    }
                }
                return null
            }
            if (!consume('{')) return null
            val values = mutableMapOf<String, String?>()
            while (true) {
                val key = string() ?: return null
                if (values.containsKey(key) || !consume(':')) return null
                whitespace()
                val value = if (source.startsWith("null", index)) {
                    index += 4
                    null
                } else string() ?: return null
                values[key] = value
                if (consume('}')) break
                if (!consume(',')) return null
            }
            whitespace()
            return values.takeIf { index == source.length }
        }

        fun decode(bytes: ByteArray, signal: HermesSignal): HermesPreview? {
            if (bytes.size > MAX_BYTES) return null
            return try {
                val decoder = Charsets.UTF_8.newDecoder()
                val source = decoder.decode(java.nio.ByteBuffer.wrap(bytes)).toString()
                val values = fields(source) ?: return null
                if (values.keys != setOf("eventId", "class", "title", "sender", "text", "mediaKind")) return null
                val preview = HermesPreview(
                    values["eventId"] ?: return null, values["class"] ?: return null,
                    values["title"] ?: return null, values["sender"] ?: return null,
                    values["text"], values["mediaKind"],
                )
                preview.takeIf { HermesPreviewPolicy.validPreview(it, signal) }
            } catch (error: Exception) {
                // Malformed content never replaces the already visible generic alert.
                null
            }
        }
    }
}
