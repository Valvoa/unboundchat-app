// SPDX-License-Identifier: MIT
package com.marko.unboundchat.downloads

import org.junit.Assert.*
import org.junit.Test
import java.io.IOException

class DownloadTreeWriterTest {
    private class Documents : DownloadTreeWriter.Documents {
        var permitted = true
        var preflightError: Exception? = null
        var createError: Exception? = null
        var writeError: Exception? = null
        var checks = 0
        val names = mutableListOf<String>()
        val writes = mutableListOf<ByteArray>()
        override fun hasPersistedPermission(tree: String): Boolean { checks++; return permitted }
        override fun requireWritableDirectory(tree: String) { preflightError?.let { throw it } }
        override fun create(tree: String, name: String): String {
            createError?.let { throw it }
            names.add(name)
            return "content://provider/document/${names.size}"
        }
        override fun writeAndVerify(document: String, bytes: ByteArray) {
            writeError?.let { throw it }
            writes.add(bytes)
        }
    }

    private fun failure(expected: String, action: () -> Unit) {
        try { action(); fail("Expected coded refusal") }
        catch (error: DownloadTreeFailure) { assertEquals(expected, error.code) }
    }

    @Test fun createsFreshDocumentsAndKeepsEmptyFiles() {
        val documents = Documents()
        val writer = DownloadTreeWriter(documents)
        assertNotEquals(writer.write("tree", "report.txt", byteArrayOf(1)),
            writer.write("tree", "report.txt", byteArrayOf()))
        assertEquals(listOf("report.txt", "report.txt"), documents.names)
        assertArrayEquals(byteArrayOf(), documents.writes.last())
        assertEquals(2, documents.checks)
    }

    @Test fun revocationAfterAnEarlierSuccessIsRecheckedBeforeCreation() {
        val documents = Documents()
        val writer = DownloadTreeWriter(documents)
        writer.write("tree", "report.txt", byteArrayOf())
        documents.permitted = false
        failure(DownloadTreeWriter.REVOKED) { writer.write("tree", "second.txt", byteArrayOf()) }
        assertEquals(1, documents.names.size)
        assertEquals(2, documents.checks)
    }

    @Test fun securityRefusalDuringPreflightAllowsDefaultFallback() {
        val documents = Documents().apply { preflightError = SecurityException("private-sentinel") }
        failure(DownloadTreeWriter.REVOKED) { DownloadTreeWriter(documents).write("tree", "name", byteArrayOf()) }
        assertTrue(documents.names.isEmpty())
    }

    @Test fun unavailableProviderDoesNotPretendTheGrantWasRevoked() {
        val documents = Documents().apply { preflightError = IOException("private-sentinel") }
        failure(DownloadTreeWriter.UNAVAILABLE) { DownloadTreeWriter(documents).write("tree", "name", byteArrayOf()) }
        assertTrue(documents.names.isEmpty())
    }

    @Test fun createAndWriteErrorsRemainUnknownEvenForSecurityExceptions() {
        for (duringCreate in listOf(true, false)) {
            val documents = Documents().apply {
                if (duringCreate) createError = SecurityException("private-sentinel")
                else writeError = IOException("private-sentinel")
            }
            failure(DownloadTreeWriter.UNKNOWN) { DownloadTreeWriter(documents).write("tree", "name", byteArrayOf()) }
        }
    }
    @Test fun choiceIsAcknowledgedOnlyAfterRetainingAndReadingBackBothGrants() {
        var retained: String? = null
        var granted = true
        val grant = DownloadTreeGrant(object : DownloadTreeGrant.Store {
            override fun retain(tree: String) { retained = tree }
            override fun containsReadWrite(tree: String): Boolean = retained == tree && granted
        })
        grant.retain("opaque-tree", true, true)
        assertEquals("opaque-tree", retained)
        granted = false
        try { grant.retain("other-tree", true, true); fail() }
        catch (error: IllegalStateException) { assertFalse(granted) }
        retained = null
        try { grant.retain("partial-tree", true, false); fail() }
        catch (error: IllegalArgumentException) { assertNull(retained) }
    }

}
