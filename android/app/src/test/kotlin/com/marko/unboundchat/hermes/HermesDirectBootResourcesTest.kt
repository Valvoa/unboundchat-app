// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class HermesDirectBootResourcesTest {
    @Test fun `only the wake components opt into direct boot and the unlock fallback survives process death`() {
        val root = File("../..").canonicalFile
        val factory = DocumentBuilderFactory.newInstance().apply { isNamespaceAware = true }
        val main = factory.newDocumentBuilder().parse(File(root, "android/app/src/main/AndroidManifest.xml"))
        val play = factory.newDocumentBuilder().parse(File(root, "android/app/src/play/AndroidManifest.xml"))
        val ns = "http://schemas.android.com/apk/res/android"
        fun attribute(node: org.w3c.dom.Node, name: String) = node.attributes.getNamedItemNS(ns, name)?.nodeValue
        val app = main.getElementsByTagName("application").item(0)
        assertNull(attribute(app, "directBootAware"))
        val receivers = main.getElementsByTagName("receiver")
        val receiver = (0 until receivers.length).map { receivers.item(it) }
            .single { attribute(it, "name") == ".hermes.HermesDirectBootReceiver" }
        assertEquals("true", attribute(receiver, "directBootAware"))
        assertEquals("false", attribute(receiver, "exported"))
        val actions = (receiver as org.w3c.dom.Element).getElementsByTagName("action")
        assertEquals(setOf("android.intent.action.LOCKED_BOOT_COMPLETED", "android.intent.action.BOOT_COMPLETED"),
            (0 until actions.length).map { attribute(actions.item(it), "name") }.toSet())
        for (tag in listOf("receiver", "service")) {
            val component = play.getElementsByTagName(tag).item(0)
            assertEquals("true", attribute(component, "directBootAware"))
        }
        val source = File(root, "android/app/src/play/kotlin/com/marko/unboundchat/hermes/HermesFirebaseMessagingService.kt").readText()
        assertTrue(source.contains("HermesDirectBoot.receive(this)"))
        assertTrue(source.indexOf("HermesDirectBoot.receive(this)") < source.indexOf("ServerAlertPush.receive"))
        val helper = File(root, "android/app/src/main/kotlin/com/marko/unboundchat/hermes/HermesDirectBoot.kt").readText()
        assertTrue(helper.contains("IntentFilter(Intent.ACTION_USER_UNLOCKED)"))
        val initialization = helper.substring(helper.indexOf("private fun workManager"), helper.indexOf("private class AndroidPort"))
        assertTrue(initialization.contains("check(unlocked(context))"))
        assertTrue(initialization.indexOf("check(unlocked(context))") < initialization.indexOf("AppInitializer.getInstance"))
        assertFalse(helper.contains("FlutterEngine"))
        assertFalse(helper.contains("HermesNotificationStrings.preferences"))
    }

    @Test fun `all app locales have native translations from the same reviewed strings`() {
        val root = File("../..").canonicalFile
        val arbs = File(root, "lib/l10n").listFiles()!!.filter { it.name.matches(Regex("app_.*\\.arb")) }
        assertEquals(31, arbs.size)
        for (arb in arbs) {
            val locale = arb.name.removePrefix("app_").removeSuffix(".arb")
            val suffix = if (locale == "en") "" else "-" + when (locale) {
                "he" -> "iw"
                "id" -> "in"
                "zh_TW" -> "zh-rTW"
                else -> locale
            }
            val resource = File(root, "android/app/src/main/res/values$suffix/hermes_direct_boot.xml")
            val nodes = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(resource).getElementsByTagName("string")
            val values = (0 until nodes.length).associate {
                val node = nodes.item(it)
                node.attributes.getNamedItem("name").nodeValue to node.textContent.replace("\\'", "'")
            }
            val source = JSONObject(arb.readText())
            assertEquals(locale, source.getString("hermesNotificationNewMessage"), values["hermes_direct_boot_new_message"])
            assertEquals(locale, source.getString("hermesNotificationChannelName"), values["hermes_direct_boot_channel_name"])
            assertEquals(locale, source.getString("hermesNotificationChannelDescription"), values["hermes_direct_boot_channel_description"])
        }
    }
}
