@file:Suppress("DEPRECATION")

package io.github.ccch1mneyyy.dsh_app.diagnostics

import android.os.ParcelFileDescriptor
import android.os.Process
import android.system.Os
import android.test.AndroidTestCase
import java.io.File
import java.io.RandomAccessFile

class AppStorageTest : AndroidTestCase() {
    fun testUnlinkedFileCountsAllocatedBlocksOnceWhileOpen() {
        val dir = context.filesDir
        val uid = Process.myUid()
        val file = File.createTempFile("storage", ".tmp", dir)
        try {
            RandomAccessFile(file, "rw").use { handle ->
                handle.write(ByteArray(65536) { 1 })
                handle.fd.sync()
                assertNull(openDeletedBytes(dir, uid, sequenceOf(Os.fstat(handle.fd))))
                ParcelFileDescriptor.dup(handle.fd).use { duplicate ->
                    assertTrue(file.delete())
                    val stats = sequenceOf(Os.fstat(handle.fd), Os.fstat(duplicate.fileDescriptor))
                    val bytes = Os.fstat(handle.fd).st_blocks * 512L
                    assertTrue(bytes > 0)
                    assertEquals(bytes, openDeletedBytes(dir, uid, stats))
                    assertNull(openDeletedBytes(dir, uid + 1, stats))
                    assertTrue((openDeletedBytes(dir, uid) ?: 0L) >= bytes)
                }
            }
        } finally {
            file.delete()
        }
    }

    fun testOwnAppStorageIsAvailableWithoutUsageAccess() {
        val bytes = DiagnosticsPlugin.appStorage(context)
        assertTrue(bytes.getValue("appBytes") > 0)
        assertTrue(bytes.getValue("cacheBytes") >= 0)
        assertTrue(bytes.getValue("dataBytes") >= bytes.getValue("cacheBytes"))
    }
}
