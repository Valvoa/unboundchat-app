// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import io.flutter.util.PathUtils
import java.io.File
import java.security.KeyStore
import android.test.AndroidTestCase
import android.util.Base64
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Real Android Keystore tests: deliberately not runnable as local JVM tests. */
@Suppress("DEPRECATION")
class HermesPreviewStoreTest : AndroidTestCase() {
    private val signal = HermesSignal(HermesSignalKind.WAKE, "unbound_relay_event", "g", "c", "e", 1, "final")
    private fun value() = HermesPreviewCredential("g", "d", "private-preview-credential",
        System.currentTimeMillis() + 60000,
        if (context.packageName.endsWith(".staging")) "https://hermes-android-staging.unboundchat.net"
        else "https://hermes.unboundchat.net")

    private fun marker() = File(PathUtils.getDataDirectory(context), "hermes_preview_veto")

    override fun setUp() {
        super.setUp()
        marker().writeText("on\nnone\n")
        assertTrue(context.getSharedPreferences(HermesPreviewStore.PREFERENCES, 0).edit().clear().commit())
    }

    override fun tearDown() {
        HermesPreviewStore(context).setE2eContext(null, emptyList(), false)
        HermesPreviewStore(context).clear(null)
        marker().delete()
        super.tearDown()
    }

    fun testEncryptedRoundTripPreservesRepeatedChoiceAndRotatesChangedChoice() {
        val store = HermesPreviewStore(context)
        assertTrue(store.setDeviceChoice(false, true))
        assertTrue(store.clear(null))
        assertTrue(store.set(value()))
        assertTrue(store.setEnabled(true))
        assertTrue(store.receive(signal))
        val job = requireNotNull(store.job(signal, System.currentTimeMillis()))
        val prefs = context.getSharedPreferences(HermesPreviewStore.PREFERENCES, 0)
        assertEquals(setOf("ciphertext", "nonce"), prefs.all.keys)
        assertFalse(prefs.all.toString().contains("private-preview-credential"))
        val nonce = prefs.getString("nonce", null)
        assertNotNull(HermesPreviewStore(context).credential(job, System.currentTimeMillis()))
        assertTrue(store.setEnabled(true))
        assertEquals(nonce, prefs.getString("nonce", null))
        assertNotNull(store.credential(job, System.currentTimeMillis()))
        assertTrue(store.setEnabled(false))
        assertFalse(nonce == prefs.getString("nonce", null))
        assertNull(store.credential(job, System.currentTimeMillis()))
    }

    fun testPrivacyAndClearSurviveRestart() {
        val store = HermesPreviewStore(context)
        assertTrue(store.setDeviceChoice(false, true))
        store.clear(null); store.set(value()); store.setEnabled(true); store.receive(signal)
        val job = requireNotNull(store.job(signal, System.currentTimeMillis()))
        assertTrue(store.setEnabled(false))
        assertNull(HermesPreviewStore(context).credential(job, System.currentTimeMillis()))
        store.setEnabled(true)
        assertTrue(store.clear(null))
        assertNull(HermesPreviewStore(context).job(signal, System.currentTimeMillis()))
    }

    fun testGatewayRemovalFencesOldWorkAndAllowsNewCursor() {
        val store = HermesPreviewStore(context)
        assertTrue(store.setDeviceChoice(false, true))
        store.clear(null); store.set(value()); store.setEnabled(true); store.receive(signal)
        val job = requireNotNull(store.job(signal, System.currentTimeMillis()))
        assertTrue(store.clear("g"))
        assertNull(store.credential(job, System.currentTimeMillis()))
        assertTrue(store.set(value().copy(deviceId = "replacement-device")))
        assertTrue(store.receive(signal.copy(cursor = 0)))
        assertNotNull(store.job(signal.copy(cursor = 0), System.currentTimeMillis()))
    }

