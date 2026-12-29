// SPDX-License-Identifier: MIT
package com.marko.unboundchat.browser

/** Where a retained WebView sits when its Activity host changes. */
internal enum class RetainedViewPlacement {
    /** A headless view's optional screenshot parent in the Activity's own tree. */
    HOST_TREE,

    /**
     * The live view: inside the engine's platform-view wrapper. The engine keeps
     * that wrapper across hosts and adds it to the next FlutterView itself.
     */
    PLATFORM_VIEW,

    /** In no view tree: a closed live view, or a host without content yet. */
    DETACHED,
}

/** What an Activity host change does to each retained view. Pure, so the JVM tests pin it. */
internal object RetainedViewHosting {
    enum class HostGain { NONE, PREPARE }

    /**
     * Only what the old Activity's own tree holds leaves with it. Taking the live
     * view out of its platform-view wrapper left that wrapper empty in the next
     * host: the page stayed blank until a new platform view was created (N18).
     */
    fun releasedOnHostLoss(placement: RetainedViewPlacement): Boolean =
        placement == RetainedViewPlacement.HOST_TREE

    /**
     * A still-headless view without a parent gets its screenshot parent back. The
     * live view needs nothing: it redraws when its wrapper joins the new window.
     */
    fun onHostGain(placement: RetainedViewPlacement, headless: Boolean): HostGain =
        if (headless && placement == RetainedViewPlacement.DETACHED) HostGain.PREPARE else HostGain.NONE
}
