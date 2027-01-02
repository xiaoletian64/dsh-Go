package io.github.ccch1mneyyy.dsh_app.runtime

/** A /proc snapshot already filtered to this app's uid. Never logs environments. */
data class RuntimeProcessRecord(
    val pid: Int,
    val parent: Int,
    val started: String,
    val argv: List<String>,
    val marker: String?,
    val cwd: String?,
    val residentPages: Long? = null,
) {
    val proot: Boolean get() = argv.firstOrNull()?.substringAfterLast('/') in setOf("libproot.so", "proot")
}

/** A missing process is distinct from an observation that failed. */
interface RuntimeProcessReader {
    fun pids(): List<Int>
    /** null only when the PID directory is confirmed absent. Other failures throw. */
    fun uid(pid: Int): Int?
    fun stat(pid: Int): String
    fun command(pid: Int): String
    fun environment(pid: Int): String
    fun cwd(pid: Int): String
}

data class RuntimeProcessSnapshot(
    val records: List<RuntimeProcessRecord>,
    private val firstMissing: Map<Int, String>,
    val retired: Set<Int>,
    val enumerationFailed: Boolean,
) {
    val uncertain: Set<Int> get() = firstMissing.keys
    // Keep PID, argv, paths and environment values out of exported diagnostics.
    val missingSummary: String get() = firstMissing.values.groupingBy { it }.eachCount()
        .entries.joinToString { (field, count) -> "$field=$count" }
    val observed: Boolean get() = !enumerationFailed && uncertain.isEmpty()
}

/** Captured identities outlive one launcher. Access only under this monitor. */
internal class RuntimeCleanupState {
    val known = mutableMapOf<Int, String>()
}

/**
 * Root-specific ownership, plus descendants captured before any parent is killed.
 * Unlike matching "dsh web" or "/opt/node" anywhere, another rootfs does not match.
 * An inherited marker/cwd catches detached children after the engine parent exits.
 */
object RuntimeProcessOwnership {
    private data class CleanupScope(val root: String, val uid: Int)
    private val cleanupStates = mutableMapOf<CleanupScope, RuntimeCleanupState>()

    /** App-process lifetime, including failed-launcher replacement. Never remove
     * an empty state: an older launcher may still capture into that same state. */
    @Synchronized internal fun cleanupState(canonicalRoot: String, uid: Int): RuntimeCleanupState =
        cleanupStates.getOrPut(CleanupScope(canonicalRoot, uid)) { RuntimeCleanupState() }

    /** If getattr is denied, /proc/PID/status may still report the owner.
     * Only use an unambiguous real, effective, saved and filesystem uid. */
    fun statusUid(status: String): Int? {
        val line = status.lineSequence().firstOrNull { it.startsWith("Uid:") } ?: return null
        val ids = line.substringAfter(':').trim().split(Regex("\\s+"))
        if (ids.size != 4 || ids.any { it != ids.first() }) return null
        return ids.first().toIntOrNull()?.takeIf { it >= 0 }
    }

    fun within(path: String?, root: String): Boolean = path == root || path?.startsWith("$root/") == true

