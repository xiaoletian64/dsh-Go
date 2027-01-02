@file:Suppress("DEPRECATION")

package io.github.ccch1mneyyy.dsh_app

import android.content.res.Configuration
import android.test.ActivityInstrumentationTestCase2
import android.view.View
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Exercises the real window, delivering the exit callback without a resize. */
class FullscreenInsetsTest : ActivityInstrumentationTestCase2<MainActivity>(MainActivity::class.java) {
    fun testFullscreenRestoreRequestsFreshInsetsEvenWithoutAnotherLayoutChange() {
        val host = activity
        val received = CountDownLatch(1)
        instrumentation.waitForIdleSync()
        val root = checkNotNull(host.findViewById<View>(android.R.id.content))
        try {
            instrumentation.runOnMainSync {
                root.setOnApplyWindowInsetsListener { view, insets ->
                    received.countDown()
                    view.onApplyWindowInsets(insets)
                }
                host.onMultiWindowModeChanged(false, Configuration(host.resources.configuration))
            }
            assertTrue("no insets after leaving multi-window", received.await(5, TimeUnit.SECONDS))
        } finally {
            instrumentation.runOnMainSync { root.setOnApplyWindowInsetsListener(null) }
        }
    }
}
