// SPDX-License-Identifier: MIT
package com.marko.unboundchat.desktop

import org.junit.Assert.*
import org.junit.Test

class DesktopCaptureOwnershipTest {
    @Test fun backgroundReleaseWaitsForFocus() {
        val owner = DesktopCaptureOwnership()
        assertEquals(DesktopCaptureOwnership.Action.PROTECT, owner.apply(true, false, true))
        assertEquals(DesktopCaptureOwnership.Action.NONE, owner.apply(false, true, false))
        assertTrue(owner.ownsFlag)
        assertEquals(DesktopCaptureOwnership.Action.RELEASE, owner.apply(false, true, true))
        assertFalse(owner.ownsFlag)
    }
    @Test fun neverClearsAnotherWindowsPolicy() {
        val owner = DesktopCaptureOwnership()
        assertEquals(DesktopCaptureOwnership.Action.NONE, owner.apply(true, true, true))
        assertEquals(DesktopCaptureOwnership.Action.NONE, owner.apply(false, true, true))
    }
    @Test fun reclaimsProtectionAfterForegroundPolicyClearsIt() {
        val owner = DesktopCaptureOwnership()
        owner.apply(true, true, false)
        assertEquals(DesktopCaptureOwnership.Action.PROTECT, owner.apply(true, false, true))
        assertEquals(DesktopCaptureOwnership.Action.RELEASE, owner.apply(false, true, true))
    }
    @Test fun aNewHostCannotUncoverTheOldWindow() {
        val owner = DesktopCaptureOwnership()
        owner.apply(true, false, true)
        owner.newHost()
        assertEquals(DesktopCaptureOwnership.Action.NONE, owner.apply(false, true, true))
        assertEquals(DesktopCaptureOwnership.Action.PROTECT, owner.apply(true, false, true))
    }
    @Test fun overlappingOwnersKeepTheWindowProtected() {
        val owner = DesktopCaptureOwnership()
        owner.apply(true, false, true)
        assertEquals(DesktopCaptureOwnership.Action.NONE, owner.apply(true, true, true))
        assertEquals(DesktopCaptureOwnership.Action.RELEASE, owner.apply(false, true, true))
    }
}
