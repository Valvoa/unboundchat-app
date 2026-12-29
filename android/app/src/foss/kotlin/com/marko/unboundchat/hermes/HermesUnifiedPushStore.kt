// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONObject
import java.security.KeyStore
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Backup-excluded, authenticated endpoint state. Callback instances fence departure. */
internal class HermesUnifiedPushStore(context: Context) {
    private val prefs = context.getSharedPreferences(NAME, Context.MODE_PRIVATE)
    private fun key(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(NAME, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(NAME, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
            generateKey()
        }
    }
    private fun read(): JSONObject {
        val encoded = prefs.getString("record", null) ?: return JSONObject()
        val bytes = Base64.decode(encoded, Base64.NO_WRAP)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
        cipher.updateAAD(NAME.toByteArray())
        return JSONObject(String(cipher.doFinal(bytes.copyOfRange(12, bytes.size)), Charsets.UTF_8))
    }
    private fun write(value: JSONObject) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        cipher.updateAAD(NAME.toByteArray())
        check(prefs.edit().putString("record", Base64.encodeToString(
            cipher.iv + cipher.doFinal(value.toString().toByteArray(Charsets.UTF_8)), Base64.NO_WRAP)).commit())
    }
    fun instance(): String = synchronized(lock) {
        val state = read()
        state.optString("instance").takeIf { it.isNotEmpty() } ?: UUID.randomUUID().toString().also {
            state.put("instance", it); state.remove("credential"); write(state)
        }
    }
    fun accepts(instance: String) = synchronized(lock) { read().optString("instance") == instance }
    fun credential(): String? = synchronized(lock) { read().optString("credential").takeIf { it.isNotEmpty() } }
    fun endpoint(instance: String, credential: String?): Boolean = synchronized(lock) {
        val state = read()
        if (state.optString("instance") != instance) return false
        if (credential == null) state.remove("credential") else state.put("credential", credential)
        write(state)
        true
    }
    fun depart(): String? = synchronized(lock) {
        val state = read()
        val old = state.optString("instance").takeIf { it.isNotEmpty() }
            ?: state.optString("pendingDeparture").takeIf { it.isNotEmpty() }
        write(JSONObject().apply { if (old != null) put("pendingDeparture", old) })
        old
    }
    fun pendingDeparture(): String? = synchronized(lock) {
        read().optString("pendingDeparture").takeIf { it.isNotEmpty() }
    }
    fun finishDeparture(instance: String) = synchronized(lock) {
        val state = read()
        if (state.optString("pendingDeparture") == instance) {
            state.remove("pendingDeparture"); write(state)
        }
    }
    fun unregistered(instance: String): Boolean = synchronized(lock) {
        val state = read()
        if (state.optString("instance") != instance) return false
        state.remove("instance"); state.remove("credential"); write(state)
        true
    }
    companion object {
        private const val NAME = "hermes_unifiedpush"
        val lock = Any()
    }
}
