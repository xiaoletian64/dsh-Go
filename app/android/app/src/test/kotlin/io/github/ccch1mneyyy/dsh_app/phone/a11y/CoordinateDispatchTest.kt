package io.github.ccch1mneyyy.dsh_app.phone.a11y

import io.github.ccch1mneyyy.dsh_app.phone.PhoneTasks
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

class CoordinateDispatchTest {
    private fun observation(width: Int = 400, height: Int = 800, pkg: String? = "other") =
        ScreenObservation(pkg, emptyList(), Box(0, 0, width, height), false, false, false, emptyList())

    @Test fun rejectedCoordinatesReportSizeOrForegroundChangesWithoutDisclosingTheApp() {
        fun change(current: ScreenObservation): String {
            val previous = observation()
            assertFalse(current.reusableCoordinates(previous, 60, 80))
            return coordinateChangeMessage(emptyList(), "own", 60, 80, previous, current)
        }
        val rotated = change(observation(width = 800, height = 400))
        assertTrue(rotated.contains("400×800"))
        assertTrue(rotated.contains("800×400"))
        assertTrue(rotated.contains("screen(image:true)"))
        val switched = change(observation(pkg = "private-marker"))
        assertTrue(switched.contains("前台应用已切换"))
        assertFalse(switched.contains("private-marker"))
        assertFalse(change(observation(pkg = null)).contains("前台应用已切换"))
    }

    @Test fun ownWindowHintRequiresAnAppUnderneathTheActualTap() {
        val small = UiWindow(1, WindowKind.APP, "own", null, Box(10, 20, 100, 120), null)
        val app = UiWindow(2, WindowKind.APP, "other", null, Box(0, 0, 400, 800), null)
        val unknown = UiWindow(3, WindowKind.APP, null, null, small.bounds, null)
        fun hint(vararg windows: UiWindow, x: Int = 60) =
            coordinateChangeMessage(windows.toList(), "own", x, 80, observation(), observation(pkg = "own")).contains("DSH")
        assertTrue(hint(small, app))
        assertFalse(hint(small, app, x = 100))
        assertFalse(hint(app, small))
        assertFalse(hint(unknown, small, app))
        assertFalse(hint(small, unknown))
        assertFalse(hint(small))
    }

    @Test fun changedScreenshotTargetCallsForAFreshObservationAfterScrollingStops() {
        val message = coordinateChangeMessage(emptyList(), "own", 60, 80, observation(), observation())
        assertTrue(message.contains("没有点击"))
        assertTrue(message.contains("稳定"))
        assertTrue(message.contains("screen(image:true)"))
    }

    @Test fun queuedTimeoutSealsTheOriginalTicketAgainstLateMainAndThreadReuse() {
        val sent = AtomicInteger()
        val ticket = CoordinateDispatch(Thread.currentThread(), { true }, { it() }) { sent.incrementAndGet(); true }
        assertFalse(ticket.awaitStart(0))
        ticket.run(); ticket.run()
        assertEquals(0, sent.get())
    }

    @Test fun originalCallerInterruptionAndChangedPublishedDriverBothRefuseMainStart() {
        val hold = Any(); val ready = CountDownLatch(1)
        val caller = Thread {
            Thread.currentThread().interrupt(); ready.countDown()
            synchronized(hold) { } // Alive and interrupted until the test completes the main start.
        }
        var sent = 0
        synchronized(hold) {
            caller.start(); assertTrue(ready.await(5, TimeUnit.SECONDS))
            val interrupted = CoordinateDispatch(caller, { true }, { it() }) { sent++; true }
            assertFalse(Thread.currentThread().isInterrupted) // Main's interrupt bit is unrelated.
            interrupted.run(); assertFalse(interrupted.awaitStart(0))
        }
        caller.join(5_000)
        val replaced = CoordinateDispatch(Thread.currentThread(), { false }, { it() }) { sent++; true }
        replaced.run(); assertFalse(replaced.awaitStart(0)); assertEquals(0, sent)
    }

    @Test fun interruptedWaitSealsBeforeClearingTheWorkerFlagAndLateMainCannotSend() {
        val value = AtomicReference<CoordinateDispatch>(); val restored = AtomicBoolean()
        val sent = AtomicInteger(); val pool = Executors.newSingleThreadExecutor()
        try {
            pool.submit {
                val ticket = CoordinateDispatch(Thread.currentThread(), { true }, { it() }) { sent.incrementAndGet(); true }
                value.set(ticket)
                Thread.currentThread().interrupt()
                assertFalse(ticket.awaitStart(10_000))
                restored.set(Thread.currentThread().isInterrupted)
                Thread.interrupted() // Reuse the same caller after its completed invocation.
            }.get(5, TimeUnit.SECONDS)
            assertTrue(restored.get())
            value.get().run(); assertEquals(0, sent.get())
        } finally { pool.shutdownNow() }
    }

