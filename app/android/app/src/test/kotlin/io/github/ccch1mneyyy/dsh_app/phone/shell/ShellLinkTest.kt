package io.github.ccch1mneyyy.dsh_app.phone.shell

import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Test

class ShellLinkTest {
    private val verified = mapOf(
        "ok" to true, "uid" to 2000, "instance" to "first", "revision" to ShellProtocol.REVISION,
    )

    private fun link(exchange: ShellLink.MapExchange) = ShellLink("shizuku", exchange, { true }, {}, 5_000)

    @Test fun helperRejectsBeforeUid() {
        val candidate = link { ShellProtocol.failure("protocolMismatch") }
        try {
            assertEquals("protocolMismatch", candidate.probeError())
            assertEquals(-1, candidate.uid)
            assertFalse(candidate.alive())
        } finally { candidate.close() }
    }

    @Test fun aRejectionAfterProbingRetiresOnlyThatConnection() {
        for (code in listOf("identityChanged", "protocolMismatch")) {
            val waiting = CountDownLatch(1)
            val release = CountDownLatch(1)
            val first = link { request ->
                if (request["op"] == "probe") verified
                else {
                    assertEquals("first", request["instance"])
                    waiting.countDown()
                    check(release.await(5, TimeUnit.SECONDS))
                    ShellProtocol.failure(code)
                }
            }
            val second = link { verified + ("instance" to "second") }
            val calls = Executors.newSingleThreadExecutor()
            try {
                assertNull(first.probeError())
                assertEquals(2000, first.uid)
                val pending = calls.submit<Map<String, Any?>> { first.call(mapOf("op" to "poll")) }
                assertTrue(waiting.await(5, TimeUnit.SECONDS))
                assertNull(second.probeError())
                release.countDown()
                assertEquals(code, pending.get(5, TimeUnit.SECONDS)["errorCode"])
                assertFalse(first.alive())
                assertThrows(IOException::class.java) { first.call(mapOf("op" to "poll")) }
                assertTrue(second.alive())
            } finally {
                release.countDown()
                first.close()
                second.close()
                calls.shutdownNow()
            }
        }
    }

    @Test fun aCommandErrorDoesNotRetireAHealthyChannel() {
        val candidate = link { request ->
            if (request["op"] == "probe") verified else ShellProtocol.failure("invalidArguments")
        }
        try {
            assertNull(candidate.probeError())
            assertEquals("invalidArguments", candidate.call(mapOf("op" to "poll"))["errorCode"])
            assertTrue(candidate.alive())
        } finally { candidate.close() }
    }
}
