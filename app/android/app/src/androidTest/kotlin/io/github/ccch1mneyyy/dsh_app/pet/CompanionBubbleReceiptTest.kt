package io.github.ccch1mneyyy.dsh_app.pet

import android.os.Build
import android.os.SystemClock
import android.test.InstrumentationTestCase
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.view.inspector.WindowInspector
import io.flutter.embedding.engine.loader.ApplicationInfoLoader
import java.util.concurrent.FutureTask

/** Run on an unlocked test emulator with the app's overlay permission enabled. */
@Suppress("DEPRECATION")
class CompanionBubbleReceiptTest : InstrumentationTestCase() {
    private fun <T> onMain(block: () -> T): T {
        val result = FutureTask { block() }
        instrumentation.runOnMainSync(result)
        return result.get()
    }

    private fun awaitWindow(description: String, timeoutMs: Long = 5_000, ready: () -> Boolean) {
        val until = SystemClock.elapsedRealtime() + timeoutMs
        while (!onMain(ready)) {
            assertTrue(description, SystemClock.elapsedRealtime() < until)
            SystemClock.sleep(20)
        }
    }

    override fun setUp() {
        super.setUp()
        onMain {
            val context = instrumentation.targetContext
            val assets = ApplicationInfoLoader.load(context).flutterAssetsDir
            PetOverlay.init(context) { "$assets/$it" }
            PetOverlay.companionMode(true, "Companion")
            PetOverlay.push(mapOf("packId" to "whale-girl", "active" to true, "reduceMotion" to true))
        }
        awaitWindow("the test pet must be attached") { PetOverlay.status()["showing"] == true }
    }

    override fun tearDown() {
        try {
            onMain {
                PetOverlay.clearCompanion()
                PetOverlay.push(mapOf("packId" to "none"))
                PetOverlay.companionMode(false, null)
            }
        } finally {
            super.tearDown()
        }
    }

    private fun say(id: String) = PetOverlay.companionLine("screen:$id", id, "calm", false)

    fun testHiddenWindowDoesNotReportThatItCanShowACompanionLine() {
        if (Build.VERSION.SDK_INT < 29) return // WindowInspector needs Android 10.
        onMain {
            val pet = WindowInspector.getGlobalWindowViews().filterIsInstance<PetView>().single()
            try {
                pet.dispatchWindowVisibilityChanged(View.INVISIBLE)
                assertTrue(pet.isAttachedToWindow)
                assertFalse(say("hidden"))
                assertEquals(false, PetOverlay.status()["showing"])
            } finally {
                pet.dispatchWindowVisibilityChanged(View.VISIBLE)
            }
            assertEquals(true, PetOverlay.status()["showing"])
            assertTrue(say("visible"))
        }
    }

    fun testDeclinedLineCannotAppearWhenTheOldWindowFinishesDetaching() {
        onMain {
            assertTrue(say("old"))
            PetOverlay.clearCompanion()
            // Window removal confirms on the next main turn. This attempt has no window.
            assertFalse(say("declined"))
        }
        awaitWindow("the old window must release its slot") { PetOverlay.debugState()["pendingRemovals"] == 0 }
        onMain {
            PetOverlay.evaluate()
            assertNull(PetOverlay.debugState()["bubble"])
            assertTrue(say("declined"))
            assertEquals("companion:screen:declined", PetOverlay.debugState()["bubble"])
        }
    }

    fun testClosingTalkBeforeFirstFrameDoesNotBlockScreenWatching() {
        if (Build.VERSION.SDK_INT < 29) return // WindowInspector needs Android 10.
        onMain { assertTrue(say("tap")) }
        awaitWindow("the old bubble must be visible") { PetOverlay.status()["companionLineVisible"] == true }
        onMain {
            PetOverlay.probeAsk(false)
            // Close on the same main turn, before the first frame can take over the old bubble.
            val talk = WindowInspector.getGlobalWindowViews().mapNotNull {
                (it as? ViewGroup)?.getChildAt(0) as? TalkView
            }.single()
            talk.dispatchKeyEvent(KeyEvent(KeyEvent.ACTION_UP, KeyEvent.KEYCODE_BACK))
            assertNull(PetOverlay.debugState()["ask"])
        }
        // A short screen line expires after eight seconds, even without the handoff callback.
        awaitWindow("the old bubble must release screen watching", timeoutMs = 10_000) {
            PetOverlay.status()["companionLineVisible"] == false
        }
    }

    fun testNextCompanionLineIsAcknowledgedWhileHerBubbleIsAlreadyShowing() {
        onMain {
            assertTrue(say("first"))
            assertTrue(say("second"))
            assertEquals("companion:screen:second", PetOverlay.debugState()["bubble"])
        }
    }
}
