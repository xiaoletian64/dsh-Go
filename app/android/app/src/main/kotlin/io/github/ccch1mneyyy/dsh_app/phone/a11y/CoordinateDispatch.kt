package io.github.ccch1mneyyy.dsh_app.phone.a11y

import io.github.ccch1mneyyy.dsh_app.phone.ActionDeadline
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.LockSupport

/** The actual one-shot coordinate start posted to main. Never waits or calls Binder under its lock. */
internal class CoordinateDispatch(
    private val caller: Thread,
    private val current: () -> Boolean,
    private val admission: ((() -> Boolean) -> Boolean),
    private val deadline: ActionDeadline? = null,
    private val revalidate: () -> Boolean = { true },
    private val dispatch: () -> Boolean,
) : Runnable {
    private enum class Phase { QUEUED, CLAIMED, CANCELLED, FINISHED }
    private val lock = Any()
    private var phase = Phase.QUEUED
    private val done = CountDownLatch(1)
    @Volatile private var sent = false

    override fun run() {
        // A content or window event may require a fresh tree, outside Tasks/ticket locks.
        if (synchronized(lock) { phase != Phase.QUEUED || caller.isInterrupted }) { cancelQueued(); return }
        val ready = try { revalidate() } catch (_: Throwable) { false }
        if (!ready) { cancelQueued(); return }
        // admission owns the original Tasks lock; claim only reads memory and owns this ticket.
        val claimed = try { admission {
            synchronized(lock) {
                if (phase != Phase.QUEUED || caller.isInterrupted || !current()) false
                else { phase = Phase.CLAIMED; true }
            }
        }
        } catch (_: Throwable) { cancelQueued(); return }
        if (!claimed) { cancelQueued(); return }
        try { sent = deadline?.permits() != false && dispatch() } catch (_: Throwable) { sent = false }
        finally { synchronized(lock) { phase = Phase.FINISHED }; done.countDown(); LockSupport.unpark(caller) }
    }

    fun cancelQueued(): Boolean = synchronized(lock) {
        if (phase != Phase.QUEUED) return false
        phase = Phase.CANCELLED; done.countDown(); LockSupport.unpark(caller); true
    }

    /** Once claimed, drain this same start body; interruption never re-posts or cancels half a start. */
    fun awaitStart(timeoutMs: Long): Boolean {
        var interrupted = false
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs)
        try {
            while (done.count != 0L) {
                if (Thread.currentThread().isInterrupted) {
                    // park does NOT clear the interrupt bit. First seal QUEUED under the
                    // same lock as claim, then clear it only to drain an already-claimed body.
                    cancelQueued()
                    interrupted = true
                    Thread.interrupted()
                }
                if (done.count == 0L) break
                val remaining = deadline - System.nanoTime()
                if (remaining <= 0L) {
                    cancelQueued()
                    if (done.count != 0L) LockSupport.park(this) // CLAIMED: the original body must finish.
                } else LockSupport.parkNanos(this, remaining)
            }
            return sent
        } finally {
            cancelQueued() // A reused worker cannot reactivate a late queued Runnable.
            if (interrupted) Thread.currentThread().interrupt()
        }
    }
}

/** A rejected admission never reached the physical send and must not claim a partial effect. */
internal fun coordinateFailureMessage(attempted: Boolean): String = if (attempted)
    "系统未确认手势完成；可能已产生部分效果，请先读屏，不要直接重试。" // l10n:keep agent gesture result
else "没有发出手势，请重新读屏（带截图）后再试。" // l10n:keep agent gesture result

/** The window list is topmost first. A split pane beside another app is not an obstruction. */
internal fun coordinateChangeMessage(windows: List<UiWindow>, ownPackage: String, x: Int, y: Int,
                                     previous: ScreenObservation, current: ScreenObservation): String {
    val before = previous.screen
    val after = current.screen
    if (before.width != after.width || before.height != after.height) {
        return "屏幕尺寸已从 ${before.width}×${before.height} 变为 ${after.width}×${after.height}，没有点击。请用 screen(image:true) 获取新坐标。" // l10n:keep agent screen result
    }
    val top = windows.firstOrNull { it.bounds.contains(x, y) }
    if (top?.packageName == ownPackage && windows.any {
            it.kind == WindowKind.APP && !it.packageName.isNullOrBlank() && it.packageName != ownPackage && it.bounds.contains(x, y)
        }) {
        return "截图目标被 DSH 窗口遮挡，没有点击。请移开窗口后重新看屏幕。" // l10n:keep agent screen result
    }
    if (previous.packageName != null && current.packageName != null && previous.packageName != current.packageName) {
        return "前台应用已切换，没有点击。请用 screen(image:true) 重新核对目标应用，不要沿用旧坐标。" // l10n:keep agent screen result
    }
    if (current.incomplete || previous.incomplete) {
        val source = if (current.incomplete) "本次" else "上次" // l10n:keep agent screen result
        return "${source}读屏不完整，没有发出坐标手势。请稍后用 screen(image:true) 重新核对，仍不完整时用 handoff。" // l10n:keep agent screen result
    }
    return "截图目标附近或当前应用已变化，没有点击。等滚动或动画稳定后用 screen(image:true) 重新核对，不要沿用旧坐标。" // l10n:keep agent screen result
}
