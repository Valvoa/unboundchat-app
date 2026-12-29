// SPDX-License-Identifier: MIT
package com.marko.unboundchat.hermes

import org.junit.Assert.*
import org.junit.Test
import java.io.*
import java.nio.file.Files
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.Executors

class HermesMediaExportControllerTest {
    private class Fixture : AutoCloseable {
        val root = Files.createTempDirectory("hermes-export").toFile()
        val source = File(root,"source").apply { mkdir() }
        val cache = File(root,"cache")
        var time = 100L
        var rejectDelete = false
        val controller = HermesMediaExportController(cache,source,{time},{ !rejectDelete && it.delete() })
        val owner = HermesMediaExportController.Owner(UUID.randomUUID().toString(),1,"a".repeat(64))
        val bytes = ByteArray(150000) { (it % 251).toByte() }
        init { controller.startSession(owner.session); controller.bind(owner) }
        fun intent(mode: HermesMediaExportController.Mode = HermesMediaExportController.Mode.SHARE): HermesMediaExportController.Intent {
            val folder = File(source,"hermes_media/accounts/${owner.namespace}.temporary").apply { mkdirs() }
            val file = File(folder,"${UUID.randomUUID()}.bin").apply { writeBytes(bytes) }
            return HermesMediaExportController.Intent(UUID.randomUUID().toString(),owner,UUID.randomUUID().toString(),UUID.randomUUID().toString(),1,file.path,bytes.size.toLong(),MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) },"Synthetic.wav","audio/wav",mode)
        }
        override fun close() { root.deleteRecursively() }
    }
    private fun rejected(action: () -> Unit) {
        try { action(); fail("Expected denied access") } catch (_: HermesMediaExportController.Rejected) { }
    }
    @Test fun saveReopensIndependentOutputAndRejectsBadReadback() = Fixture().use { f ->
        for (mode in listOf("valid","null","short","extra","corrupt","denied","close-error")) {
            val ticket = f.controller.begin(f.intent(HermesMediaExportController.Mode.SAVE)); val out = ByteArrayOutputStream(); var closed = false
            val destination = object : HermesMediaExportController.Destination {
                override fun output(): OutputStream? = if (mode == "null") null else object : FilterOutputStream(out) {
                    override fun close() { closed = true; if (mode == "close-error") throw IOException() }
                }
                override fun input(): InputStream? {
                    assertTrue(closed)
                    return when(mode) {
                        "denied" -> null
                        "short" -> ByteArrayInputStream(out.toByteArray().dropLast(1).toByteArray())
                        "extra" -> ByteArrayInputStream(out.toByteArray() + 1.toByte())
                        "corrupt" -> ByteArrayInputStream(ByteArray(f.bytes.size))
                        else -> ByteArrayInputStream(out.toByteArray())
                    }
                }
            }
            assertEquals(mode,if(mode == "valid") "saved" else "unconfirmed",f.controller.save(ticket,destination))
        }
    }
    @Test fun cancellationBeforeOutputIsCleanButDuringWriteIsUnconfirmedAndJoined() = Fixture().use { f ->
        val first = f.controller.begin(f.intent(HermesMediaExportController.Mode.SAVE)); f.controller.invalidate(f.owner,id=first.intent.id)
        var opened = false
        val destination = object : HermesMediaExportController.Destination {
            override fun output(): OutputStream { opened=true; throw IOException() }
            override fun input(): InputStream? = null
        }
        assertEquals("cancelled",f.controller.save(first,destination)); assertFalse(opened)
        val second = f.controller.begin(f.intent(HermesMediaExportController.Mode.SAVE)); val entered=CountDownLatch(1); val release=CountDownLatch(1)
        val executor=Executors.newFixedThreadPool(2)
        try {
            val save=executor.submit<String> { f.controller.save(second,object : HermesMediaExportController.Destination {
                override fun output() = object : OutputStream() {
                    override fun write(b:Int) {}
                    override fun write(b:ByteArray,off:Int,len:Int) { entered.countDown(); assertTrue(release.await(5,TimeUnit.SECONDS)) }
                }
                override fun input():InputStream? = null
            }) }
            assertTrue(entered.await(5,TimeUnit.SECONDS)); f.controller.invalidate(f.owner,id=second.intent.id)
            val cleaning=executor.submit { f.controller.cleanup() }; assertFalse(cleaning.isDone)
            release.countDown(); assertEquals("unconfirmed",save.get(5,TimeUnit.SECONDS)); cleaning.get(5,TimeUnit.SECONDS)
        } finally { release.countDown(); executor.shutdownNow() }
        Unit
    }
    @Test fun independentSeekableCopiesExpireWithOpenDescriptors() = Fixture().use { f ->
        val first=f.controller.begin(f.intent()); f.controller.prepareProxy(first)
        val second=f.controller.begin(f.intent()); f.controller.prepareProxy(second)
        rejected { f.controller.begin(f.intent()) }; repeat(4) { f.controller.open(first.token) }; rejected { f.controller.open(first.token) }
        val buffer=ByteArray(20); assertEquals(20,f.controller.read(first,100L,20,buffer)); assertArrayEquals(f.bytes.copyOfRange(100,120),buffer)
        f.controller.invalidate(f.owner,id=first.intent.id); f.controller.cleanup(); rejected { f.controller.read(first,0,20,buffer) }
        assertEquals(1,f.cache.listFiles()!!.size); assertEquals(f.bytes.size.toLong(),f.controller.metadata(second.token).size)
        f.time+=HermesMediaExportController.LIFETIME_MS; rejected { f.controller.read(second,0,20,buffer) }
        f.controller.expire(); assertEquals(0,f.cache.listFiles()!!.size); repeat(5) { f.controller.release(first) }
    }
    @Test fun cleanupDebtSurvivesExpiryAndRetryNeverRevivesOldEpoch() = Fixture().use { f ->
        val ticket=f.controller.begin(f.intent()); f.controller.prepareProxy(ticket)
        f.rejectDelete=true; f.controller.invalidateAll(); rejected { f.controller.cleanup() }
        rejected { f.controller.bind(f.owner.copy(epoch=2)) }
        f.rejectDelete=false; f.controller.cleanup(); rejected { f.controller.bind(f.owner) }
        f.controller.bind(f.owner.copy(epoch=2)); rejected { f.controller.metadata(ticket.token) }
    }
    @Test fun coldStartOnlySweepsPrivateCacheAndOldTokensNeverWork() = Fixture().use { f ->
        val ticket=f.controller.begin(f.intent()); f.controller.prepareProxy(ticket)
        val sibling=File(f.root,"share_plus").apply { mkdir() }; File(sibling,"preserve").writeText("synthetic")
        f.controller.invalidateAll(); f.controller.cleanup()
        File(f.cache,"orphan").apply { mkdir(); File(this,"payload").writeBytes(f.bytes) }
        val restarted=HermesMediaExportController(f.cache,f.source,{f.time}); restarted.initialize()
        assertEquals(0,f.cache.listFiles()!!.size); rejected { restarted.metadata(ticket.token) }; assertTrue(File(sibling,"preserve").exists())
    }
    @Test fun identityConflictsAndArbitraryPathsAndSymlinksAreDenied() = Fixture().use { f ->
        val intent=f.intent(); val ticket=f.controller.begin(intent); assertSame(ticket,f.controller.begin(intent))
        rejected { f.controller.begin(intent.copy(hash="b".repeat(64))) }; rejected { f.controller.begin(intent.copy(owner=f.owner.copy(epoch=2))) }
        val bad=f.controller.begin(f.intent().copy(source=File(f.root,"not-owned").path)); rejected { f.controller.prepareProxy(bad) }
        val other=File(f.root,"other").apply { writeBytes(f.bytes) }; val linked=f.intent(); File(linked.source).delete()
        Files.createSymbolicLink(File(linked.source).toPath(),other.toPath()); rejected { f.controller.prepareProxy(f.controller.begin(linked)) }
    }
    @Test fun coldCleanupDebtBlocksPurgeUntilExplicitRetry() = Fixture().use { f ->
        val ticket=f.controller.begin(f.intent()); f.controller.prepareProxy(ticket)
        f.controller.invalidatePartition(f.owner.namespace)
        f.rejectDelete=true; rejected { f.controller.cleanup() }
        val cold=HermesMediaExportController(f.cache,f.source,{f.time},{!f.rejectDelete && it.delete()})
        rejected { cold.initialize() }
        cold.invalidatePartition(f.owner.namespace); rejected { cold.cleanup() }
        f.rejectDelete=false; cold.cleanup(); assertEquals(0,f.cache.listFiles()!!.size)
        rejected { cold.metadata(ticket.token) }
    }
    @Test fun viewLeasesAreServedAndStillRetiredByTheBoundedDeadline() = Fixture().use { f ->
        val ticket=f.controller.begin(f.intent(HermesMediaExportController.Mode.VIEW)); f.controller.prepareProxy(ticket)
        assertEquals(f.bytes.size.toLong(),f.controller.metadata(ticket.token).size)
        assertEquals("Synthetic.wav",f.controller.metadata(ticket.token).name)
        val buffer=ByteArray(20); f.controller.open(ticket.token)
        assertEquals(20,f.controller.read(ticket,100L,20,buffer)); assertArrayEquals(f.bytes.copyOfRange(100,120),buffer)
        // A viewer keeps the lease past its chooser, but never past LIFETIME_MS.
        f.time+=HermesMediaExportController.LIFETIME_MS
        rejected { f.controller.read(ticket,0,20,buffer) }
        f.controller.expire(); assertEquals(0,f.cache.listFiles()!!.size)
    }
    @Test fun aSaveTicketIsNeverServedOverTheProxy() = Fixture().use { f ->
        val ticket=f.controller.begin(f.intent(HermesMediaExportController.Mode.SAVE))
        rejected { f.controller.prepareProxy(ticket) }
        rejected { f.controller.metadata(ticket.token) }
        rejected { f.controller.open(ticket.token) }
    }
    @Test fun oldEngineCannotCloseNewSessionAdmission() = Fixture().use { f ->
        val next=f.owner.copy(session=UUID.randomUUID().toString())
        f.controller.startSession(next.session); f.controller.bind(next)
        f.controller.invalidateSession(f.owner.session)
        val ticket=f.controller.begin(f.intent().copy(owner=next))
        f.controller.prepareProxy(ticket)
        assertEquals(f.bytes.size.toLong(),f.controller.metadata(ticket.token).size)
        rejected { f.controller.begin(f.intent()) }
    }

}
