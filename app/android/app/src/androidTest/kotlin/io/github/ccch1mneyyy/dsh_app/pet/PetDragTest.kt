@file:Suppress("DEPRECATION")

package io.github.ccch1mneyyy.dsh_app.pet

import android.os.SystemClock
import android.test.InstrumentationTestCase
import android.view.MotionEvent
import android.view.View
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.TextView

/** Synthetic gestures on an unattached view. No overlay window or permission is needed. */
class PetDragTest : InstrumentationTestCase() {
    fun testPetFlingRight() = drag(companion = false, direction = 1)
    fun testCompanionFlingLeft() = drag(companion = true, direction = -1)

    fun testPetMovesEvenWithoutIntermediateMove() = drag(companion = false, direction = -1, steps = listOf(0, 6))
    fun testCompanionCrossesSlopOnRelease() = drag(companion = true, direction = 1, steps = listOf(0, 0, 6))
    fun testShortReleaseStillPokes() = drag(companion = true, direction = 1, steps = listOf(0, 0))

    fun testQuickAskReplyScrollTapAndDismiss() {
        var opened = 0
        var dismissed = 0
        var scrolled = false
        var beforeSwipe = -1
        var afterSwipe = -1
        var accessible = false
        var requestDismissed = false
        instrumentation.runOnMainSync {
            val view = BubbleView(instrumentation.targetContext, onDismiss = { dismissed++ }) { opened++ }
            val reply = PetBubble(
                "id", "done", "Done", null, "chat", "host", 1_000,
                detail = (1..18).joinToString("\n") { "Line $it of reply" },
            )
            view.bind(reply)
            view.measureCard()
            view.layout(0, 0, view.measuredWidth, view.measuredHeight)
            val detail = view.getChildAt(1) as TextView
            fun gesture(dx: Float, dy: Float = 0f, cancel: Boolean = false) {
                val now = SystemClock.uptimeMillis()
                for (step in 0..4) {
                    val action = when (step) {
                        0 -> MotionEvent.ACTION_DOWN
                        4 -> if (cancel) MotionEvent.ACTION_CANCEL else MotionEvent.ACTION_UP
                        else -> MotionEvent.ACTION_MOVE
                    }
                    val x = detail.left + detail.width * (0.65f + step * dx / 4)
                    val y = detail.top + detail.height * (0.85f + step * dy / 4)
                    val event = MotionEvent.obtain(now, now + step * 30L, action, x, y, 0)
                    try {
                        view.dispatchTouchEvent(event)
                    } finally {
                        event.recycle()
                    }
                }
            }
            gesture(0f)
            gesture(-0.1f)
            gesture(0.3f)
            gesture(-0.6f, cancel = true)
            gesture(-0.3f, -0.75f)
            scrolled = detail.scrollY > 0
            beforeSwipe = dismissed
            gesture(-0.6f)
            afterSwipe = dismissed
            accessible = detail.performAccessibilityAction(AccessibilityNodeInfo.ACTION_DISMISS, null)
            view.bind(reply.copy(detail = null, ask = PetAsk("approval", null, PetAsk.APPROVAL, "Confirm", true, emptyList())))
            requestDismissed = detail.performAccessibilityAction(AccessibilityNodeInfo.ACTION_DISMISS, null)
        }
        assertTrue(scrolled)
        assertEquals(0, opened)
        assertEquals(0, beforeSwipe)
        assertEquals(1, afterSwipe)
        assertTrue(accessible)
        assertFalse(requestDismissed)
        assertEquals(2, dismissed)
    }

    private fun drag(companion: Boolean, direction: Int, steps: List<Int> = (0..6).toList()) {
        var drop = WindowPos(0, 0)
        var speed: Float? = null
        var starts = 0
        var pokes = 0
        instrumentation.runOnMainSync {
            val context = instrumentation.targetContext
            val view = PetView(context, object : PetView.Listener {
                override fun onDragStart() { starts++ }
                override fun onDrag(dx: Int, dy: Int) { drop = WindowPos(dx, dy) }
                override fun onDragEnd(velocityX: Float) { speed = velocityX }
                override fun onDragCancel() {}
                override fun onPoke(leftHalf: Boolean, x: Float, y: Float) { pokes++ }
                override fun onTap(leftHalf: Boolean) {}
                override fun onLongPress(rawX: Float?, rawY: Float?) {}
                override fun onMenuMove(rawX: Float, rawY: Float) {}
                override fun onMenuEnd(rawX: Float, rawY: Float, cancelled: Boolean) {}
                override fun onShownChanged(shown: Boolean) {}
                override fun onBlendEnd() {}
            })
            if (companion) view.setCompanion(View(context), CompanionFloatGeometry(320, 320))
            val down = SystemClock.uptimeMillis()
            for ((index, step) in steps.withIndex()) {
                val action = when (index) {
                    0 -> MotionEvent.ACTION_DOWN
                    steps.lastIndex -> MotionEvent.ACTION_UP
                    else -> MotionEvent.ACTION_MOVE
                }
                val raw = 500f + direction * step * 40f
                // The window catches up after an animation. The finger still moves forward
                // on screen, while its position within the moving view heads the other way.
                val local = 160f + direction * (3 - step) * 28f
                val event = MotionEvent.obtain(down, down + index * 12L, action, raw, 120f + step * 8, 0)
                try {
                    event.offsetLocation(local - raw, 0f)
                    view.onTouchEvent(event)
                    assertEquals(local, event.x, 0.01f)
                } finally {
                    event.recycle()
                }
            }
        }
        if (steps.last() == 0) {
            assertEquals(1, pokes)
            assertEquals(0, starts)
            assertNull(speed)
            return
        }
        assertEquals(0, pokes)
        assertEquals(1, starts)
        assertEquals("release speed $speed", WindowPos(direction * 240, 48), drop)
        assertNotNull(speed)
        if (steps.size == 7) {
            assertTrue("fling followed the moving window ($speed)", direction * speed!! >= EdgeSnap.FLING_PX_PER_S)
        }
    }
}
