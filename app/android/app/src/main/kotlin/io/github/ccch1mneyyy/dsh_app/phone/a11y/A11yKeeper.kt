package io.github.ccch1mneyyy.dsh_app.phone.a11y

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import io.github.ccch1mneyyy.dsh_app.phone.PhoneControl

/**
 * 自动恢复无障碍. With phone control switched on in DSH Go and WRITE_SECURE_SETTINGS granted
 * (`pm grant` from a computer or a root shell, or the one tap through the privileged channel), it
 * adds [PhoneA11yService] only if missing. Never remove an existing entry to force a rebind:
 * an interrupted write-back would leave the service disabled. Android owns the global switch.
 *
 * Checked when [PhoneControl] comes up (the app's start), after an update ([Receiver]), when a
 * task starts or needs the main screen, and on [PhoneControl]'s 2-second tick.
 */
object A11yKeeper {
    private const val TAG = "DshA11yKeeper"

    private var plan: KeeperPlan? = null

    fun granted(context: Context): Boolean =
        context.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED

    /** True when a caller needing the main screen should briefly wait for Android to bind. */
    @Synchronized
    fun check(context: Context): Boolean {
        val app = context.applicationContext
        val plan = plan ?: KeeperPlan(app.packageName, PhoneA11yService::class.java.name).also { plan = it }
        val on = PhoneControl.keeperEnabled(app)
        val connected = PhoneA11yService.isConnected()
        val granted = on && !connected && granted(app)
        return try {
            val list = if (granted) read(app) else null
            when (plan.next(on, granted, list, connected, SystemClock.elapsedRealtime())) {
                KeeperPlan.Step.NONE -> false
                KeeperPlan.Step.WAIT -> true
                KeeperPlan.Step.ADD -> addIfAllowed(app, plan)
            }
        } catch (e: Exception) {
            Log.w(TAG, "restore failed", e)
            false
        }
    }

    /** Merge the latest list and check consent in the same short section as a master change. */
    private fun addIfAllowed(app: Context, plan: KeeperPlan): Boolean =
        synchronized(PhoneControl.keeperSwitchLock) {
            if (!PhoneControl.keeperEnabled(app) || !granted(app) || PhoneA11yService.isConnected()) return@synchronized false
            plan.ensureListed(read(app)) { updated ->
                if (Settings.Secure.putString(app.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES, updated))
                    read(app) else null
            }.also { listed ->
                if (!listed) Log.w(TAG, "accessibility service absent after restore for current user")
            }
        }

    private fun read(app: Context): String? =
        Settings.Secure.getString(app.contentResolver, Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES)

    /** MY_PACKAGE_REPLACED: the updated app starts here, and may start without its service. */
    class Receiver : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action != Intent.ACTION_MY_PACKAGE_REPLACED) return
            val pending = goAsync()
            Thread({
                try {
                    check(context)
                } finally {
                    pending.finish()
                }
            }, "dsh-a11y-keeper").start()
        }
    }
}

/**
 * The keeper's decisions, apart from Android so they are unit-tested. ENABLED_ACCESSIBILITY_SERVICES
 * is `pkg/cls` or `pkg/.Short` entries joined by ':'; edits touch only ours and keep every other
 * entry as it was.
 */
class KeeperPlan(private val pkg: String, private val cls: String) {
    enum class Step { NONE, ADD, WAIT }

    private val me = "$pkg/$cls"
    private var unboundSince = NEVER
    private var heldSince = NEVER
    private var writes = 0
    private var nextAt = 0L

    /**
     * What to do at [now]: [on] — phone control is switched on in DSH Go; [granted] —
     * WRITE_SECURE_SETTINGS is held; [list] — the setting as read; [connected] — our service is bound.
     */
    fun next(on: Boolean, granted: Boolean, list: String?, connected: Boolean, now: Long): Step {
        if (!on) {
            unboundSince = NEVER
            heldSince = NEVER
            writes = 0
            nextAt = 0L
            return Step.NONE
        }
        if (connected) {
            unboundSince = NEVER
            if (heldSince == NEVER) heldSince = now
            // Held a while: whatever took it away before was not a fight, start the backoff over.
            if (now - heldSince >= STABLE_MS) {
                writes = 0
                nextAt = 0L
            }
            return Step.NONE
        }
        heldSince = NEVER
        if (!granted) {
            unboundSince = NEVER
            return Step.NONE
        }
        if (listed(list)) {
            if (unboundSince == NEVER) unboundSince = now
            // Once binding stalls, surface the disconnected status without delaying each task.
            return if (now - unboundSince < UNBOUND_MS) Step.WAIT else Step.NONE
        }
        unboundSince = NEVER
        if (now < nextAt) return Step.NONE
        writes = (writes + 1).coerceAtMost(8)
        nextAt = now + backoff(writes)
        return Step.ADD
    }

    fun listed(list: String?): Boolean = list.orEmpty().split(':').any(::ours)

    /** A settings provider may accept a write but omit the service in this Android profile. */
    fun ensureListed(list: String?, writeAndRead: (String) -> String?): Boolean {
        val updated = withMe(list)
        return updated == list || listed(writeAndRead(updated))
    }

    /** [list] with ours at the end (unchanged when it is there already). */
    fun withMe(list: String?): String = when {
        listed(list) -> list.orEmpty()
        list.isNullOrEmpty() -> me
        else -> "$list:$me"
    }

    private fun ours(entry: String): Boolean {
        val e = entry.trim()
        val slash = e.indexOf('/')
        if (slash <= 0 || e.substring(0, slash) != pkg) return false
        val c = e.substring(slash + 1)
        return c == cls || (c.startsWith('.') && pkg + c == cls)
    }

    companion object {
        private const val NEVER = Long.MIN_VALUE

        /** Allow a recent binding a short grace period before reporting the disconnection. */
        const val UNBOUND_MS = 10_000L

        /** Bound this long: the next loss starts the backoff over. */
        const val STABLE_MS = 60_000L

        private const val FIRST_WAIT_MS = 5_000L
        private const val MAX_WAIT_MS = 10 * 60_000L

        /** After the [n]th write in a row: 5 s, 10 s, 20 s … at most 10 minutes. */
        fun backoff(n: Int): Long = minOf(FIRST_WAIT_MS shl (n - 1).coerceIn(0, 7), MAX_WAIT_MS)
    }
}
