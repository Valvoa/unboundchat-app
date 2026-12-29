// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import io.flutter.embedding.android.RenderMode
import org.junit.Assert.assertEquals
import org.junit.Test

class RenderModePreferencesTest {
    @Test fun defaultsToTextureForMissingAndUnknownValues() {
        for (stored in listOf(null, "", "invalid", "SURFACE", "Texture")) {
            assertEquals(RenderMode.texture, resolveRenderMode(stored))
        }
    }

    @Test fun explicitTextureKeepsTheLifecycleWorkaround() {
        assertEquals(RenderMode.texture, resolveRenderMode("texture"))
    }

    @Test fun explicitSurfaceOptsIntoTheExperiment() {
        assertEquals(RenderMode.surface, resolveRenderMode("surface"))
    }
}
