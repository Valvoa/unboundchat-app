// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import android.os.UserManager
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.util.Base64
import android.util.Log
import io.flutter.util.PathUtils
import org.json.JSONObject
import org.json.JSONArray
import org.json.JSONException
import java.io.File
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.AEADBadTagException
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** All identity, privacy and cursor state is authenticated inside one encrypted record. */
internal class HermesPreviewStore private constructor(
    private val preferences: SharedPreferences?,
    private val origin: String,
    private val testRecord: HermesPreviewTestRecord?,
    private val allowsVeto: () -> Boolean,
    private val hasTerminalVeto: () -> Boolean,
) : HermesPreviewState {
    constructor(context: Context) : this(
        context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE),
        if (context.packageName.endsWith(".staging")) "https://hermes-android-staging.unboundchat.net"
        else "https://hermes.unboundchat.net",
        null,
        { readVeto(context) },
        { readVeto(context, terminal = true) },
    )

    internal constructor(
        record: HermesPreviewTestRecord,
        origin: String,
        allowsVeto: () -> Boolean = { true },
        hasTerminalVeto: () -> Boolean = { true },
    ) : this(null, origin, record, allowsVeto, hasTerminalVeto)
    private var state = fresh()
    private var unreadable = false
    private var resetPending = false
    private var rotationPending = false
    private var terminalLifetime: String? = null

    init {
        synchronized(HermesPreviewPolicy.lock) {
            readRecord()
        }
    }

    private enum class RecordRead { READABLE, IRRECOVERABLE, RETRY }

    private fun readRecord(): RecordRead {
        val result = try {
            val encoded = if (testRecord != null) testRecord.read() else decryptRecord()
            state = encoded?.let { JSONObject(it).apply {
                getString("generation")
                getBoolean("enabled")
                getJSONObject("credentials")
                getJSONObject("newest")
            } } ?: fresh()
            RecordRead.READABLE
        } catch (error: Exception) {
            if (testRecord == null) Log.w("HermesPreview", "preview.storage.failed")
            when (error) {
                is JSONException, is KeyPermanentlyInvalidatedException,
                is AEADBadTagException, is InvalidPreviewRecord -> RecordRead.IRRECOVERABLE
                else -> RecordRead.RETRY
            }
        }
        unreadable = result != RecordRead.READABLE
        return result
    }

    private class InvalidPreviewRecord : Exception()

    private fun decryptRecord(): String? {
        val preferences = requireNotNull(preferences)
        val ciphertext: ByteArray
        val nonce: ByteArray
        try {
            val storedCiphertext = preferences.getString("ciphertext", null)
            val storedNonce = preferences.getString("nonce", null)
            if (storedCiphertext == null && storedNonce == null) return null
            if (storedCiphertext == null || storedNonce == null) throw InvalidPreviewRecord()
            ciphertext = Base64.decode(storedCiphertext, Base64.NO_WRAP)
            nonce = Base64.decode(storedNonce, Base64.NO_WRAP)
        } catch (error: ClassCastException) {
            throw InvalidPreviewRecord()
        } catch (error: IllegalArgumentException) {
            throw InvalidPreviewRecord()
        }
        if (nonce.size != 12 || ciphertext.size < 16) throw InvalidPreviewRecord()
        val existingKey = key(create = false) ?: throw InvalidPreviewRecord()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, existingKey, GCMParameterSpec(128, nonce))
        cipher.updateAAD(PREFERENCES.toByteArray(Charsets.UTF_8))
        return String(cipher.doFinal(ciphertext), Charsets.UTF_8)
    }

    private fun repairForForegroundAdmission(): Boolean {
        if (!unreadable) return true
        if (!resetPending) when (readRecord()) {
            RecordRead.READABLE -> return true
            RecordRead.RETRY -> return false
            RecordRead.IRRECOVERABLE -> Unit
        }
        if (!discardUnreadable()) return false
        if (persist()) return true
        resetPending = true
        unreadable = true
        return false
    }

    fun set(value: HermesPreviewCredential): Boolean = synchronized(HermesPreviewPolicy.lock) {
        if (unreadable || rotationPending) return false
        try {
            if (!HermesPreviewPolicy.validCredential(value, origin, System.currentTimeMillis())) return false
            val saved = state.getJSONObject("credentials").optJSONObject(value.gatewayId)
            val previous = saved?.let { HermesPreviewCredential(it.getString("gatewayId"),
                it.getString("deviceId"), it.getString("credential"), it.getLong("expiresAt"),
                it.getString("relayOrigin")) }
            val generation = HermesPreviewPolicy.generationAfter(state.getString("generation"), previous, value)
            if (generation == state.getString("generation")) return true
            state.getJSONObject("credentials").put(value.gatewayId, JSONObject().apply {
                put("gatewayId", value.gatewayId); put("deviceId", value.deviceId)
                put("credential", value.credential); put("expiresAt", value.expiresAt)
                put("relayOrigin", value.relayOrigin)
            })
            state.optJSONObject("remint")?.remove(value.gatewayId)
            state.put("generation", generation)
            persist()
        } catch (error: Exception) {
            failClosed()
            false
        }
    }

    fun setEnabled(enabled: Boolean): Boolean = synchronized(HermesPreviewPolicy.lock) {
        val generation = HermesPreviewPolicy.generationAfter(state.getString("generation"), isEnabled(), enabled)
        if (generation == state.getString("generation")) return true
        state.put("enabled", enabled)
        state.put("generation", generation)
        persist()
    }

    fun setDeviceChoice(enabled: Boolean, deviceEnabled: Boolean): Boolean =
        synchronized(HermesPreviewPolicy.lock) {
            var rotated = true
            if (deviceEnabled) {
                if (unreadable || rotationPending) return false
                if (deviceChoice() == true && isEnabled() == enabled) return true
                state.put("enabled", enabled)
                state.put("generation", newGeneration())
            } else {
                if (unreadable && !discardUnreadable()) return false
                rotated = clearLegacyAuthority()
                state.optJSONObject("e2e")?.put("generation", newGeneration())
            }
            state.put("devicePreviewsEnabled", deviceEnabled)
            persist() && rotated
        }

    private fun deviceChoice(): Boolean? = state.opt("devicePreviewsEnabled") as? Boolean

    private fun hasLegacyState(): Boolean = rotationPending || isEnabled() ||
        state.getJSONObject("credentials").length() > 0 || state.getJSONObject("newest").length() > 0 ||
        (state.optJSONObject("remint")?.length() ?: 0) > 0

    private fun clearLegacyAuthority(): Boolean {
        val rotate = hasLegacyState()
        state.put("enabled", false)
        state.put("generation", newGeneration())
        state.put("credentials", JSONObject())
        state.put("newest", JSONObject())
        state.put("remint", JSONObject())
        return !rotate || rotateKey()
    }

    private fun ownerLifetime(): String? = state.opt("ownerLifetime") as? String

    private fun ownerAccount(): String? = state.opt("ownerAccount") as? String

    private fun ownerRetired(): Boolean = state.optBoolean("ownerRetired", true)

    fun acceptsOwner(account: String?, lifetime: String): Boolean =
        synchronized(HermesPreviewPolicy.lock) {
            !unreadable && !rotationPending && !ownerRetired() &&
                ownerLifetime() == lifetime && ownerAccount() == account
        }

    /** The foreground stamp rotates only after explicit owner/choice admission. */
    fun admitOwner(
        account: String?,
        lifetime: String,
        predecessor: String?,
        deviceEnabled: Boolean? = null,
        terminal: Boolean = false,
    ): Boolean = synchronized(HermesPreviewPolicy.lock) {
        if (terminal && !hasTerminalVeto()) return false
        if (unreadable) {
            val ready = if (terminal || deviceEnabled == false) discardUnreadable()
                else deviceEnabled == true && repairForForegroundAdmission()
            if (!ready) return false
        }
        val previousLifetime = ownerLifetime()
        var rotated = true
        if (deviceEnabled == null) {
            // The existing direct owner transition keeps no predecessor authority.
            if (acceptsOwner(account, lifetime)) return true
            if (previousLifetime != predecessor || lifetime == predecessor) return false
            if (!ownerRetired()) {
                rotated = clearLegacyAuthority()
                state.remove("account")
            }
            state.remove("e2e")
        } else {
            val freshCutover = terminal && (terminalLifetime != lifetime || !acceptsOwner(account, lifetime))
            val retire = freshCutover || accountMismatch(account) || ownerRetired() && previousLifetime != null
            if (retire || !deviceEnabled || rotationPending) rotated = clearLegacyAuthority()
            if (retire) {
                state.remove("e2e")
                state.remove("account")
            }
            if (!deviceEnabled) {
                state.optJSONObject("e2e")?.put("enabled", false)?.put("generation", newGeneration())
            }
            if (deviceEnabled && state.optJSONObject("e2e") != null && e2eAccount() != account) {
                state.remove("e2e")
            }
            if (account != null) state.put("account", account)
            state.put("enabled", rotated && deviceEnabled && account != null)
            state.put("devicePreviewsEnabled", deviceEnabled)
        }
        installOwner(account, lifetime, retired = !rotated)
        val saved = persist() && rotated
        if (saved) terminalLifetime = lifetime.takeIf { terminal }
        saved
    }

    fun vetoAllows(): Boolean = synchronized(HermesPreviewPolicy.lock) {
        !unreadable && !rotationPending && allowsVeto()
    }

    fun closeOwner(account: String, expectedLifetime: String?): Boolean =
        synchronized(HermesPreviewPolicy.lock) {
            val lifetime = ownerLifetime()
            if (expectedLifetime != null && lifetime != expectedLifetime) return false
            val savedAccount = ownerAccount() ?: (state.opt("account") as? String)
            if (savedAccount != null && savedAccount != account) return false
            if (!ownerRetired() && ownerAccount() != account) return false
            if (unreadable) return false
            if (ownerRetired() && ownerAccount() == account && !rotationPending) return true
            val rotated = clearLegacyAuthority()
            state.remove("e2e")
            state.remove("account")
            installOwner(account, lifetime ?: newGeneration(), retired = true)
            persist() && rotated
        }

    fun shouldCloseOwner(account: String, lifetime: String?): Boolean =
        synchronized(HermesPreviewPolicy.lock) {
            (lifetime == null || ownerLifetime() == lifetime) &&
                if (ownerRetired()) (ownerAccount() ?: (state.opt("account") as? String)) in setOf(null, account)
                else ownerAccount() == account
        }

    private fun installOwner(account: String?, lifetime: String, retired: Boolean) {
        state.put("ownerAccount", account ?: JSONObject.NULL)
        state.put("ownerLifetime", lifetime)
        state.put("ownerRetired", retired)
    }

    private fun newGeneration(): String = UUID.randomUUID().toString()

    fun clear(gatewayId: String?): Boolean = synchronized(HermesPreviewPolicy.lock) {
        if (unreadable) return gatewayId == null && discardUnreadable()
        if (gatewayId == null) {
            if (!hasLegacyState()) return true
            val previousGeneration = state.getString("generation")
            val authorityChanged = state.getJSONObject("credentials").length() > 0 || isEnabled()
            val rotated = clearLegacyAuthority()
            state.remove("account")
            if (!authorityChanged) state.put("generation", previousGeneration)
            return persist() && rotated
        } else {
            val hadCredential = state.getJSONObject("credentials").has(gatewayId)
            val newest = state.getJSONObject("newest")
            val prefix = "hermes:${gatewayId.length}:$gatewayId"
            val tags = newest.keys().asSequence().filter { it.startsWith(prefix) }.toList()
            // A recovery that captured its authority before this clear must not post for the gateway.
            val recoveryClosed = isE2e(gatewayId)
            if (recoveryClosed) state.getJSONObject("e2e").put("generation", newGeneration())
            if (!hadCredential && tags.isEmpty()) return !recoveryClosed || persist()
            state.getJSONObject("credentials").remove(gatewayId)
            state.optJSONObject("remint")?.remove(gatewayId)
            tags.forEach { newest.remove(it) }
            if (hadCredential) state.put("generation", UUID.randomUUID().toString())
        }
        persist()
    }

    fun isEnabled(): Boolean = synchronized(HermesPreviewPolicy.lock) {
        state.optBoolean("enabled", false)
    }

    fun accountChanges(account: String?): Boolean = synchronized(HermesPreviewPolicy.lock) {
        unreadable || rotationPending || account == null || accountMismatch(account)
    }

    private fun accountMismatch(account: String?): Boolean = when {
        ownerLifetime() != null -> ownerAccount() != account
        state.has("account") -> state.opt("account") != account
        state.optJSONObject("e2e") != null -> e2eAccount() != account
        else -> false
    }

    fun setAccount(account: String?): Boolean = synchronized(HermesPreviewPolicy.lock) {
        if (accountChanges(account) && !clear(null)) return false
        if (account == null || state.optString("account") == account) return true
        state.put("account", account)
        persist()
    }

    /** Resolve the local bridge's event-only envelope to the current persisted cursor. */
    fun resolveLocalSignal(signal: HermesSignal): Pair<HermesSignal, String>? = synchronized(HermesPreviewPolicy.lock) {
        val newest = state.getJSONObject("newest").optJSONObject(notificationTagFor(signal))
        if (!previewEnabled(signal) || newest == null || newest.optString("eventId") != signal.eventId) return null
        signal.copy(cursor = newest.getLong("cursor"), e2e = isE2e(signal.gatewayId)) to localGeneration(signal)
    }

    fun localGeneration(signal: HermesSignal? = null): String = synchronized(HermesPreviewPolicy.lock) {
        if (isE2e(signal?.gatewayId)) state.getJSONObject("e2e").getString("generation")
        else state.getString("generation")
    }

    private fun previewEnabled(signal: HermesSignal): Boolean =
        vetoAllows() && deviceChoice() == true && if (isE2e(signal.gatewayId)) {
            !ownerRetired() && state.optJSONObject("e2e")?.optBoolean("enabled") == true
        } else isEnabled()

    /** Local previews need current privacy/event truth, not an HTTP credential. */
    fun allowsLocal(signal: HermesSignal, generation: String? = null): Boolean = synchronized(HermesPreviewPolicy.lock) {
        val newest = state.getJSONObject("newest").optJSONObject(notificationTagFor(signal))
        previewEnabled(signal) && (generation == null || generation == localGeneration(signal)) &&
            newest?.optString("eventId") == signal.eventId &&
            newest.optLong("cursor") == signal.cursor
    }

    /** Record even generic wakes, so disabled and out-of-order deliveries cannot regress a preview. */
    fun receive(signal: HermesSignal): Boolean = synchronized(HermesPreviewPolicy.lock) {
        val newest = state.getJSONObject("newest")
        val tag = notificationTagFor(signal)
        val previous = newest.optJSONObject(tag)
        if (isE2e(signal.gatewayId) && HermesE2eWake.fromSignal(signal) != null) {
            // An untrusted high hint must not suppress future valid wakes or a
            // new epoch's cursor restarting at one. Only coalesce exact repeats.
            if (previous?.optString("eventId") == signal.eventId) return false
        } else if (!HermesPreviewPolicy.isNewer(requireNotNull(signal.cursor), previous?.getLong("cursor"))) return false
        newest.put(tag, JSONObject().put("cursor", signal.cursor).put("eventId", signal.eventId))
        // Failed persistence still allows the generic notification, but disables jobs in memory.
        persist()
        true
    }

    fun job(signal: HermesSignal, now: Long): HermesPreviewJob? = synchronized(HermesPreviewPolicy.lock) {
        val captured = if (isE2e(signal.gatewayId)) signal.copy(e2e = true) else signal
        val job = HermesPreviewJob(captured, localGeneration(signal), now)
        if (isE2e(signal.gatewayId) && allowsE2e(job)) return@synchronized job
        if (!isE2e(signal.gatewayId) && credential(job, now) != null) return@synchronized job
        val outcome = when {
            !isEnabled() -> "not_scheduled_disabled"
            state.optJSONObject("credentials")?.optJSONObject(signal.gatewayId) == null -> "not_scheduled_no_credential"
            state.getJSONObject("credentials").getJSONObject(signal.gatewayId!!).optLong("expiresAt") <= now ->
                "not_scheduled_expired_credential"
            else -> "stale_work"
        }
        record(outcome, now = now)
        null
    }

    /** A pin installed by the foreground owner, never an FCM-supplied mode. */
    private fun e2eContext(account: String?, gateways: List<String>, enabled: Boolean) =
        JSONObject().put("account", account ?: JSONObject.NULL)
            .put("gateways", JSONArray(gateways.sorted())).put("enabled", enabled)

    fun matchesE2eContext(account: String?, gateways: List<String>, enabled: Boolean): Boolean =
        synchronized(HermesPreviewPolicy.lock) {
            val previous = state.optJSONObject("e2e") ?: return false
            val comparable = JSONObject(previous.toString()).apply { remove("generation") }
            comparable.toString() == e2eContext(account, gateways, enabled).toString()
        }

    fun e2eGateways(): Set<String> = synchronized(HermesPreviewPolicy.lock) {
        val gateways = state.optJSONObject("e2e")?.optJSONArray("gateways") ?: return emptySet()
        (0 until gateways.length()).map { gateways.getString(it) }.toSet()
    }

    fun setE2eContext(account: String?, gateways: List<String>, enabled: Boolean): Boolean =
        synchronized(HermesPreviewPolicy.lock) {
            if (matchesE2eContext(account, gateways, enabled)) return true
            val next = e2eContext(account, gateways, enabled)
                .put("generation", UUID.randomUUID().toString())
            state.put("e2e", next)
            persist()
        }

    fun isE2e(gateway: String?): Boolean = synchronized(HermesPreviewPolicy.lock) {
        val gateways = state.optJSONObject("e2e")?.optJSONArray("gateways") ?: return false
        (0 until gateways.length()).any { gateways.optString(it) == gateway }
    }

    fun e2eAccount(): String? = synchronized(HermesPreviewPolicy.lock) {
        state.optJSONObject("e2e")?.let { if (it.isNull("account")) null else it.getString("account") }
    }

    fun recoveryAuthority(): HermesRecoveryAuthority? = synchronized(HermesPreviewPolicy.lock) {
        if (!vetoAllows()) return null
        val context = state.optJSONObject("e2e") ?: return null
        val owner = ownerLifetime() ?: return null
        if (ownerRetired()) return null
        HermesRecoveryAuthority(ownerAccount(), owner, e2eGateways(), context.getString("generation"))
    }

    fun allowsRecovery(authority: HermesRecoveryAuthority): Boolean =
        synchronized(HermesPreviewPolicy.lock) { recoveryAuthority() == authority }

    fun allowsE2e(job: HermesPreviewJob): Boolean = synchronized(HermesPreviewPolicy.lock) {
        val newest = state.getJSONObject("newest").optJSONObject(notificationTagFor(job.signal))
        newest != null && isE2e(job.signal.gatewayId) && previewEnabled(job.signal) &&
            job.generation == localGeneration(job.signal) &&
            newest.optString("eventId") == job.signal.eventId && newest.optLong("cursor") == job.signal.cursor
    }

    override fun record(outcome: String, reason: String, now: Long) = synchronized(HermesPreviewPolicy.lock) {
        val preferences = preferences ?: return@synchronized
        val safeOutcome = outcome.takeIf { it in HermesPreviewOutcome.outcomes } ?: "network_error"
        val safeReason = HermesPreviewOutcome.reason(reason)
        Log.i("HermesPreview", "preview.outcome outcome=$safeOutcome reason=$safeReason timestampMs=$now")
        val records = readOutcomes()
        records.put(JSONObject().put("outcome", safeOutcome).put("reason", safeReason).put("timestampMs", now))
        while (records.length() > HermesPreviewOutcome.MAX_RECORDS) records.remove(0)
        val saved = try { preferences.edit().putString("outcomes", records.toString()).commit() }
            catch (error: RuntimeException) { false }
        if (!saved) {
            Log.w("HermesPreview", "preview.outcome_store.failed")
        }
    }

    override fun requestRemint(gatewayId: String) {
        synchronized(HermesPreviewPolicy.lock) {
            if (!state.getJSONObject("credentials").has(gatewayId)) return@synchronized
            val requests = state.optJSONObject("remint") ?: JSONObject().also { state.put("remint", it) }
            requests.put(gatewayId, true)
            persist()
        }
    }

    fun drainRemintRequests(): List<String> = synchronized(HermesPreviewPolicy.lock) {
        val requests = state.optJSONObject("remint") ?: return@synchronized emptyList()
        if (requests.length() == 0 && !rotationPending) return@synchronized emptyList()
        val gateways = requests.keys().asSequence().toList()
        state.put("remint", JSONObject())
        if (persist()) gateways else emptyList()
    }

    fun drainOutcomes(): List<Map<String, Any>> = synchronized(HermesPreviewPolicy.lock) {
        val preferences = preferences ?: return@synchronized emptyList()
        val records = readOutcomes()
        val drained = buildList {
            for (index in 0 until records.length()) {
                val entry = records.optJSONObject(index) ?: continue
                add(mapOf("outcome" to entry.optString("outcome"), "reason" to entry.optString("reason"),
                    "timestampMs" to entry.optLong("timestampMs")))
            }
        }
        val removed = try { preferences.edit().remove("outcomes").commit() }
            catch (error: RuntimeException) { false }
        // Wake counters ride the same drain so the exported log explains a
        // wake the native guard dropped before any preview work started.
        if (removed) drained + HermesWakeDiagnostics.drain(preferences) else {
            Log.w("HermesPreview", "preview.outcome_drain.failed")
            emptyList()
        }
    }

    private fun readOutcomes(): JSONArray = try {
        val encoded = preferences?.getString("outcomes", "[]") ?: "[]"
        if (encoded.length > 4096) {
            Log.w("HermesPreview", "preview.outcome_store.invalid")
            JSONArray()
        } else JSONArray(encoded)
    } catch (error: Exception) {
        Log.w("HermesPreview", "preview.outcome_store.invalid")
        JSONArray()
    }

    override fun credential(job: HermesPreviewJob, now: Long): HermesPreviewCredential? =
        synchronized(HermesPreviewPolicy.lock) {
            if (isE2e(job.signal.gatewayId) || job.signal.e2e) return null
            if (!previewEnabled(job.signal) || state.getString("generation") != job.generation) return null
            val signal = job.signal
            val newest = state.getJSONObject("newest").optJSONObject(notificationTagFor(signal)) ?: return null
            if (newest.getLong("cursor") != signal.cursor || newest.getString("eventId") != signal.eventId) return null
            val value = state.getJSONObject("credentials").optJSONObject(signal.gatewayId ?: return null) ?: return null
            val credential = HermesPreviewCredential(value.getString("gatewayId"), value.getString("deviceId"),
                value.getString("credential"), value.getLong("expiresAt"), value.getString("relayOrigin"))
            credential.takeIf { HermesPreviewPolicy.validCredential(it, origin, now) }
        }

    private fun persist(): Boolean {
        if (unreadable) return false
        return try {
            if (testRecord != null) {
                val saved = testRecord.write(state.toString())
                if (!saved) failClosed()
                return saved
            }
            val preferences = requireNotNull(preferences)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, requireNotNull(key(create = true))) // Android Keystore supplies a fresh random nonce.
            cipher.updateAAD(PREFERENCES.toByteArray(Charsets.UTF_8))
            val ciphertext = cipher.doFinal(state.toString().toByteArray(Charsets.UTF_8))
            val saved = preferences.edit()
                .putString("ciphertext", Base64.encodeToString(ciphertext, Base64.NO_WRAP))
                .putString("nonce", Base64.encodeToString(cipher.iv, Base64.NO_WRAP)).commit()
            if (!saved) failClosed()
            saved
        } catch (error: Exception) {
            failClosed()
            false
        }
    }

    private fun copyAuthority(previous: JSONObject) {
        for (field in listOf("devicePreviewsEnabled", "ownerAccount", "ownerLifetime", "ownerRetired")) {
            if (previous.has(field)) state.put(field, previous.get(field))
        }
    }

    private fun failClosed() {
        val previous = state
        state = fresh()
        copyAuthority(previous)
        if (deviceChoice() != false) state.remove("devicePreviewsEnabled")
        state.put("ownerRetired", true)
        terminalLifetime = null
        if (testRecord == null) Log.w("HermesPreview", "preview.storage.failed")
        // A failed privacy write must not resurrect the old enabled record on restart.
        rotateKey()
        try {
            val cleared = testRecord?.remove() ?: requireNotNull(preferences).edit().clear().commit()
            if (!cleared && testRecord == null) Log.w("HermesPreview", "preview.storage_clear.failed")
        } catch (error: Exception) {
            if (testRecord == null) Log.w("HermesPreview", "preview.storage_clear.failed")
        }
    }

    private fun discardUnreadable(): Boolean {
        resetPending = true
        val rotated = rotateKey()
        val removed = try {
            testRecord?.remove() ?: requireNotNull(preferences).edit()
                .remove("ciphertext").remove("nonce").commit()
        } catch (error: RuntimeException) {
            false
        }
        if (!removed && testRecord == null) Log.w("HermesPreview", "preview.storage_clear.failed")
        if (!rotated || !removed) return false
        state = fresh()
        terminalLifetime = null
        unreadable = false
        resetPending = false
        return true
    }

    private fun rotateKey(): Boolean = try {
        deleteKey()
        rotationPending = false
        true
    } catch (error: Exception) {
        rotationPending = true
        if (testRecord == null) Log.w("HermesPreview", "preview.key_clear.failed")
        false
    }

    private fun deleteKey() {
        if (testRecord != null) testRecord.deleteKey()
        else KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(KEY_ALIAS)
    }

    private fun key(create: Boolean): SecretKey? {
        val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = keys.getKey(KEY_ALIAS, null)
        if (existing is SecretKey) return existing
        check(existing == null)
        if (!create) {
            check(!keys.containsAlias(KEY_ALIAS))
            return null
        }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true).build())
        }.generateKey()
    }

    private fun fresh() = JSONObject().put("generation", UUID.randomUUID().toString())
        .put("enabled", false).put("credentials", JSONObject()).put("newest", JSONObject())
        .put("remint", JSONObject())

    companion object {
        const val PREFERENCES = "hermes_notification_preview"
        const val KEY_ALIAS = "unboundchat.hermes.notification-preview.v1"

        private fun readVeto(context: Context, terminal: Boolean = false): Boolean = try {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                !context.isDeviceProtectedStorage &&
                context.getSystemService(UserManager::class.java)?.isUserUnlocked == true &&
                readHermesPreviewVeto(File(PathUtils.getDataDirectory(context), "hermes_preview_veto"), terminal)
        } catch (error: RuntimeException) {
            false
        }
    }
}


// JVM tests replace Android-backed encrypted-record I/O, keeping store decisions intact.
internal interface HermesPreviewTestRecord {
    fun read(): String?
    fun write(record: String): Boolean
    fun deleteKey()
    fun remove(): Boolean
}


internal data class HermesRecoveryAuthority(
    val account: String?,
    val lifetime: String,
    val routes: Set<String>,
    val generation: String,
)

internal fun readHermesPreviewVeto(marker: File, terminal: Boolean = false): Boolean = try {
    val contents = marker.readText(Charsets.UTF_8)
    if (terminal) contents in setOf("on\nterminal\n", "off\nterminal\n", "enablePending\nterminal\n")
    else contents == "on\nnone\n"
} catch (error: Exception) {
    false
}
