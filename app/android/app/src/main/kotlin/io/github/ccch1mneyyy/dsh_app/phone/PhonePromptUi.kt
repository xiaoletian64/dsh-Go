package io.github.ccch1mneyyy.dsh_app.phone

import android.app.Activity
import android.content.Context
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityManager
import android.view.accessibility.AccessibilityNodeInfo
import android.widget.TextView
import io.github.ccch1mneyyy.dsh_app.R
import io.github.ccch1mneyyy.dsh_app.i18n.AppStrings
import io.github.ccch1mneyyy.dsh_app.phone.a11y.injectGuard
import io.github.ccch1mneyyy.dsh_app.prompt.PromptCard
import io.github.ccch1mneyyy.dsh_app.prompt.PromptDialog

/** Fixed application chrome; request text is never parsed as markup, links or actions. */
internal object PhonePromptUi {
    fun title(ctx: Context, kind: PromptKind): String = AppStrings.get(ctx, when (kind) {
        PromptKind.APPROVAL -> R.string.phone_prompt_approval_title
        PromptKind.REVIEW -> R.string.phone_prompt_review_title
        PromptKind.NATIVE_CONFIRM -> R.string.phone_prompt_native_title
        PromptKind.HANDOFF -> R.string.phone_prompt_handoff_title
    })

    /** The card's title: a handoff behind a hard rule names the rule (「密码和验证码需要你来输入」). */
    fun title(ctx: Context, content: PromptContent): String =
        content.cause?.let { "DSH Go · " + handoffCause(ctx, it) } ?: title(ctx, content.kind)

    fun handoffCause(ctx: Context, cause: HandoffCause): String = AppStrings.get(ctx, when (cause) {
        HandoffCause.SECRET -> R.string.overlay_handoff_secret
        HandoffCause.SYSTEM -> R.string.overlay_handoff_system
        HandoffCause.DENY_LIST -> R.string.overlay_handoff_deny_list
    })

    fun label(ctx: Context, choice: PromptChoice): String = AppStrings.get(ctx, when (choice) {
        PromptChoice.ALLOW_ONCE -> R.string.phone_prompt_allow_once
        PromptChoice.ALLOW_APP -> R.string.phone_prompt_allow_app
        PromptChoice.ALLOW_VISUAL -> R.string.phone_prompt_allow_visual
        PromptChoice.REJECT -> R.string.phone_prompt_reject
        PromptChoice.OPEN -> R.string.phone_prompt_open
        PromptChoice.LATER -> R.string.phone_prompt_later
        PromptChoice.STOP -> R.string.phone_prompt_stop
        PromptChoice.CONTINUE -> R.string.phone_prompt_continue
    })

    /** [onAnswer] runs when a button is pressed, before the request ends and takes the card down. */
    fun card(ctx: Context, p: PromptPresentation, onAnswer: () -> Unit = {}, onFold: (Boolean) -> Unit = {}): View {
        val look = PromptCard(ctx)
        val main = Handler(Looper.getMainLooper())
        // Keep attribution outside the scroll area, including short landscape windows/large text.
        val card = look.frame(title(ctx, p.ticket.content))
        card.filterTouchesWhenObscured = true
        val content = look.column()
        content.addView(look.body(p.ticket.content.text), look.below(8))
        val time = look.note()
        content.addView(time, look.below(12))
        val tick = object : Runnable {
            override fun run() {
                if (!p.live) return
                time.text = AppStrings.get(ctx, R.string.phone_prompt_remaining, ((p.ticket.remainingMs + 999) / 1000).toInt())
                main.postDelayed(this, 500)
            }
        }
        tick.run()
        p.ticket.onFinished { main.removeCallbacks(tick) }
        val armedAt = SystemClock.elapsedRealtime() + PromptCard.ARM_DELAY_MS
        p.ticket.content.takeover?.let { takeover ->
            content.addView(takeOverButton(ctx, p, takeover, armedAt, main, look), look.below(20))
        }
        val answers = p.choices.mapIndexed { index, choice ->
            val tone = if (index == 0) PromptCard.Tone.PRIMARY else PromptCard.Tone.QUIET
            look.style(PromptButton(ctx, armedAt) { p.live }, label(ctx, choice), tone).apply {
                setOnClickListener { onAnswer(); p.choose(choice) }
            }
        }
        // A manual step may need the very area covered by the prompt. Keep Stop outside the
        // scrollable details; folding neither answers nor replaces the pending handoff.
        val outside = if (p.canFoldHandoff) answers.filterIndexed { i, _ -> p.choices[i] == PromptChoice.STOP } else emptyList()
        content.addView(look.buttons(answers - outside.toSet()),
            look.below(if (p.ticket.content.takeover == null) 20 else 10))
        val details = look.scroll(content)
        // Only the details give way when the window is short: the keys under them keep their height.
        card.addView(details, look.below(0).apply { weight = 1f })
        if (p.canFoldHandoff) {
            val toggle = look.style(PromptButton(ctx, armedAt) { p.live },
                AppStrings.get(ctx, R.string.overlay_collapse), PromptCard.Tone.QUIET)
            toggle.setOnClickListener {
                p.toggleHandoff()
                details.visibility = if (p.handoffFolded) View.GONE else View.VISIBLE
                toggle.text = AppStrings.get(ctx, if (p.handoffFolded) R.string.overlay_expand else R.string.overlay_collapse)
                onFold(p.handoffFolded)
            }
            card.addView(look.buttons(listOf(toggle) + outside), look.below(10))
        }
        return card
    }

