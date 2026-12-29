// SPDX-License-Identifier: MIT
package com.marko.unboundchat.downloads

/** Only a pre-publication loss of authority permits the Dart default fallback. */
internal class DownloadTreeFailure(val code: String) : Exception(code)

internal class DownloadTreeWriter(private val documents: Documents) {
    interface Documents {
        fun hasPersistedPermission(tree: String): Boolean
        fun requireWritableDirectory(tree: String)
        fun create(tree: String, name: String): String
        fun writeAndVerify(document: String, bytes: ByteArray)
    }

    fun write(tree: String, name: String, bytes: ByteArray): String {
        try {
            if (!documents.hasPersistedPermission(tree)) throw DownloadTreeFailure(REVOKED)
            documents.requireWritableDirectory(tree)
        } catch (error: SecurityException) {
            throw DownloadTreeFailure(REVOKED)
        } catch (error: DownloadTreeFailure) {
            throw error
        } catch (error: Exception) {
            throw DownloadTreeFailure(UNAVAILABLE)
        }
        // Once create starts, even a SecurityException may leave a document.
        // The reporting boundary must not redirect/retry an unknown mutation.
        try {
            val document = documents.create(tree, name)
            documents.writeAndVerify(document, bytes)
            return document
        } catch (error: Exception) {
            throw DownloadTreeFailure(UNKNOWN)
        }
    }

    companion object {
        const val REVOKED = "download_tree_permission_revoked"
        const val UNAVAILABLE = "download_location_unavailable"
        const val UNKNOWN = "file_save_destination_outcome_unknown"
    }
}

/** A returned URI becomes a remembered choice only after durable grant readback. */
internal class DownloadTreeGrant(private val store: Store) {
    interface Store {
        fun retain(tree: String)
        fun containsReadWrite(tree: String): Boolean
    }

    fun retain(tree: String, read: Boolean, write: Boolean) {
        require(read && write)
        store.retain(tree)
        check(store.containsReadWrite(tree))
    }
}
