// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes
import org.junit.Assert.*
import org.junit.Test
class HermesMediaExportChannelTest {
    @Test fun numbersDoNotCoerceStringsOrFractions() {
        assertEquals(7L,HermesMediaExportChannel.number(mapOf("n" to 7),"n"))
        for(value in listOf("7",7.0,-1,0,true)) {
            try { HermesMediaExportChannel.number(mapOf("n" to value),"n"); fail() } catch(_:IllegalArgumentException) {}
        }
    }
    @Test fun exactlyOneModeWordIsAccepted() {
        assertEquals(HermesMediaExportController.Mode.SAVE,HermesMediaExportChannel.mode(mapOf("mode" to "save")))
        assertEquals(HermesMediaExportController.Mode.SHARE,HermesMediaExportChannel.mode(mapOf("mode" to "share")))
        assertEquals(HermesMediaExportController.Mode.VIEW,HermesMediaExportChannel.mode(mapOf("mode" to "view")))
        // No pair of booleans can reach a mode, so "share and view at once" is
        // unrepresentable rather than merely rejected.
        for(args in listOf(mapOf("mode" to true),mapOf("mode" to "Save"),mapOf("mode" to ""),mapOf("share" to true, "view" to true),emptyMap())) {
            try { HermesMediaExportChannel.mode(args); fail() } catch(_:IllegalArgumentException) {}
        }
    }
    @Test fun onlySaveIsUnproxied() {
        val intent = HermesMediaExportController.Intent("i",HermesMediaExportController.Owner("s",1L,"n"),"r","a",1L,"p",1L,"h","n","text/plain",HermesMediaExportController.Mode.SAVE)
        assertFalse(intent.proxied)
        assertTrue(intent.copy(mode=HermesMediaExportController.Mode.SHARE).proxied)
        assertTrue(intent.copy(mode=HermesMediaExportController.Mode.VIEW).proxied)
    }
    @Test fun stringsDoNotCoerceOtherValues() {
        assertEquals("abc",HermesMediaExportChannel.string(mapOf("s" to "abc"),"s"))
        try { HermesMediaExportChannel.string(mapOf("s" to 3),"s"); fail() } catch(_:IllegalArgumentException) {}
    }
}
