package io.github.ccch1mneyyy.dsh_app.files

import java.io.File
import java.io.FilterOutputStream
import java.io.IOException
import java.nio.file.Files
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit.SECONDS
import org.junit.Assert.*
import org.junit.Test

class DocumentWriterTest {
    @Test fun laterSelectionReplacesTheWholeDocumentAndEachReplyFollowsClose() {
        val dir = Files.createTempDirectory("document-write").toFile()
        val release = CountDownLatch(1)
        try {
            val first = File(dir, "a.zip").apply { writeBytes(ByteArray(65539) { 1 }) }
            val second = File(dir, "b.zip").apply { writeBytes(byteArrayOf(7, 8, 9)) }
            val target = File(dir, "chosen.zip")
            val opened = CountDownLatch(1)
            val a = CompletableFuture<Long>()
            val b = CompletableFuture<Long>()
            DocumentWriter().use { writer ->
                writer.copy(first, {
                    val sink = target.outputStream()
                    opened.countDown()
                    check(release.await(5, SECONDS))
                    sink
                }) { a.complete(it.getOrThrow()) }
                assertTrue(opened.await(5, SECONDS))
                writer.copy(second, {
                    check(a.isDone)
                    target.outputStream()
                }) { b.complete(it.getOrThrow()) }
                assertFalse(a.isDone)
            }
            release.countDown()
            assertEquals(first.length(), a.get(5, SECONDS).toLong())
            assertEquals(second.length(), b.get(5, SECONDS).toLong())
            assertArrayEquals(second.readBytes(), target.readBytes())
        } finally {
            release.countDown()
            dir.deleteRecursively()
        }
    }

    @Test fun closeFailureIsReportedAndTheNextDestinationStillWorks() {
        val dir = Files.createTempDirectory("document-close").toFile()
        try {
            val file = File(dir, "a.zip").apply { writeBytes(byteArrayOf(1, 2)) }
            val failure = IOException("document provider rejected commit")
            val bad = CompletableFuture<Throwable?>()
            val good = CompletableFuture<Long>()
            DocumentWriter().use { writer ->
                writer.copy(file, {
                    object : FilterOutputStream(File(dir, "bad").outputStream()) {
                        override fun close() {
                            super.close()
                            throw failure
                        }
                    }
                }) { bad.complete(it.exceptionOrNull()) }
                writer.copy(file, { File(dir, "good").outputStream() }) { good.complete(it.getOrThrow()) }
            }
            assertSame(failure, bad.get(5, SECONDS))
            assertEquals(file.length(), good.get(5, SECONDS).toLong())
        } finally {
            dir.deleteRecursively()
        }
    }
}
