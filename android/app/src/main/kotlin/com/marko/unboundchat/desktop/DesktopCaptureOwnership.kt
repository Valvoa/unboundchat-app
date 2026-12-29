// SPDX-License-Identifier: MIT
package com.marko.unboundchat.desktop

/** A retiring window keeps its flag. A new host never inherits flag ownership. */
internal class DesktopCaptureOwnership {
    enum class Action { NONE, PROTECT, RELEASE }
    var ownsFlag = false
        private set

    fun newHost() { ownsFlag = false }

    fun apply(requested: Boolean, secure: Boolean, focused: Boolean): Action {
        if (requested && !secure) {
            ownsFlag = true
            return Action.PROTECT
        }
        if (!requested && ownsFlag && focused) {
            ownsFlag = false
            return Action.RELEASE
        }
        return Action.NONE
    }
}
