package io.github.ccch1mneyyy.dsh_app.phone.a11y

import org.junit.Assert.assertEquals
import org.junit.Test

class ActionCursorTest {
    @Test fun holdsUntilReleaseAndFadesWithoutOvershooting() {
        val hold = ActionCursor(24, 55, 800)
        assertEquals(hold.x, hold.endX)
        assertEquals(hold.y, hold.endY)
        assertEquals(1f, hold.fade(800))
        assertEquals(.5f, hold.fade(960))
        assertEquals(0f, hold.fade(1400))
        val swipe = ActionCursor(100, 200, 400, 320, 20)
        assertEquals(0f, swipe.progress(0))
        assertEquals(.5f, swipe.progress(200))
        assertEquals(1f, swipe.progress(401))
    }
}
