package io.github.ccch1mneyyy.dsh_app.share

import java.io.File
import java.io.IOException
import java.io.InputStream

internal data class SharedCopy(val file: File, val resized: Boolean)

/**
 * A sharing provider may deliver a pipe that can only be opened once. Stream it to disk
 * before image inspection so a decoder can examine the header and still keep the original.
 * [prepare] writes its own output alongside [target] or returns null to keep the source.
 * A null result here means the source exceeded [limit].
 */
internal fun copySharedFile(
    target: File,
    limit: Long,
    prepare: ((File) -> File?)? = null,
    open: () -> InputStream?,
): SharedCopy? {
    val raw = if (prepare == null) target else File.createTempFile("image-", ".tmp", target.parentFile)
    var kept = false
    try {
        val input = open() ?: throw IOException("Share unavailable")
        input.use { stream ->
            raw.outputStream().use { out ->
                val buffer = ByteArray(64 * 1024)
                var copied = 0L
                while (true) {
                    val read = stream.read(buffer)
                    if (read < 0) break
                    copied += read
                    if (copied > limit) return null
                    out.write(buffer, 0, read)
                }
            }
        }
        if (prepare != null) {
            prepare(raw)?.let { return SharedCopy(it, resized = true) }
            if (!raw.renameTo(target)) throw IOException("Cannot keep shared image")
        }
        kept = true
        return SharedCopy(target, resized = false)
    } finally {
        if (!kept) raw.delete()
    }
}