    fun showDialog(activity: Activity, p: PromptPresentation): (() -> Unit)? {
        if (!p.live || activity.isFinishing || activity.isDestroyed || !AppVisibility.isResumed(activity)) return null
        val dialog = PromptDialog(activity)
        val handoff = p.ticket.content.kind == PromptKind.HANDOFF
        return try {
            dialog.setOnCancelListener { p.dismiss() }
            dialog.window?.apply {
                addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                // The fallback is modal. Keep a handoff clear of the chat composer
                // and ask the system to hide the keyboard left open by that chat.
                if (handoff) {
                    setGravity(Gravity.TOP or Gravity.CENTER_HORIZONTAL)
                    setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN)
                }
            }
            // A handoff is a step under way, done beside this card: a tap there must not end it.
            dialog.present(card(activity, p, onAnswer = { dialog.answered = true }), maxWidthDp = 472, outsideCancels = !handoff)
            if (!p.markShown()) { dialog.dismiss(); null } else ({ runCatching { dialog.dismiss() } })
        } catch (_: Exception) {
            runCatching { dialog.dismiss() }
            null
        }
    }

    /**
     * 在主屏接手: moves the app kept on the background screen to the main screen. The card stays,
     * so Continue still ends the handoff; the button reports the move and then steps aside.
     */
    private fun takeOverButton(ctx: Context, p: PromptPresentation, takeover: HandoffTakeover, armedAt: Long, main: Handler,
                               look: PromptCard): View {
        val idle = AppStrings.get(ctx, R.string.overlay_take_over)
        lateinit var button: PromptButton
        fun ready() { button.text = idle; button.isEnabled = true; button.alpha = 1f }
        fun answered(reply: Map<String, Any?>?) {
            if (!p.live) return
            when (reply?.get("state")) {
                "moved" -> {
                    val pkg = (reply?.get("packageName") as? String)?.takeIf { reply?.get("foregroundConfirmed") == true }
                    button.text = if (pkg == null) AppStrings.get(ctx, R.string.overlay_took_over_unconfirmed)
                        else AppStrings.get(ctx, R.string.overlay_took_over, PhoneControl.peek()?.label(pkg) ?: pkg)
                    button.isEnabled = false; button.alpha = 0.7f
                }
                // An earlier request is still moving it; let that one finish before offering again.
                "pending" -> main.postDelayed({ if (p.live) ready() }, 3_000)
                else -> { ready(); button.text = AppStrings.get(ctx, R.string.overlay_take_over_failed) }
            }
        }
        button = look.style(PromptButton(ctx, armedAt) { p.live && !p.handoffFolded }, idle, PromptCard.Tone.QUIET).apply {
            setOnClickListener {
                val control = PhoneControl.peek()
                if (!isEnabled || control == null) return@setOnClickListener
                isEnabled = false; alpha = 0.55f
                text = AppStrings.get(ctx, R.string.overlay_taking_over)
                // The move waits for the task's own lane; keep it off the main thread.
                Thread({
                    try { control.takeOverBackgroundTask(takeover.owner.taskId, takeover) { reply -> main.post { answered(reply) } } }
                    catch (_: Exception) { main.post { answered(null) } }
                }, "dsh-take-over").apply { isDaemon = true }.start()
            }
        }
        return button
    }

    /** Same injected/obscured-input boundary as ControlOverlay, also used by the Activity fallback. */
    internal class PromptButton(ctx: Context, private val armedAt: Long, private val live: () -> Boolean) : TextView(ctx) {
        private val a11y = ctx.getSystemService(AccessibilityManager::class.java)
        private var rejected = false
        init { filterTouchesWhenObscured = true; isClickable = true; isFocusable = true; gravity = Gravity.CENTER }

        override fun dispatchTouchEvent(event: MotionEvent): Boolean {
            if (event.actionMasked == MotionEvent.ACTION_DOWN) {
                rejected = !PromptInputPolicy.allows(SystemClock.elapsedRealtime(), armedAt, live(), injectGuard.active(),
                    event.flags and (MotionEvent.FLAG_WINDOW_IS_OBSCURED or MotionEvent.FLAG_WINDOW_IS_PARTIALLY_OBSCURED) != 0)
            }
            if (rejected) {
                if (event.actionMasked == MotionEvent.ACTION_UP || event.actionMasked == MotionEvent.ACTION_CANCEL) isPressed = false
                return true
            }
            return super.dispatchTouchEvent(event)
        }

        override fun performClick(): Boolean {
            if (!PromptInputPolicy.allows(SystemClock.elapsedRealtime(), armedAt, live(), injectGuard.active(), false)) return false
            return super.performClick()
        }

        override fun performAccessibilityAction(action: Int, arguments: Bundle?): Boolean {
            if ((action == AccessibilityNodeInfo.ACTION_CLICK || action == AccessibilityNodeInfo.ACTION_LONG_CLICK) &&
                (!live() || SystemClock.elapsedRealtime() < armedAt || injectGuard.active() || !a11y.isTouchExplorationEnabled)) return false
            return super.performAccessibilityAction(action, arguments)
        }
    }
}
