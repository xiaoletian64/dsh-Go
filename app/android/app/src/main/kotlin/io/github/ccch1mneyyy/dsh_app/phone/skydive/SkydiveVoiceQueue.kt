package io.github.ccch1mneyyy.dsh_app.phone.skydive

import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/** Keep Flutter, HUD and server audio commands in arrival order, off WebRTC's signaling thread.
 * The writer owns the whole device change and its state notification. Reconnect takes a snapshot
 * between commands, never between an ADM write and its matching PeerConnection change. */
internal class SkydiveVoiceQueue<S : Any>(private val current: () -> S?) {
    private val writer = Executors.newSingleThreadExecutor { r ->
        Thread(r, "dsh-skydive-voice").apply { isDaemon = true }
    }
    private val commit = Any()

    fun execute(action: (S?) -> Unit) {
        val owner = current()
        try {
            writer.execute {
                synchronized(commit) {
                    // A command waiting behind a slow device must not follow a session switch.
                    action(owner?.takeIf { it === current() })
                }
            }
        } catch (_: RejectedExecutionException) {
            // A final callback from a detached plugin has no live session.
            action(null)
        }
    }

    fun <T> snapshot(read: () -> T): T = synchronized(commit) { read() }

    fun shutdown() = writer.shutdown()
}
