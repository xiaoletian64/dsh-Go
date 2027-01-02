package io.github.ccch1mneyyy.dsh_app.phone.a11y

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** The 悬浮条 settings: defaults and the 30–100 % range (the overlay applies whatever this gives). */
class OverlayPrefsTest {
    @Test fun defaultsKeepTheIslandAsLeftAndFadeTheBallTo70Percent() {
        // 闲置时自动收起 is off unless the person turns it on: the island folds into the ball only by hand.
        val p = OverlayPrefs()
        assertEquals(0.7f, p.idleOpacity)
        assertFalse(p.autoFold)
        assertTrue(p.edgeGlow)
        assertTrue(p.systemIsland)
        assertEquals(
            mapOf("idleOpacity" to 0.7f.toDouble(), "autoCollapse" to false, "edgeGlow" to true,
                "systemIsland" to true, "glowOnActionOnly" to false, "actionCursor" to false),
            p.toMap(),
        )
        assertTrue(p.copy(actionCursor = true).toMap()["actionCursor"] as Boolean)
        assertTrue(p.copy(autoFold = true).toMap()["autoCollapse"] as Boolean)
        assertFalse(p.copy(edgeGlow = false).toMap()["edgeGlow"] as Boolean)
        assertFalse(p.copy(systemIsland = false).toMap()["systemIsland"] as Boolean)
    }

    @Test fun actionOnlyGlowFollowsTheExecutingCallAndRespectsTheMainSwitch() {
        val normal = OverlayPrefs()
        assertTrue(normal.showEdgeGlow(executing = false, paused = false, waiting = false))
        assertTrue(normal.showEdgeGlow(executing = true, paused = true, waiting = true))
        val only = normal.copy(glowOnActionOnly = true)
        assertEquals(true, only.toMap()["glowOnActionOnly"])
        assertFalse(only.showEdgeGlow(executing = false, paused = false, waiting = false))
        assertTrue(only.showEdgeGlow(executing = true, paused = false, waiting = false))
        assertFalse(only.showEdgeGlow(executing = true, paused = true, waiting = false))
        assertFalse(only.showEdgeGlow(executing = true, paused = false, waiting = true))
        assertFalse(only.copy(edgeGlow = false).showEdgeGlow(executing = true, paused = false, waiting = false))
    }

    @Test fun opacityStaysWithin30And100Percent() {
        assertEquals(0.3f, OverlayPrefs.clampOpacity(0.05f))
        assertEquals(1f, OverlayPrefs.clampOpacity(1.4f))
        assertEquals(0.55f, OverlayPrefs.clampOpacity(0.55f))
        // Whole percents.
        assertEquals(0.67f, OverlayPrefs.clampOpacity(0.6666f))
        assertEquals(OverlayPrefs.DEFAULT_OPACITY, OverlayPrefs.clampOpacity(Float.NaN))
    }
}
