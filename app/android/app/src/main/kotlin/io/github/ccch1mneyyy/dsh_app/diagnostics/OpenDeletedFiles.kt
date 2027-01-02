package io.github.ccch1mneyyy.dsh_app.diagnostics

import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructStat
import java.io.File

/** Unlinked files can keep their blocks until the last handle closes. */
internal fun openDeletedBytes(dataDir: File, uid: Int, files: Sequence<StructStat> = appFiles(uid)): Long? {
    val device = statOrNull(dataDir.path)?.st_dev ?: return null
    return files.filter {
        it.st_uid == uid && it.st_dev == device && it.st_nlink == 0L && OsConstants.S_ISREG(it.st_mode)
    }.distinctBy { it.st_ino }
        .sumOf { it.st_blocks * 512L }
        .takeIf { it > 0 }
}

// Stat the descriptors themselves: no file names, contents or process arguments.
private fun appFiles(uid: Int) = sequence {
    for (pid in File("/proc").list().orEmpty()) {
        if (pid.toIntOrNull() == null || statOrNull("/proc/$pid")?.st_uid != uid) continue
        val dir = File("/proc/$pid/fd")
        for (fd in dir.list().orEmpty()) yield(statOrNull("${dir.path}/$fd") ?: continue)
    }
}

private fun statOrNull(path: String) = try {
    Os.stat(path)
} catch (_: ErrnoException) {
    // Processes and descriptors can disappear or be inaccessible.
    null
}
