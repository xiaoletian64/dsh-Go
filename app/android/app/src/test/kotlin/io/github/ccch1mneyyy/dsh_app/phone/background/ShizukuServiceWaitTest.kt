package io.github.ccch1mneyyy.dsh_app.phone.background

import org.junit.Assert.*
import org.junit.Test

class ShizukuServiceWaitTest {
    @Test fun onlyAnIssuedBindThatGetsNoCallbackIsAServiceTimeout() {
        val wait = ShizukuServiceWait<Any>()
        assertEquals("bindDispatchFailed", wait.failure(wait.await(0), wanted = true))
        wait.dispatched = true
        assertEquals("bindTimeout", wait.failure(wait.await(0), wanted = true))
        assertEquals("cancelled", wait.failure(wait.await(0), wanted = false))
    }

    @Test fun aDisconnectBeforeTheFirstReplyWakesTheWaiterAsAFailedBind() {
        val wait = ShizukuServiceWait<Any>().apply { dispatched = true }
        assertFalse(wait.disconnected())
        assertTrue(wait.await(0))
        assertEquals("bindFailed", wait.failure(wait.await(0), wanted = true))
        wait.complete(Any())
        assertNull(wait.service)
    }

    @Test fun theFirstServiceWinsAndDisconnectRetiresItOnlyAfterConnection() {
        val wait = ShizukuServiceWait<Any>().apply { dispatched = true }
        val first = Any()
        wait.complete(first)
        wait.complete(Any())
        assertSame(first, wait.service)
        assertNull(wait.failure(wait.await(0), wanted = true))
        assertTrue(wait.disconnected())
        assertEquals("cancelled", wait.failure(wait.await(0), wanted = false))
    }

    @Test fun aNullBindingIsDistinctFromSelectionCancellation() {
        val failed = ShizukuServiceWait<Any>().apply { dispatched = true; complete(null) }
        assertEquals("bindFailed", failed.failure(failed.await(0), wanted = true))
        val cancelled = ShizukuServiceWait<Any>().apply { complete(null) }
        assertEquals("cancelled", cancelled.failure(cancelled.await(0), wanted = true))
    }
}
