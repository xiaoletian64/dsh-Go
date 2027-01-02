package io.github.ccch1mneyyy.dsh_app.phone.background

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** One bind attempt. Only await runs outside the owning connection's lock. */
internal class ShizukuServiceWait<T : Any> {
    private val reply = CountDownLatch(1)
    var dispatched = false
    var service: T? = null
        private set

    fun complete(value: T?) {
        if (reply.count == 0L) return
        service = value
        reply.countDown()
    }

    /** A disconnect before the first callback is a failed bind, not a cancelled selection. */
    fun disconnected(): Boolean {
        if (service != null) return true
        complete(null)
        return false
    }

    fun await(seconds: Long = 15): Boolean = reply.await(seconds, TimeUnit.SECONDS)

    fun failure(signalled: Boolean, wanted: Boolean): String? = when {
        !wanted -> "cancelled"
        !signalled -> if (dispatched) "bindTimeout" else "bindDispatchFailed"
        !dispatched -> "cancelled"
        service == null -> "bindFailed"
        else -> null
    }
}
