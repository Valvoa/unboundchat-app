// SPDX-License-Identifier: MIT
package com.marko.unboundchat.browser

/** Main-thread ownership survives the plugin's disposal ACK and lost renderer replies. */
internal class CodeSandboxWebViewOwner {
    interface View {
        fun awaitBlank(onFinished: () -> Unit)
        fun terminateRenderer(): String
        fun removeFromParent()
        fun destroy()
        fun dropReferences()
    }

    private var view: View? = null
    private var closing = false
    private var destroyed = false
    private var detached = false
    private var renderer: String? = null
    private var rendererErrorType: String? = null
    private var receipt: Map<String, Any>? = null
    private var failure: Exception? = null
    private class Observer(val ok: (Map<String, Any>) -> Unit, val error: (Exception) -> Unit)
    private val observers = mutableListOf<Observer>()
    val retired: Boolean get() = receipt != null

    fun attach(view: View) {
        check(!retired && this.view == null)
        this.view = view
    }

    fun beginDisposal(dispose: () -> Unit) {
        if (closing || retired) return
        closing = true
        try {
            dispose()
        } finally {
            // Replace the plugin's untracked destroy callback before the next
            // main-loop turn. Both blank-load and forced retirement use one guard.
            view?.awaitBlank {
                try {
                    retire(force = false)
                } catch (error: Exception) {
                    // Method-channel observers export this failure through Dart.
                    // Retain the target so a later force request can retry.
                    failure = error
                    observers.toList().also { observers.clear() }.forEach { it.error(error) }
                }
            }
        }
    }

    fun observe(onError: (Exception) -> Unit, onRetired: (Map<String, Any>) -> Unit) {
        receipt?.let { onRetired(it); return }
        failure?.let { onError(it); return }
        observers.add(Observer(onRetired, onError))
    }

    fun retire(force: Boolean): Map<String, Any> {
        receipt?.let { return it }
        val target = view
        if (target != null) {
            if (force && renderer == null) {
                renderer = try {
                    target.terminateRenderer()
                } catch (error: Exception) {
                    // The receipt carries this error to Dart's exported log;
                    // renderer refusal must never prevent WebView destruction.
                    rendererErrorType = error.javaClass.simpleName
                    "error"
                }
            }
            if (!detached) {
                target.removeFromParent()
                detached = true
            }
            if (!destroyed) {
                target.destroy()
                destroyed = true
            }
            target.dropReferences()
            view = null
        }
        val confirmed = mapOf<String, Any>(
            "retired" to true,
            "forced" to force,
            "renderer" to (renderer ?: "not_requested"),
            "rendererErrorType" to (rendererErrorType ?: "none"),
        )
        receipt = confirmed
        observers.toList().also { observers.clear() }.forEach { it.ok(confirmed) }
        return confirmed
    }
}
