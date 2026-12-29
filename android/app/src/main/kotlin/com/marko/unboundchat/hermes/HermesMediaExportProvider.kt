// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.ParcelFileDescriptor
import android.os.ProxyFileDescriptorCallback
import android.os.SystemClock
import android.os.storage.StorageManager
import android.provider.OpenableColumns
import android.system.ErrnoException
import android.system.OsConstants
import java.io.File
import java.io.FileNotFoundException
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/** One process owner, also used when Android starts only the private provider. */
internal object HermesMediaExports {
    private var instance: HermesMediaExportController? = null
    val io = Executors.newFixedThreadPool(3)
    private val callbacks = HandlerThread("hermes-export-read").apply { start() }
    val callbackHandler = Handler(callbacks.looper)
    @Synchronized internal fun installForTest(value: HermesMediaExportController?): HermesMediaExportController? = instance.also { instance = value }
    @Synchronized fun controller(context: Context): HermesMediaExportController = instance ?: HermesMediaExportController(
        File(context.cacheDir.canonicalFile, "hermes_media_exports"),
        File(context.applicationInfo.dataDir, "app_flutter").canonicalFile,
        SystemClock::elapsedRealtime,
        revokeGrant = { token -> context.revokeUriPermission(Uri.parse("content://${context.packageName}.hermes.media.export/$token"), android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION) },
    ).also { instance = it }
}

/** URI access is read-only, token-exact and checked again for every callback. */
class HermesMediaExportProvider : ContentProvider() {
    override fun onCreate(): Boolean {
        val app = context ?: return false
        // Synchronous fail-closed cold start. No old token is ever restored.
        return try { HermesMediaExports.controller(app).initialize(); true } catch (_: Exception) { false }
    }

    private fun token(uri: Uri): String {
        val app = context ?: throw FileNotFoundException("unavailable")
        if (uri.scheme != "content" || uri.authority != "${app.packageName}.hermes.media.export" ||
            uri.query != null || uri.fragment != null || uri.pathSegments.size != 1 ||
            uri.encodedPath != "/${uri.lastPathSegment}") throw FileNotFoundException("unavailable")
        return uri.lastPathSegment ?: throw FileNotFoundException("unavailable")
    }

    // A normal unavailable result avoids ContentResolver logging the capability
    // URI when it catches a provider exception from getType.
    override fun getType(uri: Uri): String? = try {
        controller().metadata(token(uri)).mime
    } catch (_: Exception) { null }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor = guarded {
        if (selection != null || selectionArgs != null || sortOrder != null) throw FileNotFoundException("unavailable")
        // Like androidx FileProvider: answer the openable columns that were
        // asked for and drop any other requested column. Share targets often
        // add mime_type or _data; refusing the whole query made them fail to
        // take the file.
        val fields = (projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE))
            .filter { it == OpenableColumns.DISPLAY_NAME || it == OpenableColumns.SIZE }
            .distinct()
            .toTypedArray()
        val intent = controller().metadata(token(uri))
        MatrixCursor(fields).apply { addRow(fields.map { if (it == OpenableColumns.DISPLAY_NAME) intent.name else intent.size }) }
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor = guarded {
        if (mode != "r" || Build.VERSION.SDK_INT < 26) throw FileNotFoundException("unavailable")
        val controller = controller()
        val ticket = controller.open(token(uri))
        val released = AtomicBoolean(false)
        val callback = object : ProxyFileDescriptorCallback() {
            override fun onGetSize(): Long = proxy { controller.size(ticket) }
            override fun onRead(offset: Long, size: Int, data: ByteArray): Int = proxy { controller.read(ticket, offset, size, data) }
            override fun onRelease() {
                if (released.compareAndSet(false, true)) controller.release(ticket)
            }
        }
        try {
            context!!.getSystemService(StorageManager::class.java).openProxyFileDescriptor(
                ParcelFileDescriptor.MODE_READ_ONLY, callback, HermesMediaExports.callbackHandler,
            )
        } catch (error: Exception) {
            if (released.compareAndSet(false, true)) controller.release(ticket)
            throw error
        }
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri = throw UnsupportedOperationException("read_only")
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = throw UnsupportedOperationException("read_only")
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = throw UnsupportedOperationException("read_only")

    private fun controller() = HermesMediaExports.controller(context ?: throw FileNotFoundException("unavailable"))
    private inline fun <T> guarded(action: () -> T): T = try { action() } catch (_: Exception) { throw FileNotFoundException("unavailable") }
    private inline fun <T> proxy(action: () -> T): T = try { action() } catch (_: Exception) { throw ErrnoException("hermes_export", OsConstants.EIO) }
}
