// SPDX-License-Identifier: MIT
package com.marko.unboundchat.browser

import com.marko.unboundchat.browser.RetainedViewHosting.HostGain
import org.junit.Assert.*
import org.junit.Test

class RetainedViewHostingTest {
    @Test fun aLiveViewStaysInItsPlatformViewWrapperWhenTheActivityGoes() {
        // The engine re-adds the wrapper to the next FlutterView. Emptying it
        // left the live page blank after Home until the sheet was reopened.
        assertFalse(RetainedViewHosting.releasedOnHostLoss(RetainedViewPlacement.PLATFORM_VIEW))
    }

    @Test fun onlyTheOldActivitysOwnTreeIsReleased() {
        assertTrue(RetainedViewHosting.releasedOnHostLoss(RetainedViewPlacement.HOST_TREE))
        assertFalse(RetainedViewHosting.releasedOnHostLoss(RetainedViewPlacement.DETACHED))
    }

    @Test fun aNewHostPreparesOnlyParentlessHeadlessViews() {
        assertEquals(HostGain.PREPARE, RetainedViewHosting.onHostGain(RetainedViewPlacement.DETACHED, headless = true))
        // A headless view still under a parent would make addView throw.
        assertEquals(HostGain.NONE, RetainedViewHosting.onHostGain(RetainedViewPlacement.HOST_TREE, headless = true))
        // A live view's wrapper is moved by the engine; a closed live view is
        // re-hosted by the platform-view factory when the sheet opens again.
        assertEquals(HostGain.NONE, RetainedViewHosting.onHostGain(RetainedViewPlacement.PLATFORM_VIEW, headless = false))
        assertEquals(HostGain.NONE, RetainedViewHosting.onHostGain(RetainedViewPlacement.DETACHED, headless = false))
    }

    @Test fun aHostChangeRoundTripKeepsTheLiveViewHosted() {
        // Detach then attach, as Don't keep activities does on Home and return.
        var live = RetainedViewPlacement.PLATFORM_VIEW
        var headless = RetainedViewPlacement.HOST_TREE
        if (RetainedViewHosting.releasedOnHostLoss(live)) live = RetainedViewPlacement.DETACHED
        if (RetainedViewHosting.releasedOnHostLoss(headless)) headless = RetainedViewPlacement.DETACHED
        if (RetainedViewHosting.onHostGain(headless, headless = true) == HostGain.PREPARE) {
            headless = RetainedViewPlacement.HOST_TREE
        }
        assertEquals(RetainedViewPlacement.PLATFORM_VIEW, live)
        assertEquals(RetainedViewPlacement.HOST_TREE, headless)
    }
}
