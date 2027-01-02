package io.github.ccch1mneyyy.dsh_app.phone.a11y

import org.junit.Assert.*
import org.junit.Test

class WindowContentTest {
    private val frame = Box(0, 0, 400, 800)

    @Test fun chromeAloneRetriesThePrimaryDisplayWithoutDroppingOccludersOrTakingAnotherDisplay() {
        data class W(val id: Int, val display: Int, val app: Boolean)
        val chrome = W(1, 0, false)
        val app = W(2, 0, true)
        val virtual = W(3, 7, true)
        fun read(windows: List<W>?, retry: () -> List<W>?) =
            WindowContent.mainWindows(windows, { it.display == 0 }, W::app, W::id, retry)

        assertEquals(listOf(app), read(listOf(virtual, app)) { error("Already has the app") })
        assertEquals(listOf(chrome, app), read(listOf(chrome, virtual)) { listOf(virtual, chrome, app) })
        assertEquals(listOf(chrome), read(listOf(chrome)) { listOf(app) })
        assertEquals(listOf(app), read(emptyList()) { listOf(app, virtual) })
        assertEquals(emptyList<W>(), read(null) { listOf(virtual) })
        assertNull(read(null) { null })
    }

    @Test fun aStandaloneRootRequiresItsOwnActiveAppWindowOnTheMainDisplay() {
        assertTrue(WindowContent.activeMainApp(8, 8, main = true, app = true, active = true))
        assertFalse(WindowContent.activeMainApp(8, 7, true, true, true))
        assertFalse(WindowContent.activeMainApp(-1, -1, true, true, true))
        assertFalse(WindowContent.activeMainApp(8, 8, false, true, true))
        assertFalse(WindowContent.activeMainApp(8, 8, true, false, true))
        assertFalse(WindowContent.activeMainApp(8, 8, true, true, false))
    }

    @Test fun emptyShellsAreUnreadableAtAnyWindowSizeOrDepth() {
        for (bounds in listOf(frame, Box(0, 0, 400, 350), Box(40, 100, 360, 500))) {
            val leaf = UiNode(className = "android.view.View", bounds = bounds)
            val shell = UiNode(className = "android.widget.FrameLayout", bounds = bounds, children = listOf(
                UiNode(className = "android.widget.LinearLayout", bounds = bounds, children = listOf(leaf)),
            ))
            assertFalse(WindowContent.usable(leaf))
            assertFalse(WindowContent.usable(shell))
        }
        assertFalse(WindowContent.usable(null))
        assertFalse(WindowContent.usable(UiNode(className = "android.widget.TextView", bounds = frame)))
    }

    @Test fun usefulDescendantsAreNotEmptyShells() {
        val leaves = listOf(
            UiNode(text = "Ready", bounds = frame),
            UiNode(hint = "Search", bounds = frame),
            UiNode(clickable = true, bounds = frame),
            UiNode(editable = true, bounds = frame),
            UiNode(scrollable = true, bounds = frame),
        )
        for (leaf in leaves) {
            assertTrue(WindowContent.usable(UiNode(className = "android.widget.FrameLayout", bounds = frame, children = listOf(leaf))))
        }
    }

    @Test fun textPoorCanvasStillSupportsTheImageWorkflow() {
        for (cls in listOf("android.view.SurfaceView", "android.view.TextureView", "example.app.ChartCanvas")) {
            val root = UiNode(className = "android.widget.FrameLayout", bounds = frame, children = listOf(UiNode(className = cls, bounds = frame)))
            assertTrue(cls, WindowContent.usable(root))
            val windows = listOf(UiWindow(1, WindowKind.APP, "example.app", null, frame, root))
            val screen = ScreenFormat.format(ScreenInput("s1", "Example", "example.app", 400, 800, false, windows))
            assertTrue(screen.elements.isEmpty())
            assertTrue(screen.text.contains(ScreenFormat.POOR_TREE_NOTE))
            assertFalse(WindowContent.unavailable(false, false, windows))
            assertTrue(WindowContent.readIssue(null, null, windows) == null)
        }
    }

