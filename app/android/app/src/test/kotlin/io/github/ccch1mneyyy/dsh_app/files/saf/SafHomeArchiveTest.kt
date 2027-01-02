package io.github.ccch1mneyyy.dsh_app.files.saf

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FilterInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.file.Files
import java.nio.file.Paths
import java.util.zip.ZipException
import java.util.zip.ZipFile
import java.util.zip.ZipInputStream
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SafHomeArchiveTest {
    @get:Rule val temp = TemporaryFolder()
    private val root get() = File(temp.root, "runtime/rootfs")
    private val home get() = File(root, "root").apply { mkdirs() }
    private val state = SafShareState(rootMaintenance = true).apply { confirmRootStopped() }
    private val bytes = ByteArrayOutputStream()
    private fun archive() = SafHomeArchive(SafPathResolver(root), state) { true }

    private fun link(name: String, target: String) {
        Files.createSymbolicLink(File(home, name).toPath(), Paths.get(target))
    }

    private fun entries(): Map<String, String> = ZipInputStream(ByteArrayInputStream(bytes.toByteArray())).use { zip ->
        buildMap {
            while (true) {
                val entry = zip.nextEntry ?: break
                put(entry.name, zip.readBytes().decodeToString())
            }
        }
    }

    @Test fun regularHiddenAndPooledFilesKeepTheirGuestNamesWithoutWalkingSymlinks() {
        File(home, "空目录").mkdir()
        val history = "本机记录".repeat(50000)
        File(home, ".dsh/sessions").apply { mkdirs(); resolve("a").writeText(history) }
        File(home, ".l2s").apply { mkdir(); resolve(".l2s.a").writeText("pooled") }
        File(root.parentFile, "tawcroot/link").apply { mkdirs(); resolve("83").writeText("tawc") }
        File(root, "outside").writeText("private")
        link("pool.txt", ".l2s/.l2s.a")
        link("second.txt", "tawcroot:link:83")
        link("escape", "../outside")
        link("missing", "/absent")
        link("cycle", ".")
        link("sys", "/proc/self")
        val summary = archive().write { bytes }
        assertEquals(3, summary.files)
        assertEquals(4, summary.skipped)
        assertEquals(mapOf(
            "root/" to "", "root/空目录/" to "", "root/.dsh/" to "", "root/.dsh/sessions/" to "",
            "root/.dsh/sessions/a" to history, "root/pool.txt" to "pooled", "root/second.txt" to "tawc",
        ), entries())
    }

    @Test fun prootIntermediateNamesAreArchivedButGuestLinksAndCyclesAreSkipped() {
        val pool = File(home, ".l2s").apply { mkdir() }
        val stored = pool.resolve(".l2s.library0001.0002").apply { writeText("library") }
        link(".l2s/.l2s.library0001", stored.absolutePath)
        link(".l2s/.l2s.relative", stored.name)
        File(home, "workspace").mkdir()
        link("workspace/lib", pool.resolve(".l2s.library0001").absolutePath)
        link("workspace/lib2", "../.l2s/.l2s.relative")
        link(".l2s/.l2s.loop", ".l2s.loop")
        link("cycle", ".l2s/.l2s.loop")
        link(".l2s/.l2s.guest", "workspace/lib")
        link("ordinary", ".l2s/.l2s.guest")
        File(root, "outside").writeText("not home")
        link(".l2s/.l2s.outside", "../outside")
        link("cross-directory", ".l2s/.l2s.outside")

        val summary = archive().write { bytes }
        assertEquals(2, summary.files)
        assertEquals(3, summary.skipped)
        assertEquals(mapOf(
            "root/" to "", "root/workspace/" to "",
            "root/workspace/lib" to "library", "root/workspace/lib2" to "library",
        ), entries())
    }

    @Test fun aMissingLinkPoolStillAllowsTheSurvivingLogsAndProjectionCacheToBeExported() {
        File(home, ".dsh/sessions").apply { mkdirs(); resolve("a.log").writeText("log") }
        File(home, ".dsh/storages/session_projcache").apply { mkdirs(); resolve("a").writeText("cache") }
        link(".dsh/sessions/lost.log", "/root/.l2s/.l2s.log")
        link("missing.txt", ".l2s/.l2s.data")

        assertEquals(SafHomeArchive.Summary(2, 2), archive().write { bytes })
        val exported = entries()
        assertEquals("log", exported["root/.dsh/sessions/a.log"])
        assertEquals("cache", exported["root/.dsh/storages/session_projcache/a"])
        assertFalse(exported.containsKey("root/.dsh/sessions/lost.log"))
        assertFalse(home.resolve(".l2s").exists())
    }

    @Test fun aLinkPoolThatIsNotADirectoryStillAbortsTheExport() {
        link(".l2s", "workspace")
        link("message", ".l2s/.l2s.log")
        assertThrows(SecurityException::class.java) { archive().write { bytes } }
    }

    @Test fun dshOnlyKeepsTheGuestPathsWithoutReadingOtherFolders() {
        File(home, ".dsh/sessions").apply { mkdirs(); resolve("old").writeText("conversation") }
        File(home, ".dsh/storages/session_projcache").apply { mkdirs(); resolve("last").writeText("projection") }
        File(home, ".dsh/memory").writeText("notes")
        File(home, ".ssh").apply { mkdirs(); resolve("config").writeText("private") }
        File(home, "workspace").mkdir()
        link(".dsh/sessions/missing", "/root/.l2s/.l2s.removed")
        link(".dsh/workspace", "../workspace")
        val fs = NioSafPosix()
        val guarded = object : SafPosix by fs {
            override fun list(directory: File): List<String> {
                check(directory.toPath().startsWith(home.resolve(".dsh").toPath()))
                return fs.list(directory)
            }
        }
        val backup = SafHomeArchive(SafPathResolver(root, guarded), state) { true }
        assertEquals(SafHomeArchive.Summary(3, 2), backup.write(dshOnly = true) { bytes })
        val result = entries()
        assertTrue(result.keys.all { it.startsWith("root/.dsh/") })
        assertEquals("conversation", result["root/.dsh/sessions/old"])
        assertEquals("projection", result["root/.dsh/storages/session_projcache/last"])
        assertEquals("notes", result["root/.dsh/memory"])
    }

    @Test fun dshOnlyNeverOpensTheDestinationForAnAbsentOrRedirectedDirectory() {
        home
        fun attempt() {
            assertThrows(java.io.FileNotFoundException::class.java) {
                archive().write(dshOnly = true) { error("no .dsh directory") }
            }
        }
        attempt()
        link(".dsh", "workspace")
        attempt()
    }

    @Test fun aPoolLookupIoErrorDoesNotCountAsADanglingLink() {
        link("message", ".l2s/.l2s.log")
        val fs = NioSafPosix()
        val unreadable = object : SafPosix by fs {
            override fun lstat(file: File): SafStat? {
                if (file.name == ".l2s") throw IOException("failed to read metadata")
                return fs.lstat(file)
            }
        }
        val backup = SafHomeArchive(SafPathResolver(root, unreadable), state) { true }
        assertThrows(IOException::class.java) { backup.write { bytes } }
    }

    @Test fun aReopenedShareCannotCompleteAnOldPickerRequest() {
        home
        val stale = archive()
        state.setRootMaintenance(false, {}, { true }, {}, {})
        state.setRootMaintenance(true, {}, { true }, {}, {})
        assertThrows(SecurityException::class.java) { stale.write { error("stale picker opened its destination") } }
        archive().write { bytes }
    }

    @Test fun aLinkInPlaceOfTheHomeDirectoryIsNotTraversed() {
        root.mkdirs()
        Files.createSymbolicLink(File(root, "root").toPath(), temp.root.toPath())
        assertThrows(SecurityException::class.java) { archive().write { bytes } }
    }

    @Test fun interruptionWhileStreamingCannotFinalizeATruncatedZip() {
        val source = File(home, "message").apply { writeBytes(ByteArray(134567) { 65 }) }
        val target = temp.newFile("export.zip")
        val fs = NioSafPosix()
        var stopped = true
        val interrupted = object : SafPosix by fs {
            override fun input(file: File): InputStream = object : FilterInputStream(fs.input(file)) {
                override fun read(buffer: ByteArray): Int {
                    val n = super.read(buffer)
                    if (n > 0) stopped = false
                    return n
                }
            }
        }
        val backup = SafHomeArchive(SafPathResolver(root, interrupted), state) { stopped }
        assertThrows(SecurityException::class.java) { backup.write { target.outputStream() } }
        assertTrue(target.isFile)
        assertThrows(ZipException::class.java) { ZipFile(target).close() }

        archive().write { target.outputStream() }
        ZipFile(target).use { zip ->
            val entry = zip.getEntry("root/message")
            assertArrayEquals(source.readBytes(), zip.getInputStream(entry).use { it.readBytes() })
        }
    }

    @Test fun aProviderWriteFailureIsReturnedToTheCaller() {
        File(home, "example").writeText("data")
        assertThrows(IOException::class.java) {
            archive().write {
                object : OutputStream() {
                    override fun write(b: Int) { throw IOException("full") }
                }
            }
        }
    }
}
