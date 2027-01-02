@file:Suppress("DEPRECATION")

package io.github.ccch1mneyyy.dsh_app.runtime

import android.os.Process
import android.system.Os
import android.system.OsConstants
import android.test.AndroidTestCase
import io.github.ccch1mneyyy.dsh_app.phone.shell.AndroidShellProcess
import java.nio.file.Files

class RuntimeMemoryDeviceTest : AndroidTestCase() {
    fun testVisibleGuestMemoryUsesTheRealPageSizeAndOmitsTheApp() {
        val root = Files.createTempDirectory(context.filesDir.toPath(), "runtime-memory").toFile()
        val child = AndroidShellProcess("echo \$\$; sleep 15", 20_000, context.packageCodePath, root.canonicalPath)
        try {
            assertNull(child.prepare())
            val pid = child.stdout.bufferedReader().readLine().toInt()
            val app = Process.myPid()
            val page = Os.sysconf(OsConstants._SC_PAGESIZE)
            val records = RuntimeProcessOwnership.scan(DshProcess.ProcessReader, Process.myUid(), app).records
            val observed = records.single { it.pid == pid }
            val roots = setOf(root.canonicalPath)
            val memory = RuntimeProcessOwnership.memoryKb(records, roots, app, pid, page)
            assertTrue(memory.getValue("engineRssKb") > 0)
            assertEquals(observed.residentPages!! * (page / 1024), memory.getValue("engineRssKb"))
            assertTrue(RuntimeProcessOwnership.memoryKb(records, roots, app, app, page).isEmpty())
        } finally {
            child.terminate()
            child.waitFor()
            child.close()
            root.delete()
        }
    }
}
