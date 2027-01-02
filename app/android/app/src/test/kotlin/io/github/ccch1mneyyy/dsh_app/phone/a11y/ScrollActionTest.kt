package io.github.ccch1mneyyy.dsh_app.phone.a11y

import android.view.accessibility.AccessibilityNodeInfo
import io.github.ccch1mneyyy.dsh_app.phone.PhoneAction.Direction
import org.junit.Assert.*
import org.junit.Test

class ScrollActionTest {
    @Test fun genericActionsDoNotProveTheNodeScrollsVertically() {
        val generic = Scroll.FORWARD or Scroll.BACKWARD
        for (horizontal in listOf(false, true)) {
            assertNull(scrollAction(generic, horizontal, Direction.DOWN))
            assertNull(scrollAction(generic, horizontal, Direction.UP))
        }
    }

    @Test fun explicitDirectionWinsAndKnownCarouselsKeepTheirPagingActions() {
        val generic = Scroll.FORWARD or Scroll.BACKWARD
        assertEquals(android.R.id.accessibilityActionScrollDown, scrollAction(generic or Scroll.DOWN, false, Direction.DOWN))
        assertEquals(android.R.id.accessibilityActionScrollUp, scrollAction(generic or Scroll.UP, false, Direction.UP))
        assertEquals(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD, scrollAction(generic, true, Direction.RIGHT))
        assertEquals(AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD, scrollAction(generic, true, Direction.LEFT))
        assertNull(scrollAction(generic, false, Direction.RIGHT))
    }
}
