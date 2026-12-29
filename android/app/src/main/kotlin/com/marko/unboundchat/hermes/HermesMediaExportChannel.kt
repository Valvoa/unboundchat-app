// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.app.Activity
import android.content.Context
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.InputStream
import java.io.OutputStream
import java.util.UUID

/** Only typed export operations; never a general path or URI-opening channel. */
class HermesMediaExportChannel(
    context: Context,
    messenger: BinaryMessenger,
    /** True while any export is unreplied; its picker can outlive its host. */
    private val onWorkChanged: (Boolean) -> Unit = {},
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "com.marko.unboundchat/hermes_media_export")
    private val appContext = context.applicationContext
    private val controller = HermesMediaExports.controller(appContext)
    private val main = Handler(Looper.getMainLooper())
    private val session = UUID.randomUUID().toString()
    private val initialized = java.util.concurrent.CountDownLatch(1)
    private val sessionStart = HermesExportSessionStart({ controller.startSession(session) }, SystemClock::elapsedRealtime)
    @Volatile private var closed = false
    private val requests = HermesExportRequests<Pending, Activity>(SystemClock::elapsedRealtime) {
        if (!closed) onWorkChanged(it)
    }
    private class Pending(val ticket: HermesMediaExportController.Ticket, val reply: MethodChannel.Result) {
        var replied = false
        var offered = false
    }
    private val expiryQueued = java.util.concurrent.atomic.AtomicBoolean(false)
    private val expiry = object : Runnable {
        override fun run() {
            if (expiryQueued.compareAndSet(false, true)) HermesMediaExports.io.execute {
                try { controller.expire() } catch (_: Exception) { /* Admission retains visible cleanup debt. */ }
                finally { expiryQueued.set(false) }
            }
            requests.overdue()?.let { overdue ->
                controller.invalidate(overdue.ticket.intent.owner, id = overdue.ticket.intent.id)
                complete(overdue, "cancelled")
            }
            if (!closed) main.postDelayed(this, 1000)
        }
    }

    fun attach(host: Activity) = requests.attach(host)

    // Closing the picker or failing the request here lost every Save under
    // Don't keep activities. Only a terminal outcome (result, cancel,
    // deadline, engine death) ends a request.
    fun detach(host: Activity) = requests.detach(host)

    fun start() {
        channel.setMethodCallHandler(this)
        HermesMediaExports.io.execute {
            try {
                // A failed start is retried by the next bindOwner (bounded).
                if (!closed && sessionStart.ensure() && closed) { controller.invalidateSession(session); controller.cleanup() }
            } catch (_: Exception) { /* Disposed while starting: dispose's own cleanup retries. */ } finally { initialized.countDown() }
        }
        main.post(expiry)
    }

    fun dispose() {
        closed = true
        controller.invalidateSession(session)
        // The engine is going away: no reply can matter, but every request
        // still ends here so no slot or ticket outlives its channel.
        for (operation in requests.inFlight()) complete(operation, "unavailable")
        requests.dispose()
        channel.setMethodCallHandler(null)
        main.removeCallbacks(expiry)
        HermesMediaExports.io.execute {
            initialized.await()
            try { controller.cleanup() } catch (_: Exception) { /* Retained and retried by the next session. */ }
        }
    }

    private fun finishPicker(request: Int) {
        try { requests.host?.finishActivity(request) } catch (_: Exception) {
            // The owner is already fenced. A detached Activity must not skip
            // actual file cleanup or expose platform exception paths.
            android.util.Log.w("HermesMediaExport", "picker_close_unavailable")
        }
    }

    /**
     * Ends a request whose only remaining work is a picker that may never
     * return (the host is gone, or the result was lost). Requests still doing
     * file I/O end by themselves once the controller fence fails them.
     */
    private fun abandon(operation: Pending) {
        if (requests.awaitsPicker(operation)) complete(operation, "cancelled")
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (closed) { result.error("unavailable", null, null); return }
        try {
            val args = call.arguments as? Map<*, *> ?: throw IllegalArgumentException()
            when (call.method) {
                "bindOwner" -> {
                    require(args.keys == setOf("epoch", "namespace"))
                    val owner = HermesMediaExportController.Owner(session, number(args, "epoch"), string(args, "namespace"))
                    // Share and view are the same physical capability: both hand
                    // another app a read-only proxy descriptor, which needs API 26.
                    work(result) { controller.bind(owner); mapOf("session" to session, "epoch" to owner.epoch, "namespace" to owner.namespace, "canSave" to true, "canShare" to (Build.VERSION.SDK_INT >= 26), "canView" to (Build.VERSION.SDK_INT >= 26)) }
                }
                "quiescePartition" -> {
                    require(args.keys == setOf("namespace"))
                    val namespace = string(args, "namespace")
                    controller.invalidatePartition(namespace)
                    requests.inFlight().filter { it.ticket.intent.owner.namespace == namespace }.forEach(::abandon)
                    work(result, cleanup = true) {
                        controller.cleanup()
                        sessionStart.settled()
                        mapOf("namespace" to namespace, "settled" to true)
                    }
                }
                "closeOwner", "cancelRoute", "cancel" -> {
                    val allowed = setOf("session", "epoch", "namespace") + when (call.method) { "cancelRoute" -> setOf("route"); "cancel" -> setOf("id"); else -> emptySet() }
                    require(args.keys == allowed)
                    val owner = owner(args)
                    val route = if (call.method == "cancelRoute") string(args, "route") else null
                    val id = if (call.method == "cancel") string(args, "id") else null
                    controller.invalidate(owner, route, id) // Fence synchronously, before dispatching cleanup.
                    // A Save waiting on its picker has no native source I/O, and a
                    // proxied export past its chooser reads only the fenced copy, so
                    // both end now; a late selection lands on a stale request code.
                    requests.inFlight().filter { it.ticket.intent.owner == owner && (route == null || route == it.ticket.intent.route) && (id == null || id == it.ticket.intent.id) }
                        .forEach(::abandon)
                    work(result, cleanup = true) { controller.cleanup(); mapOf("session" to session, "epoch" to owner.epoch, "namespace" to owner.namespace, "settled" to true) }
                }
                "export" -> export(args, result)
                else -> result.notImplemented()
            }
        } catch (_: Exception) { result.error("invalid", null, null) }
    }

    private fun export(args: Map<*, *>, result: MethodChannel.Result) {
        if (requests.host == null) { result.error("unavailable", null, null); return }
        require(args.keys == setOf("session", "epoch", "namespace", "id", "route", "asset", "generation", "source", "size", "hash", "name", "mime", "mode"))
        if (!requests.canAdmit()) { result.error("busy", null, null); return }
        val intent = HermesMediaExportController.Intent(string(args,"id"), owner(args), string(args,"route"), string(args,"asset"), number(args,"generation"), string(args,"source"), number(args,"size"), string(args,"hash"), string(args,"name"), string(args,"mime"), mode(args))
        if (intent.proxied && Build.VERSION.SDK_INT < 26) { result.error("unavailable", null, null); return }
        val ticket = controller.begin(intent)
        val operation = Pending(ticket, result)
        requests.admit(operation)
        if (intent.proxied) {
            HermesMediaExports.io.execute {
                try {
                    controller.prepareProxy(ticket)
                    main.post {
                        try {
                            controller.check(ticket)
                            if (closed) throw IllegalStateException()
                            val host = requests.host ?: throw IllegalStateException()
                            val uri = Uri.parse("content://${appContext.packageName}.hermes.media.export/${ticket.token}")
                            // Read-only in both modes: the grant never carries
                            // FLAG_GRANT_WRITE_URI_PERMISSION and the provider
                            // refuses every write, so a viewer can only read.
                            //
                            // A viewer keeps reading after its chooser returns, so a
                            // view ticket is deliberately not released in
                            // onActivityResult. It ends exactly where a share ticket
                            // does: when the route or owner is invalidated (Dart holds
                            // the export scope open for a proxied result) or when the
                            // controller's existing bounded LIFETIME_MS deadline
                            // retires it in the one-second expiry sweep.
                            val target = if (intent.mode == HermesMediaExportController.Mode.SHARE) {
                                Intent(Intent.ACTION_SEND).setType(intent.mime).putExtra(Intent.EXTRA_STREAM, uri)
                            } else {
                                Intent(Intent.ACTION_VIEW).setDataAndType(uri, intent.mime)
                            }
                            target.apply { clipData = ClipData.newRawUri(intent.name, uri) }
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            // The chooser itself always resolves, so with no viewer
                            // installed it opens empty instead of throwing below. Ask
                            // first (visible through the manifest's VIEW <queries>).
                            if (intent.mode == HermesMediaExportController.Mode.VIEW &&
                                target.resolveActivity(host.packageManager) == null) {
                                failed(operation, "no_handler")
                                return@post
                            }
                            try {
                                val chooser = Intent.createChooser(target, null).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                if (!requests.launch(operation) { launcher, code -> launcher.startActivityForResult(chooser, code) }) {
                                    failed(operation)
                                    return@post
                                }
                            } catch (_: android.content.ActivityNotFoundException) {
                                // Nothing installed can open this type. Its own status
                                // lets Dart offer the ordinary save/share menu instead.
                                failed(operation, "no_handler")
                                return@post
                            }
                            operation.offered = true // Result waits for chooser return; native ownership continues.
                        } catch (_: Exception) { failed(operation) }
                    }
                } catch (_: Exception) { main.post { failed(operation) } }
            }
        } else {
            try {
                controller.check(ticket)
                val picker = Intent(Intent.ACTION_CREATE_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE).setType(intent.mime)
                    .putExtra(Intent.EXTRA_TITLE, intent.name)
                if (!requests.launch(operation) { launcher, code -> launcher.startActivityForResult(picker, code) }) failed(operation)
            } catch (_: Exception) { failed(operation) }
        }
    }

    fun onActivityResult(request: Int, result: Int, data: Intent?): Boolean {
        val operation = when (val delivery = requests.result(request)) {
            is HermesExportRequests.Delivery.Live -> delivery.op
            // Its request already ended (cancel, deadline): never write, and
            // never let it complete a newer request.
            HermesExportRequests.Delivery.Stale -> return true
            HermesExportRequests.Delivery.Foreign -> return false
        }
        if (operation.ticket.intent.proxied) {
            // Android chooser result codes do not reliably distinguish selection from dismissal.
            // Unknown outcomes retain the original, non-extendable deadline.
            val offered = if (operation.ticket.intent.mode == HermesMediaExportController.Mode.SHARE) "shared" else "viewed"
            complete(operation, if (operation.offered) offered else "cancelled")
            return true
        }
        val uri = data?.data
        if (result != Activity.RESULT_OK || uri == null) { complete(operation, "cancelled"); return true }
        try { controller.check(operation.ticket) } catch (_: Exception) { complete(operation, "cancelled"); return true }
        if (uri.scheme != "content" || uri.authority.isNullOrEmpty()) { complete(operation, "unconfirmed"); return true }
        HermesMediaExports.io.execute {
            val status = controller.save(operation.ticket, destination(uri))
            main.post { complete(operation, status) }
        }
        return true
    }

    private fun destination(uri: Uri) = object : HermesMediaExportController.Destination {
        override fun output(): OutputStream? {
            val descriptor = appContext.contentResolver.openFileDescriptor(uri, "rwt") ?: return null
            return object : ParcelFileDescriptor.AutoCloseOutputStream(descriptor) {
                override fun flush() {
                    super.flush()
                    try { Os.fsync(fd) } catch (error: ErrnoException) {
                        if (error.errno != OsConstants.EINVAL && error.errno != OsConstants.ESPIPE) throw error
                    }
                }
            }
        }
        override fun input(): InputStream? = appContext.contentResolver.openInputStream(uri)
    }

    private fun failed(operation: Pending, status: String = "unavailable") {
        controller.invalidate(operation.ticket.intent.owner, id = operation.ticket.intent.id)
        HermesMediaExports.io.execute {
            try { controller.cleanup() } catch (_: Exception) { /* Purge/next admission observes cleanup debt. */ }
            main.post { complete(operation, status) }
        }
    }

    private fun complete(operation: Pending, status: String) {
        if (operation.replied) return
        operation.replied = true
        // Every terminal outcome lands here, so none can leave a busy slot.
        requests.finish(operation)?.let(::finishPicker)
        val intent = operation.ticket.intent
        val actual = if ((closed || !operation.ticket.admitted) && (status == "saved" || status == "shared" || status == "viewed")) "unconfirmed" else status
        operation.reply.success(mapOf("session" to session, "epoch" to intent.owner.epoch, "namespace" to intent.owner.namespace,
            "id" to intent.id, "route" to intent.route, "asset" to intent.asset, "generation" to intent.generation, "status" to actual, "settled" to true))
    }

    private fun work(result: MethodChannel.Result, cleanup: Boolean = false, action: () -> Any) {
        HermesMediaExports.io.execute {
            try {
                initialized.await()
                if (closed || !cleanup && !sessionStart.ensure()) throw IllegalStateException()
                val value = action()
                main.post { result.success(value) }
            } catch (error: Exception) {
                val code = (error as? HermesMediaExportController.Rejected)?.code ?: "unavailable"
                main.post { result.error(code, null, null) }
            }
        }
    }

    private fun owner(args: Map<*, *>): HermesMediaExportController.Owner {
        require(string(args,"session") == session)
        return HermesMediaExportController.Owner(session, number(args,"epoch"), string(args,"namespace"))
    }
    companion object {
        internal fun string(args: Map<*, *>, key: String) = args[key] as? String ?: throw IllegalArgumentException()
        /** One exact mode word; nothing coerces, so two modes cannot arrive at once. */
        internal fun mode(args: Map<*, *>) = when (string(args, "mode")) {
            "save" -> HermesMediaExportController.Mode.SAVE
            "share" -> HermesMediaExportController.Mode.SHARE
            "view" -> HermesMediaExportController.Mode.VIEW
            else -> throw IllegalArgumentException()
        }
        internal fun number(args: Map<*, *>, key: String): Long = when (val n = args[key]) {
            is Int -> n.toLong(); is Long -> n; else -> throw IllegalArgumentException()
        }.also { require(it > 0) }
    }
}