    @Test fun claimBeforeCancellationDrainsTheSameStartAndPreservesOriginalInterrupt() {
        val ready = CountDownLatch(1); val entered = CountDownLatch(1); val finish = CountDownLatch(1)
        val returned = CountDownLatch(1); val ticket = AtomicReference<CoordinateDispatch>()
        val sent = AtomicInteger(); val restored = AtomicBoolean(); val actualReply = AtomicBoolean()
        val caller = Thread {
            val value = CoordinateDispatch(Thread.currentThread(), { true }, { it() }) {
                sent.incrementAndGet(); entered.countDown(); check(finish.await(5, TimeUnit.SECONDS)); actualReply.set(true); true
            }
            ticket.set(value); ready.countDown()
            try { assertTrue(value.awaitStart(10_000)); assertTrue(actualReply.get()); restored.set(Thread.currentThread().isInterrupted) }
            finally { returned.countDown() }
        }
        val main = Executors.newSingleThreadExecutor()
        try {
            caller.start(); assertTrue(ready.await(5, TimeUnit.SECONDS))
            val job = main.submit { ticket.get().run() }
            assertTrue(entered.await(5, TimeUnit.SECONDS)); caller.interrupt()
            assertEquals(1L, returned.count) // No completion before original dispatch body returned.
            finish.countDown(); job.get(5, TimeUnit.SECONDS)
            assertTrue(returned.await(5, TimeUnit.SECONDS)); assertTrue(restored.get()); assertEquals(1, sent.get())
            ticket.get().run(); assertEquals(1, sent.get())
        } finally { finish.countDown(); caller.join(5_000); main.shutdownNow() }
    }

    @Test fun originalTasksCommitRejectsStopAndNeverHoldsTasksLockAcrossDispatch() {
        val tasks = PhoneTasks(); val owner = (tasks.begin() as PhoneTasks.Begin.Go).owner
        fun admit(claim: () -> Boolean): Boolean {
            var ok = false
            tasks.runIfCurrent(owner) { if (!tasks.isPaused) ok = claim() }
            return ok
        }
        val pool = Executors.newSingleThreadExecutor()
        try {
            var sent = 0
            val first = CoordinateDispatch(Thread.currentThread(), { true }, ::admit) {
                // If dispatch inherited Tasks.lock this other thread would block here.
                pool.submit { tasks.stop("during actual start") }.get(5, TimeUnit.SECONDS)
                sent++; true
            }
            first.run(); assertTrue(first.awaitStart(0)); assertEquals(1, sent)
            tasks.clearStop(); tasks.begin()
            val stale = CoordinateDispatch(Thread.currentThread(), { true }, ::admit) { sent++; true }
            stale.run(); assertFalse(stale.awaitStart(0)); assertEquals(1, sent)
        } finally { pool.shutdownNow() }
    }

    @Test fun windowTransitionAfterVerificationRefusesTheQueuedStartForKnownAndUnknownScopes() {
        val state = MainVisualState(Any())
        for ((window, pkg) in listOf(7 to "example.app", null to null)) {
            state.observed(window, pkg); state.publish("s1") // The screenshot the model saw.
            val transitions = state.transitions() // tapXY samples this before verifying.
            state.observed(window, pkg) // Verification capture: still the same window.
            val scope = state.scope("s1")
            var sent = 0
            fun start() = CoordinateDispatch(Thread.currentThread(), { state.isCurrent(scope, transitions) }, { it() }) { sent++; true }
            val unchanged = start(); unchanged.run(); assertTrue(unchanged.awaitStart(0))
            val queued = start()
            state.windowChanged() // The event is handled on main before the queued start runs.
            assertSame(scope, state.scope("s1")) // No capture ran: the cached scope alone would still pass.
            queued.run(); assertFalse(queued.awaitStart(0)); assertEquals(1, sent)
        }
    }

    @Test fun dispatchExceptionCompletesItsOneStartWithoutReplayOrCrashingMain() {
        var sent = 0
        val ticket = CoordinateDispatch(Thread.currentThread(), { true }, { it() }) { sent++; error("unknown dispatch result") }
        ticket.run(); assertFalse(ticket.awaitStart(0)); ticket.run(); assertEquals(1, sent)
    }

    @Test fun revalidationRunsOutsideTasksLockAndStopStillWinsAdmission() {
        val tasks = PhoneTasks(); val owner = (tasks.begin() as PhoneTasks.Begin.Go).owner
        val pool = Executors.newSingleThreadExecutor()
        val checked = AtomicBoolean(); var sent = 0
        try {
            val ticket = CoordinateDispatch(Thread.currentThread(), { true }, { claim ->
                var accepted = false
                tasks.runIfCurrent(owner) { if (!tasks.isPaused) accepted = claim() }
                accepted
            }, revalidate = {
                pool.submit { tasks.stop("during native read") }.get(5, TimeUnit.SECONDS)
                checked.set(true)
                true
            }) { sent++; true }
            ticket.run()
            // A swallowed get timeout must not look like a successful stop-at-admission check.
            assertTrue(checked.get()); assertFalse(ticket.awaitStart(0)); assertEquals(0, sent)
        } finally { pool.shutdownNow() }
    }

    @Test fun cancellationDuringNativeRevalidationCannotClaimOrReplay() {
        val entered = CountDownLatch(1); val finish = CountDownLatch(1)
        val completed = AtomicBoolean(); val reads = AtomicInteger(); var sent = 0
        val main = Executors.newSingleThreadExecutor()
        try {
            val ticket = CoordinateDispatch(Thread.currentThread(), { true }, { it() }, revalidate = {
                reads.incrementAndGet(); entered.countDown()
                check(finish.await(5, TimeUnit.SECONDS)); completed.set(true); true
            }) { sent++; true }
            val job = main.submit { ticket.run() }
            assertTrue(entered.await(5, TimeUnit.SECONDS))
            assertTrue(ticket.cancelQueued()); finish.countDown(); job.get(5, TimeUnit.SECONDS)
            assertTrue(completed.get()); assertFalse(ticket.awaitStart(0)); assertEquals(0, sent)
            ticket.run(); assertEquals(1, reads.get()); assertEquals(0, sent)
        } finally { finish.countDown(); main.shutdownNow() }
    }
}
