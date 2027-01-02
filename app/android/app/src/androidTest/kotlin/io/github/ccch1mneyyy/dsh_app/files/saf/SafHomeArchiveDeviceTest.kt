package io.github.ccch1mneyyy.dsh_app.files.saf

import android.system.Os
import android.test.AndroidTestCase
import java.io.File
import java.nio.file.Files
import java.util.zip.ZipFile

@Suppress("DEPRECATION")
class SafHomeArchiveDeviceTest : AndroidTestCase() {
    fun testStreamingHomeThroughAndroidDescriptors() {
        val temp = Files.createTempDirectory(context.cacheDir.toPath(), "test-home").toFile()
        try {
            val root = File(temp, "runtime/rootfs")
            val home = File(root, "root")
            val data = ByteArray(256 * 1024 + 13) { (it % 127).toByte() }
            File(home, ".dsh").apply { mkdirs(); resolve("记录").writeBytes(data) }
            File(home, ".l2s").apply { mkdir(); resolve(".l2s.a").writeText("shared") }
            Os.symlink(".l2s/.l2s.a", File(home, "link").path)
            Os.symlink("/absent", File(home, "skip").path)
            val state = SafShareState(rootMaintenance = true).apply { confirmRootStopped() }
            val backup = SafHomeArchive(SafPathResolver(root, OsSafPosix(root)), state) { true }
            val file = File(temp, "export.zip")
            assertEquals(SafHomeArchive.Summary(2, 1), backup.write { file.outputStream() })
            ZipFile(file).use { zip ->
                assertTrue(zip.getInputStream(zip.getEntry("root/.dsh/记录")).use { it.readBytes() }.contentEquals(data))
                assertEquals("shared", zip.getInputStream(zip.getEntry("root/link")).bufferedReader().use { it.readText() })
                assertNull(zip.getEntry("root/.l2s/.l2s.a"))
                assertNull(zip.getEntry("root/skip"))
            }
            assertTrue(home.resolve(".l2s").deleteRecursively())
            Os.symlink("/root/.l2s/.l2s.a", File(home, ".dsh/lost").path)
            assertEquals(SafHomeArchive.Summary(1, 1), backup.write(dshOnly = true) { file.outputStream() })
            ZipFile(file).use { zip ->
                assertTrue(zip.getInputStream(zip.getEntry("root/.dsh/记录")).use { it.readBytes() }.contentEquals(data))
                assertNull(zip.getEntry("root/.dsh/lost"))
                assertNull(zip.getEntry("root/link"))
            }
        } finally {
            temp.deleteRecursively()
        }
    }
}