    fun testLocalResolutionBindsCurrentEventCursorAndGeneration() {
        val store = HermesPreviewStore(context)
        assertTrue(store.setDeviceChoice(false, true))
        store.clear(null); store.setEnabled(true); store.receive(signal)
        assertFalse(store.allowsLocal(signal.copy(cursor = 0)))
        val (resolved, generation) = requireNotNull(store.resolveLocalSignal(signal.copy(cursor = 0)))
        assertEquals(signal.cursor, resolved.cursor)
        assertTrue(store.allowsLocal(resolved, generation))
        assertNull(store.resolveLocalSignal(signal.copy(eventId = "other")))
        store.setEnabled(false); store.setEnabled(true)
        assertFalse(store.allowsLocal(resolved, generation))
        store.clear(null); store.setEnabled(true); store.receive(signal.copy(cursor = 0))
        assertTrue(store.allowsLocal(signal.copy(cursor = 0)))
        assertFalse(store.allowsLocal(signal))
    }

    fun testE2eRestartKeepsGuestAuthoritySeparateFromLegacyGeneration() {
        val store = HermesPreviewStore(context)
        assertTrue(store.setDeviceChoice(false, true))
        store.clear(null); store.set(value()); store.setEnabled(true); store.receive(signal)
        val legacy = requireNotNull(store.job(signal, System.currentTimeMillis()))
        assertTrue(store.admitOwner(null, "guest", null))
        assertTrue(store.setE2eContext(null, listOf("gw-private"), true))
        assertNotNull(store.credential(legacy, System.currentTimeMillis()))
        val privateSignal = signal.copy(gatewayId = "gw-private")
        assertTrue(store.receive(privateSignal))
        val job = requireNotNull(store.job(privateSignal, System.currentTimeMillis()))
        assertNull(store.credential(job, System.currentTimeMillis()))
        val restarted = HermesPreviewStore(context)
        assertTrue(restarted.isE2e("gw-private"))
        assertTrue(restarted.allowsE2e(job))
        assertTrue(restarted.allowsLocal(privateSignal, job.generation))
        assertNull(restarted.e2eAccount())
        assertTrue(restarted.setE2eContext(null, listOf("gw-private"), false))
        assertFalse(restarted.allowsE2e(job))
        assertNotNull(restarted.credential(legacy, System.currentTimeMillis()))
    }

    fun testNeutralWakeNeverPinsAnUntrustedHighCursorAcrossEpochs() {
        val store = HermesPreviewStore(context)
        assertTrue(store.setDeviceChoice(false, true))
        assertTrue(store.admitOwner(null, "guest", null))
        assertTrue(store.setE2eContext(null, listOf("gw-private"), true))
        val high = HermesE2eWake("gw-private", "ab".repeat(16), 1, 9007199254740991L).signal()
        val valid = HermesE2eWake("gw-private", "ab".repeat(16), 1, 42).signal()
        val rotated = HermesE2eWake("gw-private", "ab".repeat(16), 2, 1).signal()
        assertTrue(store.receive(high))
        assertTrue(store.receive(valid))
        assertFalse(store.receive(valid))
        assertTrue(store.receive(rotated))
        val job = requireNotNull(store.job(rotated, System.currentTimeMillis()))
        assertTrue(store.setE2eContext(null, emptyList(), false))
        assertTrue(store.set(value().copy(gatewayId = "gw-private")))
        assertTrue(store.setEnabled(true))
        assertNull(store.credential(job, System.currentTimeMillis()))
    }

    fun testMissingDeviceChoiceClosesBothAuthorities() {
        val store = HermesPreviewStore(context)
        assertTrue(store.set(value()))
        assertTrue(store.setEnabled(true))
        assertTrue(store.admitOwner(null, "guest", null))
        assertTrue(store.setE2eContext(null, listOf("gw-private"), true))
        val privateSignal = signal.copy(gatewayId = "gw-private")
        assertTrue(store.receive(signal))
        assertTrue(store.receive(privateSignal))
        val reloaded = HermesPreviewStore(context)
        assertNull(reloaded.job(signal, System.currentTimeMillis()))
        assertNull(reloaded.job(privateSignal, System.currentTimeMillis()))
        assertFalse(reloaded.allowsLocal(signal))
        assertFalse(reloaded.allowsLocal(privateSignal))
    }

