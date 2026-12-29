// SPDX-License-Identifier: MIT
package com.marko.unboundchat.downloads

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.webkit.MimeTypeMap
import android.widget.Toast
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/** Process-engine lifetime, matching the existing retained export channel. */
internal class DownloadTreeChannel(
    context: Context,
    messenger: BinaryMessenger,
    private val onWorkChanged: (Boolean) -> Unit,
) : MethodChannel.MethodCallHandler {
    private val app = context.applicationContext
    private val resolver = app.contentResolver
    private val channel = MethodChannel(messenger, "com.marko.unboundchat/download_tree")
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()
    private var host: Activity? = null
    private var pending: MethodChannel.Result? = null
    private var requestCode = 0
    private var workCount = 0
    private var closed = false
    private val grant = DownloadTreeGrant(object : DownloadTreeGrant.Store {
        override fun retain(tree: String) = resolver.takePersistableUriPermission(Uri.parse(tree), GRANTS)
        override fun containsReadWrite(tree: String): Boolean = grantStoreContains(tree)
    })
    private val writer = DownloadTreeWriter(object : DownloadTreeWriter.Documents {
        override fun hasPersistedPermission(tree: String): Boolean =
            grantStoreContains(tree)

        override fun requireWritableDirectory(tree: String) {
            val uri = treeDocument(tree)
            resolver.query(uri, arrayOf(DocumentsContract.Document.COLUMN_MIME_TYPE,
                DocumentsContract.Document.COLUMN_FLAGS), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst() &&
                    cursor.getString(0) == DocumentsContract.Document.MIME_TYPE_DIR &&
                    cursor.getInt(1) and DocumentsContract.Document.FLAG_DIR_SUPPORTS_CREATE != 0) return
            }
            throw IOException()
        }

        override fun create(tree: String, name: String): String {
            require(name.isNotBlank() && name != "." && name != ".." &&
                name.none { it == '/' || it == '\\' || it.code < 32 })
            val extension = name.substringAfterLast('.', "").lowercase(java.util.Locale.ROOT)
            val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
                ?: "application/octet-stream"
            // createDocument allocates a new child; never open a same-name file.
            return DocumentsContract.createDocument(resolver, treeDocument(tree), mime, name)
                ?.toString() ?: throw IOException()
        }

        override fun writeAndVerify(document: String, bytes: ByteArray) {
            val uri = Uri.parse(document)
            (resolver.openOutputStream(uri, "w") ?: throw IOException()).use {
                it.write(bytes)
                it.flush()
            }
            val digest = MessageDigest.getInstance("SHA-256")
            var count = 0L
            (resolver.openInputStream(uri) ?: throw IOException()).use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read == -1) break
                    count += read
                    if (count > bytes.size) throw IOException()
                    digest.update(buffer, 0, read)
                }
            }
            if (count != bytes.size.toLong() || !MessageDigest.isEqual(
                    digest.digest(), MessageDigest.getInstance("SHA-256").digest(bytes))) throw IOException()
        }
    })

    fun start() = channel.setMethodCallHandler(this)
    fun attach(activity: Activity) { host = activity }
    fun detach(activity: Activity) { if (host === activity) host = null }

    fun dispose() {
        closed = true
        pending?.error(PREFERENCE_FAILED, null, null)
        pending = null
        channel.setMethodCallHandler(null)
        io.shutdown()
        host = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (closed) { result.error(PREFERENCE_FAILED, null, null); return }
        try {
            when (call.method) {
                "choose" -> choose(result)
                "write" -> {
                    val args = call.arguments as? Map<*, *> ?: throw IllegalArgumentException()
                    require(args.keys == setOf("tree", "name", "bytes"))
                    val tree = args["tree"] as? String ?: throw IllegalArgumentException()
                    val name = args["name"] as? String ?: throw IllegalArgumentException()
                    val bytes = args["bytes"] as? ByteArray ?: throw IllegalArgumentException()
                    treeDocument(tree)
                    beginWork()
                    io.execute {
                        try {
                            val receipt = writer.write(tree, name, bytes)
                            main.post { result.success(receipt); endWork() }
                        } catch (error: DownloadTreeFailure) {
                            // Dart owns the typed event; no platform message/path escapes.
                            main.post { result.error(error.code, null, null); endWork() }
                        }
                    }
                }
                "notice" -> {
                    val message = call.argument<String>("message") ?: throw IllegalArgumentException()
                    Toast.makeText(app, message, Toast.LENGTH_LONG).show()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            // Every platform refusal reaches the Dart diagnostic owner.
            result.error(if (call.method == "write") DownloadTreeWriter.UNAVAILABLE else PREFERENCE_FAILED, null, null)
        }
    }

    private fun choose(result: MethodChannel.Result) {
        val activity = host
        if (activity == null || pending != null) {
            result.error(PREFERENCE_FAILED, null, null)
            return
        }
        requestCode = nextRequest.incrementAndGet()
        pending = result
        beginWork()
        try {
            activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
                GRANTS or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
            ), requestCode)
        } catch (error: Exception) {
            pending = null
            result.error(PREFERENCE_FAILED, null, null)
            endWork()
        }
    }

    fun onActivityResult(request: Int, resultCode: Int, data: Intent?): Boolean {
        if (request != requestCode || pending == null) return false
        val result = pending!!
        pending = null
        try {
            if (resultCode != Activity.RESULT_OK) {
                result.success(null)
            } else {
                val uri = data?.data ?: throw IllegalArgumentException()
                treeDocument(uri.toString())
                val flags = data.flags
                grant.retain(uri.toString(),
                    flags and Intent.FLAG_GRANT_READ_URI_PERMISSION != 0,
                    flags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION != 0)
                result.success(uri.toString())
            }
        } catch (error: Exception) {
            result.error(PREFERENCE_FAILED, null, null)
        } finally {
            endWork()
        }
        return true
    }

    private fun grantStoreContains(tree: String): Boolean = resolver.persistedUriPermissions.any {
        it.uri.toString() == tree && it.isReadPermission && it.isWritePermission
    }

    private fun beginWork() { workCount++; onWorkChanged(true) }
    private fun endWork() { workCount--; if (!closed) onWorkChanged(workCount > 0) }

    private fun treeDocument(tree: String): Uri {
        val uri = Uri.parse(tree)
        require(uri.scheme == "content" && DocumentsContract.isTreeUri(uri))
        return DocumentsContract.buildDocumentUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))
    }

    companion object {
        private const val GRANTS = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        private const val PREFERENCE_FAILED = "download_preference_failed"
        private val nextRequest = AtomicInteger(0x6000)
    }
}
