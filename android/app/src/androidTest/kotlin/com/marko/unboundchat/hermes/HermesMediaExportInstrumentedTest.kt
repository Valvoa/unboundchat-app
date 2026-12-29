// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.provider.OpenableColumns
import android.test.InstrumentationTestCase
import java.io.File
import java.io.FileInputStream
import java.io.FileNotFoundException
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.UUID

/** Real Android ContentResolver + seekable proxy reads; synthetic files only. */
class HermesMediaExportInstrumentedTest : InstrumentationTestCase() {
    fun testProviderSeekExpiryAndExactSafReadback() {
        val app = instrumentation.targetContext
        val test = instrumentation.context
        val namespace = "e".repeat(64)
        val sourceRoot = File(app.applicationInfo.dataDir,"app_flutter").canonicalFile
        val sourceFolder = File(sourceRoot,"hermes_media/accounts/$namespace.temporary")
        assertFalse("Synthetic source namespace already exists",sourceFolder.exists())
        assertTrue(sourceFolder.mkdirs())
        val bytes=ByteArray(150000) { (it%251).toByte() }
        val source=File(sourceFolder,"${UUID.randomUUID()}.bin").apply { writeBytes(bytes) }
        var time=SystemClock.elapsedRealtime()
        var admittedReads=0
        val controller=HermesMediaExportController(File(app.cacheDir.canonicalFile,"hermes_media_exports"),sourceRoot,{time},
            beforeRead={ admittedReads++ })
        val previous=HermesMediaExports.installForTest(controller)
        val session=UUID.randomUUID().toString()
        val owner=HermesMediaExportController.Owner(session,1,namespace)
        val documents="${test.packageName}.hermes.test.documents"
        val documentProvider=HermesExportTestDocuments()
        documentProvider.attachInfo(app,android.content.pm.ProviderInfo().apply { authority=documents })
        val documentResolver=android.test.mock.MockContentResolver().apply { addProvider(documents,documentProvider) }
        val hash=MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        fun intent(mode:HermesMediaExportController.Mode)=HermesMediaExportController.Intent(UUID.randomUUID().toString(),owner,UUID.randomUUID().toString(),UUID.randomUUID().toString(),1,source.path,bytes.size.toLong(),hash,"Synthetic.bin","application/octet-stream",mode)
        try {
            controller.startSession(session); controller.bind(owner)
            for(mode in listOf("valid","short","extra","corrupt","denied","null")) {
                val uri=Uri.parse("content://$documents/$mode/${UUID.randomUUID()}")
                val ticket=controller.begin(intent(HermesMediaExportController.Mode.SAVE))
                val status=controller.save(ticket,object:HermesMediaExportController.Destination {
                    override fun output():OutputStream?=documentResolver.openOutputStream(uri,"wt")
                    override fun input():InputStream?=documentResolver.openInputStream(uri)
                })
                assertEquals(mode,if(mode=="valid") "saved" else "unconfirmed",status)
                if(mode=="valid") assertEquals(hash,documentResolver.openInputStream(uri)!!.use { input -> MessageDigest.getInstance("SHA-256").digest(input.readBytes()).joinToString("") { "%02x".format(it) } })
                documentResolver.delete(uri,null,null)
            }
            val ticket=controller.begin(intent(HermesMediaExportController.Mode.SHARE)); controller.prepareProxy(ticket)
            val uri=Uri.parse("content://${app.packageName}.hermes.media.export/${ticket.token}")
            assertEquals("application/octet-stream",app.contentResolver.getType(uri))
            app.contentResolver.query(uri,arrayOf(OpenableColumns.DISPLAY_NAME,OpenableColumns.SIZE),null,null,null)!!.use {
                assertTrue(it.moveToFirst()); assertEquals("Synthetic.bin",it.getString(0)); assertEquals(bytes.size.toLong(),it.getLong(1))
            }
            val descriptors=(1..4).map { app.contentResolver.openFileDescriptor(uri,"r")!! }
            try {
                denied { app.contentResolver.openFileDescriptor(uri,"r")?.close() }
                denied { app.contentResolver.openFileDescriptor(uri,"rw")?.close() }
                denied { app.contentResolver.query(uri,arrayOf("_data"),null,null,null)?.close() }
                denied { app.contentResolver.openFileDescriptor(uri.buildUpon().appendQueryParameter("path",source.path).build(),"r")?.close() }
                val input=ParcelFileDescriptor.AutoCloseInputStream(descriptors.first())
                input.channel.position(100L)
                val got=ByteArray(20); assertEquals(20,input.read(got)); assertTrue(bytes.copyOfRange(100,120).contentEquals(got))
                time+=HermesMediaExportController.LIFETIME_MS
                controller.expire()
                assertEquals(0,File(app.cacheDir,"hermes_media_exports").listFiles()!!.size)
                // The contract cannot recall bytes already returned to Android.
                // A cached reread may succeed, but must admit no new backing read.
                val readsBeforeExpiry=admittedReads
                assertTrue(readsBeforeExpiry>0)
                val cachedRead=try { input.channel.position(100); input.read(got) } catch(_:Exception) { -1 }
                if(cachedRead!=-1) {
                    assertEquals(20,cachedRead)
                    assertTrue(bytes.copyOfRange(100,120).contentEquals(got))
                }
                assertEquals(readsBeforeExpiry,admittedReads)
                instrumentation.sendStatus(2,Bundle().apply {
                    putString("stream","\nExpired proxy: cached reread="+(cachedRead==20)+", new admitted backing reads=0, owned files=0\n")
                })
                denied { input.channel.position(140000); input.read(got) }
                // Expired metadata is unavailable, including its MIME type.
                assertNull(app.contentResolver.getType(uri))
            } finally { descriptors.forEach { it.close() } }
            controller.invalidateAll(); controller.cleanup()
            val restarted=HermesMediaExportController(File(app.cacheDir.canonicalFile,"hermes_media_exports"),sourceRoot,{time})
            HermesMediaExports.installForTest(restarted); restarted.initialize()
            denied { app.contentResolver.openFileDescriptor(uri,"r")?.close() }
        } finally {
            controller.invalidateAll(); controller.cleanup()
            HermesMediaExports.installForTest(previous)
            source.delete(); sourceFolder.delete()
        }
    }
    fun testActualCallbackMustSettleBeforeUnlinkAndFailureRemainsDebt() {
        val app=instrumentation.targetContext
        val namespace="d".repeat(64)
        val sourceRoot=File(app.applicationInfo.dataDir,"app_flutter").canonicalFile
        val sourceFolder=File(sourceRoot,"hermes_media/accounts/$namespace.temporary")
        assertFalse(sourceFolder.exists()); assertTrue(sourceFolder.mkdirs())
        val bytes=ByteArray(150000) { (it%251).toByte() }
        val source=File(sourceFolder,"${UUID.randomUUID()}.bin").apply { writeBytes(bytes) }
        val entered=java.util.concurrent.CountDownLatch(1)
        val release=java.util.concurrent.CountDownLatch(1)
        var blockRead=true
        var failDelete=false
        val root=File(app.cacheDir.canonicalFile,"hermes_media_exports")
        val controller=HermesMediaExportController(root,sourceRoot,SystemClock::elapsedRealtime,
            unlink={ !failDelete && it.delete() }, beforeRead={
                if(blockRead) { entered.countDown(); check(release.await(10,java.util.concurrent.TimeUnit.SECONDS)) }
            })
        val previous=HermesMediaExports.installForTest(controller)
        val owner=HermesMediaExportController.Owner(UUID.randomUUID().toString(),1,namespace)
        val executor=java.util.concurrent.Executors.newFixedThreadPool(2)
        var descriptor:ParcelFileDescriptor?=null
        try {
            controller.startSession(owner.session); controller.bind(owner)
            val hash=MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
            val ticket=controller.begin(HermesMediaExportController.Intent(UUID.randomUUID().toString(),owner,UUID.randomUUID().toString(),UUID.randomUUID().toString(),1,source.path,bytes.size.toLong(),hash,"Synthetic.bin","application/octet-stream",HermesMediaExportController.Mode.SHARE))
            controller.prepareProxy(ticket)
            val uri=Uri.parse("content://${app.packageName}.hermes.media.export/${ticket.token}")
            descriptor=app.contentResolver.openFileDescriptor(uri,"r")!!
            val input=ParcelFileDescriptor.AutoCloseInputStream(descriptor)
            val reading=executor.submit<Boolean> { try { input.read(ByteArray(20)); false } catch(_:Exception) { true } }
            assertTrue(entered.await(10,java.util.concurrent.TimeUnit.SECONDS))
            controller.invalidate(owner)
            failDelete=true
            val cleaning=executor.submit<Boolean> { try { controller.cleanup(); false } catch(_:Exception) { true } }
            assertFalse(cleaning.isDone); assertTrue(File(root,"${ticket.intent.id}/payload").exists())
            release.countDown()
            assertTrue(reading.get(10,java.util.concurrent.TimeUnit.SECONDS))
            assertTrue(cleaning.get(10,java.util.concurrent.TimeUnit.SECONDS))
            assertTrue(File(root,"${ticket.intent.id}/payload").exists())
            denied { controller.bind(owner.copy(epoch=2)) }
            failDelete=false; controller.cleanup(); assertEquals(0,root.listFiles()!!.size)
            controller.bind(owner.copy(epoch=2)); blockRead=false
            denied { input.channel.position(140000); input.read(ByteArray(20)) }
            denied { app.contentResolver.openFileDescriptor(uri,"r")?.close() }
        } finally {
            release.countDown(); failDelete=false
            controller.invalidateAll(); controller.cleanup(); descriptor?.close(); executor.shutdownNow()
            HermesMediaExports.installForTest(previous); source.delete(); sourceFolder.delete()
        }
    }

