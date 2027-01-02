package io.github.ccch1mneyyy.dsh_app.diagnostics

import android.os.Debug
import java.io.File

/** A manual sample of this process alone. Child PIDs in the guest are not proof of ownership. */
internal object AppProcessMemory {
    fun read(): Map<String, Long> {
        val stats = runCatching {
            val memory = Debug.MemoryInfo()
            Debug.getMemoryInfo(memory)
            memory.memoryStats
        }.getOrNull()
        // Debug.getRss() isn't available before API 35. Only retain our own VmRSS line.
        val rss = runCatching {
            File("/proc/self/status").useLines { lines -> lines.firstOrNull { it.startsWith("VmRSS:") } }
        }.getOrNull()
        return fields(stats, rss)
    }

    private val resident = Regex("""VmRSS:\s+(\d+)\s+kB\s*""")

    internal fun fields(stats: Map<String, String>?, rss: String?): Map<String, Long> = buildMap {
        resident.matchEntire(rss.orEmpty())?.groupValues?.get(1)?.toLongOrNull()
            ?.takeIf { it > 0 }?.let { put("rssKb", it) }
        val pss = stats?.get("summary.total-pss")?.toLongOrNull() ?: return@buildMap
        if (pss <= 0) return@buildMap
        put("pssKb", pss)
        for ((key, name) in mapOf(
            "javaHeapKb" to "summary.java-heap",
            "nativeHeapKb" to "summary.native-heap",
            "graphicsKb" to "summary.graphics",
            "codeKb" to "summary.code",
        )) {
            stats[name]?.toLongOrNull()?.takeIf { it >= 0 }?.let { put(key, it) }
        }
    }
}