    fun testMissingAliasAndWakePreserveUnreadableCiphertextThenForegroundRepairs() {
        val store = HermesPreviewStore(context)
        assertTrue(store.setDeviceChoice(true, true))
        assertTrue(store.set(value()))
        val preferences = context.getSharedPreferences(HermesPreviewStore.PREFERENCES, 0)
        val originalCiphertext = preferences.getString("ciphertext", null)
        val originalNonce = preferences.getString("nonce", null)
        val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        keys.deleteEntry(HermesPreviewStore.KEY_ALIAS)

        val unreadable = HermesPreviewStore(context)
        assertTrue(unreadable.receive(signal))
        assertFalse(unreadable.allowsLocal(signal))
        assertFalse(HermesPreviewStore(context).allowsLocal(signal))
        assertEquals(originalCiphertext, preferences.getString("ciphertext", null))
        assertEquals(originalNonce, preferences.getString("nonce", null))
        assertFalse(keys.containsAlias(HermesPreviewStore.KEY_ALIAS))

        assertTrue(unreadable.admitOwner("owner", "fresh-owner", null, deviceEnabled = true))
        assertTrue(keys.containsAlias(HermesPreviewStore.KEY_ALIAS))
        assertTrue(HermesPreviewStore(context).acceptsOwner("owner", "fresh-owner"))
        assertCiphertextInvalid(originalCiphertext!!, originalNonce!!)
    }

    fun testOffAndRetirementInvalidateOldCiphertext() {
        for (off in listOf(true, false)) {
            val prefs = context.getSharedPreferences(HermesPreviewStore.PREFERENCES, 0)
            assertTrue(prefs.edit().clear().commit())
            val store = HermesPreviewStore(context)
            assertTrue(store.admitOwner("owner", "original-owner", null, deviceEnabled = true))
            assertTrue(store.set(value()))
            val ciphertext = requireNotNull(prefs.getString("ciphertext", null))
            val nonce = requireNotNull(prefs.getString("nonce", null))
            if (off) {
                assertTrue(store.setDeviceChoice(false, false))
            } else {
                assertTrue(store.closeOwner("owner", "original-owner"))
            }
            assertNull(HermesPreviewStore(context).job(signal, System.currentTimeMillis()))
            assertCiphertextInvalid(ciphertext, nonce)
        }
    }

    private fun assertCiphertextInvalid(ciphertext: String, nonce: String) {
        val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val key = keys.getKey(HermesPreviewStore.KEY_ALIAS, null) as SecretKey
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, Base64.decode(nonce, Base64.NO_WRAP)))
        cipher.updateAAD(HermesPreviewStore.PREFERENCES.toByteArray(Charsets.UTF_8))
        try {
            cipher.doFinal(Base64.decode(ciphertext, Base64.NO_WRAP))
            fail("the current alias can still decrypt the earlier record")
        } catch (_: AEADBadTagException) {
            // The old plaintext is no longer recoverable through the alias.
        }
    }

    fun testTamperFailsClosed() {
        val store = HermesPreviewStore(context)
        assertTrue(store.setDeviceChoice(false, true))
        store.clear(null); store.set(value()); store.setEnabled(true); store.receive(signal)
        val job = requireNotNull(store.job(signal, System.currentTimeMillis()))
        val prefs = context.getSharedPreferences(HermesPreviewStore.PREFERENCES, 0)
        prefs.edit().putString("ciphertext", "AAAA").commit()
        assertNull(HermesPreviewStore(context).credential(job, System.currentTimeMillis()))
    }
}
