// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import java.io.File
import java.io.FileInputStream
import java.io.InputStream
import java.io.OutputStream
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.UUID

/** Process-local authority. Android descriptors never expose the backing file. */
class HermesMediaExportController(
    private val cacheRoot: File,
    private val sourceBase: File,
    private val now: () -> Long,
    private val unlink: (File) -> Boolean = { it.delete() },
    private val revokeGrant: (String) -> Unit = {},
    private val beforeRead: () -> Unit = {},
) {
    data class Owner(val session: String, val epoch: Long, val namespace: String)

    /** The one native surface an export hands the file to; never two at once. */
    enum class Mode { SAVE, SHARE, VIEW }
    data class Intent(
        val id: String, val owner: Owner, val route: String,
        val asset: String, val generation: Long, val source: String,
        val size: Long, val hash: String, val name: String, val mime: String,
        val mode: Mode,
    ) {
        /** Whether this export is served to another app over the read-only proxy. */
        val proxied: Boolean get() = mode != Mode.SAVE
    }
    class Ticket internal constructor(val intent: Intent, val deadline: Long) {
        val token: String = UUID.randomUUID().toString()
        @Volatile internal var admitted = true
        internal var outputStarted = false
        internal var result: String? = null
        internal var verified = false
        internal var descriptors = 0
        internal var backing: RandomAccessFile? = null
        internal var directory: File? = null
    }
    interface Destination {
        fun output(): OutputStream?
        fun input(): InputStream?
    }
    class Rejected(val code: String) : Exception(code)

    private val gate = Any()
    private var owner: Owner? = null
    private var lastEpoch = 0L
    private var session: String? = null
    private var initialized = false
    private var cleanupDebt = false
    private val tickets = linkedMapOf<String, Ticket>()

    /** Must run before either the channel or a cold-start provider admits work. */
    fun initialize() = synchronized(gate) {
        if (initialized) return@synchronized
        sweep()
        initialized = true
    }

    fun startSession(value: String) {
        requireUuid(value)
        synchronized(gate) {
            session = value
            lastEpoch = 0
            owner = null
            tickets.values.forEach { it.admitted = false }
        }
        cleanup()
        synchronized(gate) {
            if (session != value) reject("stale_owner")
            tickets.clear()
        }
    }

    fun invalidateSession(value: String) = synchronized(gate) {
        if (session == value) {
            owner = null
            tickets.values.forEach { it.admitted = false }
        }
    }

    fun bind(value: Owner) = synchronized(gate) {
        initialize()
        if (cleanupDebt || value.session != session || !namespace.matches(value.namespace)) reject("unavailable")
        if (value == owner) return@synchronized
        if (value.epoch <= lastEpoch || tickets.values.any { it.admitted }) reject("stale_owner")
        lastEpoch = value.epoch
        owner = value
    }

    fun begin(intent: Intent): Ticket = synchronized(gate) {
        initialize()
        if (cleanupDebt || owner != intent.owner) reject("stale_owner")
        validate(intent)
        tickets[intent.id]?.let {
            if (it.intent != intent) reject("conflict")
            if (!it.admitted) reject("cancelled")
            return@synchronized it
        }
        if (tickets.size >= 1024 || tickets.values.count { it.intent.proxied && it.directory != null } >= 2 && intent.proxied) reject("busy")
        // Reserve a copy slot before any copy I/O, including other waiting shares.
        if (intent.proxied && tickets.values.count { it.intent.proxied && it.admitted } >= 2) reject("busy")
        Ticket(intent, now() + LIFETIME_MS).also { tickets[intent.id] = it }
    }

    fun check(ticket: Ticket) = synchronized(gate) {
        if (!ticket.admitted || owner != ticket.intent.owner ||
            (ticket.intent.proxied && now() >= ticket.deadline)) {
            ticket.admitted = false
            reject("cancelled")
        }
    }

    fun save(ticket: Ticket, destination: Destination): String = synchronized(ticket) {
        ticket.result?.let { return@synchronized it }
        try {
            check(ticket)
            verifiedSource(ticket) // Fail before any external write when the source is invalid.
            check(ticket)
            ticket.outputStarted = true // Even opening/truncating can have an external effect.
            val output = destination.output() ?: reject("unconfirmed")
            output.use { target ->
                source(ticket).inputStream().use { input -> copy(input, target, ticket) }
                target.flush()
            }
            check(ticket)
            val input = destination.input() ?: reject("unconfirmed")
            input.use { verify(it, ticket) }
            check(ticket)
            ticket.result = "saved"
        } catch (_: Exception) {
            ticket.result = if (ticket.outputStarted) "unconfirmed" else if (!ticket.admitted) "cancelled" else "unavailable"
        }
        ticket.result!!
    }

    /** Returns only after the independent copy has been closed and read back. */
    fun prepareProxy(ticket: Ticket) = synchronized(ticket) {
        if (!ticket.intent.proxied) reject("invalid")
        check(ticket)
        if (ticket.verified) return@synchronized
        try {
            val directory = File(cacheRoot, ticket.intent.id)
            if (directory.exists() || !directory.mkdir()) reject("cleanup_failed")
            ticket.directory = directory
            val file = File(directory, "payload")
            file.outputStream().use { output ->
                source(ticket).inputStream().use { copy(it, output, ticket) }
                output.flush()
                output.fd.sync()
            }
            file.inputStream().use { verify(it, ticket) }
            check(ticket)
            ticket.backing = RandomAccessFile(file, "r")
            ticket.verified = true
        } catch (error: Exception) {
            ticket.admitted = false
            cleanTicket(ticket)
            throw error
        }
    }

    fun metadata(token: String): Intent {
        val ticket = lookup(token)
        return synchronized(ticket) {
            check(ticket)
            if (!ticket.verified) reject("unavailable")
            ensureCopy(ticket)
            ticket.intent
        }
    }

    fun open(token: String): Ticket {
        val ticket = lookup(token)
        return synchronized(ticket) {
            check(ticket)
            if (!ticket.verified || ticket.descriptors >= 4) reject("unavailable")
            ensureCopy(ticket)
            ticket.descriptors++
            ticket
        }
    }

    fun size(ticket: Ticket): Long = synchronized(ticket) {
        check(ticket)
        ensureCopy(ticket)
        ticket.intent.size
    }

    fun read(ticket: Ticket, offset: Long, count: Int, bytes: ByteArray): Int = synchronized(ticket) {
        check(ticket)
        if (offset < 0 || count < 0 || count > bytes.size) reject("invalid")
        beforeRead()
        check(ticket)
        ensureCopy(ticket)
        if (offset >= ticket.intent.size) return@synchronized 0
        val input = ticket.backing ?: reject("unavailable")
        input.seek(offset)
        val wanted = minOf(count.toLong(), ticket.intent.size - offset).toInt()
        var read = 0
        while (read < wanted) {
            val amount = input.read(bytes, read, wanted - read)
            if (amount <= 0) reject("unavailable")
            read += amount
        }
        check(ticket)
        read
    }

    fun release(ticket: Ticket) = synchronized(ticket) {
        if (ticket.descriptors > 0) ticket.descriptors--
    }

    /** This synchronous fence precedes all queued cleanup or native waits. */
    fun invalidate(value: Owner? = null, route: String? = null, id: String? = null) = synchronized(gate) {
        if (value != null && owner != value) return@synchronized
        if (route == null && id == null) owner = null
        tickets.values.filter {
            (value == null || it.intent.owner == value) &&
                (route == null || it.intent.route == route) && (id == null || it.intent.id == id)
        }.forEach { it.admitted = false }
    }

    fun invalidatePartition(value: String) = synchronized(gate) {
        if (!namespace.matches(value)) reject("invalid")
        if (owner != null && owner?.namespace != value) reject("stale_owner")
        owner = null
        tickets.values.filter { it.intent.owner.namespace == value }.forEach { it.admitted = false }
    }

    fun invalidateAll() = invalidate()

    /**
     * Retires every proxied ticket — share and view alike — whose bounded
     * [LIFETIME_MS] deadline has passed. A viewer app reads the URI after its
     * chooser has already returned, so this sweep and an explicit route/owner
     * invalidation are what end a view lease; nothing here is unbounded.
     */
    fun expire() {
        synchronized(gate) {
            tickets.values.filter { it.intent.proxied && now() >= it.deadline }.forEach { it.admitted = false }
        }
        cleanup()
    }

    /** Joins real reads/copies by taking each ticket lock after closing admission. */
    fun cleanup() {
        val closed = synchronized(gate) { tickets.values.filter { !it.admitted }.toList() }
        var failed = false
        for (ticket in closed) {
            try { synchronized(ticket) { cleanTicket(ticket) } } catch (_: Exception) { failed = true }
        }
        synchronized(gate) {
            cleanupDebt = failed
            if (!initialized) {
                sweep()
                initialized = true
            }
        }
        if (failed) reject("cleanup_failed")
    }

    private fun cleanTicket(ticket: Ticket) {
        revokeGrant(ticket.token)
        ticket.backing?.close()
        ticket.backing = null
        ticket.verified = false
        ticket.directory?.let {
            removeTree(it)
            ticket.directory = null
        }
    }

    private fun ensureCopy(ticket: Ticket) {
        val file = ticket.directory?.let { File(it, "payload") } ?: reject("unavailable")
        if (!file.isFile || file.canonicalFile != file.absoluteFile || file.length() != ticket.intent.size) reject("unavailable")
        // Detect mutation, not just missing/truncated cache. Bounded by the file cap.
        FileInputStream(file).use { verify(it, ticket) }
    }

    private fun lookup(token: String): Ticket = synchronized(gate) {
        requireUuid(token)
        tickets.values.firstOrNull { it.token == token && it.intent.proxied } ?: reject("unavailable")
    }

    private fun source(ticket: Ticket): File {
        check(ticket)
        val expectedRoot = File(sourceBase, "hermes_media/accounts/${ticket.intent.owner.namespace}.temporary")
        val file = File(ticket.intent.source)
        if (file.parentFile?.canonicalFile != expectedRoot.absoluteFile ||
            file.absoluteFile != file.canonicalFile || !file.isFile ||
            !sourceName.matches(file.name) || file.length() != ticket.intent.size) reject("invalid_source")
        return file
    }

    private fun verifiedSource(ticket: Ticket) = source(ticket).inputStream().use { verify(it, ticket) }

    private fun copy(input: InputStream, output: OutputStream, ticket: Ticket) {
        val digest = MessageDigest.getInstance("SHA-256")
        val bytes = ByteArray(64 * 1024)
        var total = 0L
        while (true) {
            check(ticket)
            val count = input.read(bytes)
            if (count == -1) break
            if (count == 0) reject("unavailable")
            total += count
            if (total > ticket.intent.size) reject("unavailable")
            digest.update(bytes, 0, count)
            output.write(bytes, 0, count)
        }
        if (total != ticket.intent.size || hex(digest.digest()) != ticket.intent.hash) reject("unavailable")
        check(ticket)
    }

    private fun verify(input: InputStream, ticket: Ticket) {
        copy(input, object : OutputStream() {
            override fun write(value: Int) {}
            override fun write(bytes: ByteArray, offset: Int, count: Int) {}
        }, ticket)
    }

    private fun sweep() {
        try {
            if (cacheRoot.exists()) {
                if (!cacheRoot.isDirectory || cacheRoot.absoluteFile != cacheRoot.canonicalFile) reject("cleanup_failed")
                cacheRoot.listFiles()?.forEach { removeTree(it) } ?: reject("cleanup_failed")
            } else if (!cacheRoot.mkdirs()) reject("cleanup_failed")
            cleanupDebt = false
        } catch (error: Exception) {
            cleanupDebt = true
            throw error
        }
    }

    private fun removeTree(file: File) {
        // Never follow a link, including a link whose target is still inside cache.
        if (file.absoluteFile == file.canonicalFile && file.isDirectory) {
            file.listFiles()?.forEach { removeTree(it) } ?: reject("cleanup_failed")
        }
        if ((file.exists() || file.parentFile?.list()?.contains(file.name) == true) && !unlink(file)) reject("cleanup_failed")
    }

    private fun validate(value: Intent) {
        listOf(value.id, value.route, value.asset).forEach(::requireUuid)
        if (value.generation <= 0 || value.size !in 1..MAX_BYTES || !hash.matches(value.hash) ||
            value.name.isBlank() || value.name.length > 255 || value.name.any { it.isISOControl() || it == '/' || it == '\\' } ||
            value.mime.length > 127 || !mime.matches(value.mime)) reject("invalid")
    }

    companion object {
        const val MAX_BYTES = 25L * 1024 * 1024
        const val LIFETIME_MS = 15L * 60 * 1000
        private val uuid = Regex("[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
        private val sourceName = Regex("${uuid.pattern}\\.[a-z0-9]{1,8}")
        private val namespace = Regex("[0-9a-f]{64}")
        private val hash = Regex("[0-9a-f]{64}")
        private val mime = Regex("[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+")
        private fun requireUuid(value: String) { if (!uuid.matches(value)) reject("invalid") }
        private fun reject(code: String): Nothing = throw Rejected(code)
        private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it) }
    }
}
