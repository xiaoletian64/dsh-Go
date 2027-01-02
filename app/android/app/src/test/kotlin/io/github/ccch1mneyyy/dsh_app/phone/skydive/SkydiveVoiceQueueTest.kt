package io.github.ccch1mneyyy.dsh_app.phone.skydive

import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import org.junit.Assert.*
import org.junit.Test

class SkydiveVoiceQueueTest {
    private class Device {
        var admMuted = true
        var playing = false
        var reportedMuted = true
    }

    @Test fun clearAfterUnmuteAndReconnectReadOnlySeeTheCommittedDeviceState() {
        val device = Device()
        val queue = SkydiveVoiceQueue { device }
        val writing = CountDownLatch(1)
        val release = CountDownLatch(1)
        val cleared = CountDownLatch(1)
        val reading = CountDownLatch(1)
        val reconnect = FutureTask {
            reading.countDown()
            queue.snapshot { device.reportedMuted }
        }
        try {
            queue.execute {
                device.admMuted = false
                device.playing = true
                writing.countDown()
                release.await(5, TimeUnit.SECONDS)
                device.reportedMuted = false
            }
            assertTrue(writing.await(5, TimeUnit.SECONDS))
            queue.execute {
                device.playing = false
                if (!device.reportedMuted) device.playing = true
                cleared.countDown()
            }
            Thread(reconnect).start()
            assertTrue(reading.await(5, TimeUnit.SECONDS))
            assertFalse(cleared.await(50, TimeUnit.MILLISECONDS))
            assertFalse(reconnect.isDone)
            release.countDown()
            assertTrue(cleared.await(5, TimeUnit.SECONDS))
            assertFalse(reconnect.get(5, TimeUnit.SECONDS))
            assertFalse(device.admMuted)
            assertTrue(device.playing)
        } finally {
            release.countDown()
            queue.shutdown()
        }
    }

    @Test fun oppositeMuteRequestsCommitInSubmissionOrder() {
        val device = Device()
        val queue = SkydiveVoiceQueue { device }
        val started = CountDownLatch(1)
        val release = CountDownLatch(1)
        val changes = mutableListOf<Boolean>()
        val done = CountDownLatch(2)
        try {
            for (mute in listOf(false, true)) {
                queue.execute {
                    device.admMuted = mute
                    if (!mute) {
                        started.countDown()
                        release.await(5, TimeUnit.SECONDS)
                    }
                    device.playing = !mute
                    changes += mute
                    done.countDown()
                }
            }
            assertTrue(started.await(5, TimeUnit.SECONDS))
            release.countDown()
            assertTrue(done.await(5, TimeUnit.SECONDS))
            assertEquals(listOf(false, true), changes)
            assertTrue(device.admMuted)
            assertFalse(device.playing)
        } finally {
            release.countDown()
            queue.shutdown()
        }
    }

    @Test fun queuedWorkDoesNotMuteTheNextSession() {
        val current = AtomicReference(Device())
        val queue = SkydiveVoiceQueue(current::get)
        val release = CountDownLatch(1)
        val done = CountDownLatch(1)
        val owners = mutableListOf<Device?>()
        try {
            queue.execute { release.await(5, TimeUnit.SECONDS) }
            queue.execute { owners += it }
            current.set(Device())
            queue.execute { owners += it; done.countDown() }
            release.countDown()
            assertTrue(done.await(5, TimeUnit.SECONDS))
            assertEquals(listOf(null, current.get()), owners)
        } finally {
            release.countDown()
            queue.shutdown()
        }
    }

    @Test fun lateCallbackAfterShutdownHasNoDevice() {
        val device = Device()
        val queue = SkydiveVoiceQueue { device }
        queue.shutdown()
        val replies = mutableListOf<Device?>()
        queue.execute { replies += it }
        assertEquals(listOf<Device?>(null), replies)
    }
}