    private fun denied(action:()->Unit) { var denied=false; try { action() } catch(_:Exception) { denied=true }; assertTrue("Access should fail",denied) }
}

/** Synthetic SAF-like provider; shipping app never declares this component. */
// Instrumentation-local Android document provider. MockContentResolver only
// registers its authority; Android streams/descriptors and actual file I/O run.
// External system SAF/chooser acceptance remains in the final phone matrix.
class HermesExportTestDocuments : ContentProvider() {
    override fun onCreate() = true
    override fun getType(uri:Uri):String? = "application/octet-stream"
    private fun file(uri:Uri?):File {
        val value=uri ?: throw FileNotFoundException()
        val token=value.lastPathSegment ?: throw FileNotFoundException()
        if(value.pathSegments.size!=2 || !java.util.regex.Pattern.matches("[0-9a-f-]{36}",token)) throw FileNotFoundException()
        val app=context ?: throw FileNotFoundException()
        return File(app.cacheDir,java.lang.StringBuilder("hermes-destination-").append(token).toString())
    }
    override fun openFile(uri:Uri,mode:String):ParcelFileDescriptor? {
        val file=file(uri)
        val value=uri ?: throw FileNotFoundException()
        val behavior=value.pathSegments.get(0)
        if(mode!=null && mode.indexOf('w')>=0) {
            if("null".equals(behavior)) return null
            return ParcelFileDescriptor.open(file,ParcelFileDescriptor.MODE_CREATE or ParcelFileDescriptor.MODE_TRUNCATE or ParcelFileDescriptor.MODE_WRITE_ONLY)
        }
        if("denied".equals(behavior)) throw FileNotFoundException()
        if("short".equals(behavior)) {
            val random=java.io.RandomAccessFile(file,"rw")
            try { random.setLength(random.length()-1) } finally { random.close() }
        }
        if("extra".equals(behavior)) {
            val output=java.io.FileOutputStream(file,true)
            try { output.write(1) } finally { output.close() }
        }
        if("corrupt".equals(behavior)) {
            val size=file.length().toInt()
            val output=java.io.FileOutputStream(file)
            try { output.write(ByteArray(size)) } finally { output.close() }
        }
        return ParcelFileDescriptor.open(file,ParcelFileDescriptor.MODE_READ_ONLY)
    }
    override fun query(uri:Uri,projection:Array<out String>?,selection:String?,selectionArgs:Array<out String>?,sortOrder:String?):Cursor? = null
    override fun insert(uri:Uri,values:ContentValues?):Uri? = throw UnsupportedOperationException()
    override fun update(uri:Uri,values:ContentValues?,selection:String?,selectionArgs:Array<out String>?):Int = throw UnsupportedOperationException()
    override fun delete(uri:Uri,selection:String?,selectionArgs:Array<out String>?):Int { file(uri).delete(); return 1 }
}
