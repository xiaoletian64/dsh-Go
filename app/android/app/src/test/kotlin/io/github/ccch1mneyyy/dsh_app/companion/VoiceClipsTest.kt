package io.github.ccch1mneyyy.dsh_app.companion

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class VoiceClipsTest {
    @get:Rule val temp = TemporaryFolder()

    @Test
    fun slowOpenDoesNotHoldCallerAndAcknowledgesOnlyAfterOpeningTheFile() {
        val worker = Executors.newSingleThreadExecutor()
        val started = CountDownLatch(1)
        val unblock = CountDownLatch(1)
        val replies = mutableListOf<String>()
        val origin = Thread.currentThread()
        val queue = VoiceClips(
            worker,
            open = { _, usage, _ ->
                started.countDown()
                Thread.currentThread() !== origin && usage == 2 && unblock.await(5, TimeUnit.SECONDS)
            },
            release = { replies += "released" },
            quit = { replies += "quit" },
            send = { _, _ -> error("unexpected playback") },
        )
        try {
            val file = temp.newFile()
            queue.play("one", file, 2) { replies += "one:$it" }
            assertTrue(started.await(5, TimeUnit.SECONDS))
            queue.play("two", file, 2) { replies += "two:$it" }
            queue.close()
            assertTrue(replies.isEmpty())
            unblock.countDown()
            worker.shutdown()
            assertTrue(worker.awaitTermination(5, TimeUnit.SECONDS))
            assertEquals(listOf("one:true", "two:false", "released", "quit"), replies)
        } finally {
            unblock.countDown()
            worker.shutdownNow()
        }
    }

    @Test
    fun replacingAnActiveClipStopsOnlyThePreviousIdAndAllowsAnotherPlayAfterStop() {
        val tasks = ArrayDeque<Runnable>()
        val events = mutableListOf<String>()
        val file = temp.newFile()
        val queue = VoiceClips(
            worker = { tasks.addLast(it) },
            open = { _, _, _ -> true },
            release = { events += "release" },
            quit = { events += "quit" },
            send = { type, id -> events += "$type:$id" },
        )
        fun play(id: String) = queue.play(id, file, 1) { events += "$id:$it" }
        play("first")
        tasks.removeFirst().run()
        queue.onStarted()
        play("second")
        tasks.removeFirst().run()
        queue.onStarted()
        play("skip")
        queue.stop { events += "stopped" }
        play("third")
        while (tasks.isNotEmpty()) tasks.removeFirst().run()
        queue.onStarted()
        queue.onEnded()
        queue.onError("late")
        assertEquals(
            listOf(
                "first:true", "start:first", "stopped:first", "second:true", "start:second",
                "skip:false", "release", "stopped", "third:true", "start:third", "done:third",
            ),
            events,
        )
    }

    @Test
    fun missingOrRejectedFileDoesNotEmitAPlaybackReceipt() {
        val events = mutableListOf<String>()
        val queue = VoiceClips(
            worker = { it.run() },
            open = { _, _, _ -> throw IllegalStateException("player unavailable") },
            release = {},
            quit = {},
            send = { type, _ -> events += type },
        )
        queue.play("missing", temp.root.resolve("missing"), 1) { events += "$it" }
        queue.play("refused", temp.newFile(), 1) { events += "$it" }
        queue.onError("late")
        assertEquals(listOf("false", "false"), events)
    }
}