    @Test fun aMissingRootAnEmptyLayoutAndNoWindowGiveDistinctEvidence() {
        val missingRoot = WindowContent.readIssue("Demo", null, emptyList())!!
        val emptyLayout = WindowContent.readIssue(null, "", emptyList())!!
        val noWindow = WindowContent.readIssue(null, null, emptyList())!!
        assertTrue(missingRoot.second.contains("Demo") && missingRoot.second.contains("根节点"))
        assertTrue(emptyLayout.second.contains("节点") && emptyLayout.second.contains("有效内容"))
        assertTrue(noWindow.second.contains("前台窗口"))
        for ((_, text) in listOf(missingRoot, emptyLayout, noWindow)) {
            assertFalse(text.contains("安全窗口") || text.contains("禁止截图"))
        }
    }

    @Test fun hiddenAndUnreadableBothBlockBlindActions() {
        val windows = listOf(UiWindow(1, WindowKind.APP, "example.app", null, frame, UiNode(bounds = frame)))
        assertTrue(WindowContent.unavailable(true, false, windows))
        assertTrue(WindowContent.unavailable(false, true, windows))
        assertTrue(WindowContent.unavailable(false, false, emptyList()))
        assertFalse(WindowContent.unavailable(false, false, windows))
    }

    @Test fun readableDialogSurvivesAMissingLowerRootButCoordinatesAreNotReusable() {
        val dialogBounds = Box(40, 200, 360, 500)
        val dialog = UiWindow(2, WindowKind.APP, "example.app", "Dialog", dialogBounds,
            UiNode(bounds = dialogBounds, children = listOf(UiNode(text = "Continue", clickable = true, bounds = Box(80, 350, 320, 420)))))
        val readablePrefix = listOf(dialog)
        val gap = WindowContent.rootGap(readablePrefix)
        assertEquals(WindowContent.RootGap.PARTIAL, gap)
        val unavailable = WindowContent.unavailable(gap == WindowContent.RootGap.FRONT, false, readablePrefix)
        assertFalse(unavailable)
        val screen = ScreenFormat.format(ScreenInput("s1", "Example", "example.app", 400, 800, false, readablePrefix))
        assertTrue(screen.text.contains("Continue"))
        assertEquals(ScreenFormat.index(readablePrefix).single().fingerprint, screen.element(1)!!.fingerprint)
        val keys = ScreenFormat.observationKeys(readablePrefix)
        val complete = ScreenObservation("example.app", readablePrefix, frame, false, false, false, keys)
        val partial = ScreenObservation("example.app", readablePrefix, frame, false, unavailable, gap == WindowContent.RootGap.PARTIAL, keys)
        assertFalse(partial.reusableCoordinates(complete))
        assertFalse(partial.comparableTo(complete))
        assertEquals(ScreenVerdict.UNVERIFIABLE, ScreenVerdict.note(partial.comparableTo(complete), partial.changedFrom(complete), null, true))
        assertEquals(WindowContent.RootGap.FRONT, WindowContent.rootGap(emptyList()))
        assertTrue(WindowContent.unavailable(true, false, emptyList()))
    }

    @Test fun keyboardUsesTheEntireEnumerationNotTheContentWindowPrefix() {
        val app = 1
        val ime = 2
        assertEquals(true, WindowContent.keyboardShown(listOf(app, app, app, app, ime), ime))
        assertEquals(true, WindowContent.keyboardShown(listOf(ime, app), ime))
        assertEquals(false, WindowContent.keyboardShown(listOf(app), ime))
        assertNull(WindowContent.keyboardShown(null, ime))
        assertNull(WindowContent.keyboardShown(emptyList(), ime))
    }

    @Test fun screenshotTimestampUsesUptimeMillisecondsNotNanosecondsOrElapsedRealtime() {
        val wall = 1_800_000_000_000L
        val uptime = 123_456_789L
        assertEquals(wall - 250L, ScreenshotClock.wallTime(uptime - 250L, uptime, wall))
        assertEquals(wall, ScreenshotClock.wallTime(uptime, uptime, wall))
    }
}
