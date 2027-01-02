package io.github.ccch1mneyyy.dsh_app.files

import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.util.concurrent.Executors

/** A new picker can select the same document while a previous copy is
 * still running. Open, truncate and close in selection order, off the UI thread. */
internal class DocumentWriter : AutoCloseable {
    private val worker = Executors.newSingleThreadExecutor { Thread(it, "dsh-document").apply { isDaemon = true } }

    fun copy(source: File, open: () -> OutputStream?, reply: (Result<Long>) -> Unit) {
        worker.execute {
            reply(runCatching {
                source.inputStream().use { input ->
                    val stream = open() ?: throw IOException("cannot write document")
                    stream.use { input.copyTo(it) }
                }
            })
        }
    }

    // Finish accepted copies: the reply releases each staged source in Dart.
    override fun close() = worker.shutdown()
}