    /**
     * Inspect known PIDs even if one directory enumeration omits them. A failed
     * cmdline/environ/cwd read can hide ownership, so it never means "not ours".
     * A partial record can still identify an owned process, but cleanup cannot
     * succeed until all uncertainty is resolved or that process is gone.
     */
    fun scan(reader: RuntimeProcessReader, uid: Int, appPid: Int, known: Set<Int> = emptySet()): RuntimeProcessSnapshot {
        val enumeration = runCatching { reader.pids() }
        val records = mutableListOf<RuntimeProcessRecord>()
        val missing = mutableMapOf<Int, String>()
        val retired = mutableSetOf<Int>()
        // A failed proc read can race process exit. Only retire the captured PID
        // when its directory is gone or now belongs to another uid.
        fun retiredAfterReadFailure(pid: Int, field: String): Boolean {
            val gone = runCatching { reader.uid(pid) != uid }.getOrDefault(false)
            if (gone) retired += pid else missing[pid] = field
            return gone
        }
        for (pid in (enumeration.getOrDefault(emptyList()) + known).toSet()) {
            if (pid == appPid) continue
            val owner = runCatching { reader.uid(pid) }
            if (owner.isFailure) { missing[pid] = "uid"; continue }
            if (owner.getOrNull() != uid) { retired += pid; continue }
            val text = runCatching { reader.stat(pid) }
            if (text.isFailure) { retiredAfterReadFailure(pid, "stat"); continue }
            val value = text.getOrThrow()
            if (value.substringAfterLast(") ", "").firstOrNull() in setOf('Z', 'X')) { retired += pid; continue }
            val fields = statFields(value)
            val identity = identity(fields)
            if (identity == null) { retiredAfterReadFailure(pid, "stat"); continue }
            var partial: String? = null
            fun field(name: String, read: () -> String): String? = try { read() } catch (_: Exception) {
                if (partial == null) partial = name
                null
            }
            val command = field("cmdline") { reader.command(pid) }?.split('\u0000')?.filter { it.isNotEmpty() }.orEmpty()
            val marker = field("environ") { reader.environment(pid) }?.split('\u0000')
                ?.firstOrNull { it.startsWith("DSH_GO_RUNTIME_ROOT=") }?.substringAfter('=')
            val cwd = field("cwd") { reader.cwd(pid) }
            if (partial?.let { retiredAfterReadFailure(pid, it) } == true) continue
            // RSS (field 24) and start time come from the same stat read. A
            // missing memory field must never impact process ownership.
            val rss = fields.getOrNull(21)?.toLongOrNull()?.takeIf { it > 0 }
            records += RuntimeProcessRecord(pid, identity.first, identity.second, command, marker, cwd, rss)
        }
        return RuntimeProcessSnapshot(records, missing, retired, enumeration.isFailure)
    }

    fun owned(records: List<RuntimeProcessRecord>, roots: Set<String>, appPid: Int, known: Map<Int, String> = emptyMap()): List<RuntimeProcessRecord> {
        val owned = records.filter { record ->
            record.pid != appPid && (known[record.pid] == record.started || roots.any { root ->
                record.marker == root || within(record.cwd, root) || record.argv.any { arg ->
                    within(arg, root) || arg == "--rootfs=$root" || arg.startsWith("$root:") ||
                        arg.split(':').any { within(it, root) }
                }
            })
        }.mapTo(mutableSetOf()) { it.pid }
        var changed: Boolean
        do {
            changed = false
            for (record in records) if (record.pid != appPid && record.parent in owned && owned.add(record.pid)) changed = true
        } while (changed)
        return records.filter { it.pid in owned }
    }

    /** Only the visible, owned guest and its runtime peers. Never return PIDs or command lines. */
    internal fun memoryKb(records: List<RuntimeProcessRecord>, roots: Set<String>, appPid: Int, guestPid: Int, pageBytes: Long): Map<String, Long> {
        val processes = owned(records, roots, appPid)
        val engine = processes.firstOrNull { it.pid == guestPid } ?: return emptyMap()
        val pageKb = pageBytes / 1024
        if (pageKb <= 0) return emptyMap()
        return buildMap {
            engine.residentPages?.let { put("engineRssKb", it * pageKb) }
            val helpers = processes.sumOf { if (it.pid == guestPid) 0L else it.residentPages ?: 0L }
            if (helpers > 0) put("helpersRssKb", helpers * pageKb)
        }
    }

    /** /proc/PID/stat: comm can contain spaces and parentheses. */
    private fun statFields(text: String) = text.substringAfterLast(") ", "").trim().split(Regex(" +"))

    fun stat(text: String): Pair<Int, String>? = identity(statFields(text))

    private fun identity(tail: List<String>): Pair<Int, String>? {
        if (tail.size < 20) return null
        val parent = tail[1].toIntOrNull() ?: return null
        return parent to tail[19]
    }
}
