// SPDX-License-Identifier: MIT
package com.marko.unboundchat

import android.content.Context
import io.flutter.embedding.android.RenderMode

/** Keep Texture's lifecycle workaround unless Surface was explicitly selected. */
internal fun resolveRenderMode(stored: String?): RenderMode =
    if (stored == "surface") RenderMode.surface else RenderMode.texture

internal object RenderModePreferences {
    const val FILE = "render_mode_prefs"
    const val KEY = "mode"

    fun read(context: Context): RenderMode = resolveRenderMode(
        context.getSharedPreferences(FILE, Context.MODE_PRIVATE).all[KEY] as? String,
    )
}
