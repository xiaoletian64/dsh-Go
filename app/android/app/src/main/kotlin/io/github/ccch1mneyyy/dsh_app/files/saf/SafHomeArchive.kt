package io.github.ccch1mneyyy.dsh_app.files.saf

import java.io.File
import java.io.FileNotFoundException
import java.io.OutputStream
import java.util.zip.Deflater
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** File-level recovery while Ubuntu is stopped. Never hold the runtime gate over provider I/O. */
internal class SafHomeArchive(
    private val resolver: SafPathResolver,
    private val state: SafShareState,
    private val stopped: () -> Boolean,
) {
    data class Summary(val files: Int, val skipped: Int)
    private val generation = state.generation("rootfs")
    private fun <T> read(action: () -> T) = state.withAccess("rootfs", stopped, generation, action)

    fun write(dshOnly: Boolean = false, openOutput: () -> OutputStream): Summary {
        val posix = resolver.posix
        val home = File(resolver.rootfs, "root")
        val start = if (dshOnly) File(home, ".dsh") else home
        read {
            if (posix.lstat(home)?.kind != SafNodeKind.DIRECTORY) throw SecurityException("Home is not a directory")
            if (dshOnly && posix.lstat(start)?.kind != SafNodeKind.DIRECTORY) {
                throw FileNotFoundException("No .dsh directory to back up")
            }
        }
        val buffer = ByteArray(64 * 1024)
        var files = 0
        var skipped = 0
        // Only open the provider after validating the picker generation. Closing
        // an unfinished ZipOutputStream normally finalizes even a truncated file.
        var complete = false
        val output = object : ZipOutputStream(openOutput().buffered()) {
            override fun finish() {
                if (complete) super.finish()
            }
        }
        output.use { zip ->
            zip.setLevel(Deflater.BEST_SPEED)
            val pending = ArrayDeque<File>()
            pending.add(start)
            while (pending.isNotEmpty()) {
                val path = pending.removeLast()
                val stat = read { posix.lstat(path) } ?: throw FileNotFoundException("Home entry changed")
                val name = path.relativeTo(resolver.rootfs).invariantSeparatorsPath
                if (stat.kind == SafNodeKind.DIRECTORY) {
                    zip.putNextEntry(ZipEntry("$name/").apply { time = stat.modifiedAtMs })
                    zip.closeEntry()
                    for (child in read { posix.list(path) }) {
                        if (path == home && child == ".l2s") continue
                        if ('\\' in child) skipped++ else pending.add(File(path, child))
                    }
                    continue
                }
                val file = when (stat.kind) {
                    SafNodeKind.REGULAR -> path
                    SafNodeKind.SYMLINK -> read { resolver.regularPoolObject(path) }
                    else -> null
                }
                if (file == null) {
                    skipped++
                    continue
                }
                zip.putNextEntry(ZipEntry(name).apply { time = stat.modifiedAtMs })
                read { posix.input(file) }.use { input ->
                    while (true) {
                        val n = read { input.read(buffer) }
                        if (n < 0) break
                        zip.write(buffer, 0, n)
                    }
                }
                zip.closeEntry()
                files++
            }
            complete = true
        }
        return Summary(files, skipped)
    }
}
