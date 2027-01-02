package io.github.ccch1mneyyy.dsh_app.prompt

import android.animation.Animator
import android.animation.AnimatorSet
import android.animation.ObjectAnimator
import android.animation.PropertyValuesHolder
import android.animation.TimeInterpolator
import android.animation.ValueAnimator
import android.app.Activity
import android.app.Dialog
import android.view.View
import android.view.Window
import android.view.WindowManager
import android.view.animation.AccelerateInterpolator
import android.view.animation.DecelerateInterpolator
import android.widget.Button
import android.widget.FrameLayout
import android.widget.TextView
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * The window of a [PromptCard]: it springs in with its scrim, and once the person has answered it
 * shrinks away. Main thread only.
 *
 * The exit only plays for an answer ([answered], or [cancel]: back, a tap beside the card, 取消). A
 * [dismiss] for any other reason (timeout, revoked, Activity gone) closes at once. Callers hand out
 * their result before dismissing, so nothing waits for the exit.
 */
internal class PromptDialog(private val host: Activity) : Dialog(host) {
    /** Set by a button before its caller dismisses. */
    var answered = false

    private var card: View? = null
    private var entrance: Animator? = null
    private var dim: ValueAnimator? = null
    private var dimmed = 0f
    private var leaving = false

    private val hostGone = object : View.OnAttachStateChangeListener {
        override fun onViewAttachedToWindow(v: View) = Unit
        override fun onViewDetachedFromWindow(v: View) = close()
    }

    /** Back cancels, and so does a tap beside the card where [outsideCancels]. */
    fun present(card: View, maxWidthDp: Int, outsideCancels: Boolean = true) {
        this.card = card
        requestWindowFeature(Window.FEATURE_NO_TITLE)
        val metrics = card.resources.displayMetrics
        // The spring goes a hair past full size: room for it inside the window.
        val room = (4 * metrics.density).toInt()
        setContentView(FrameLayout(context).apply {
            clipToPadding = false
            setPadding(room, room, room, room)
            addView(card, FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT))
        })
        setCanceledOnTouchOutside(false)
        val animated = ValueAnimator.areAnimatorsEnabled()
        window?.apply {
            setBackgroundDrawableResource(android.R.color.transparent)
            setWindowAnimations(0)
            addFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
            val width = minOf(metrics.widthPixels - (24 * metrics.density).toInt(), (maxWidthDp * metrics.density).toInt())
            setLayout(width + 2 * room, WindowManager.LayoutParams.WRAP_CONTENT)
        }
        setDim(if (animated) 0f else DIM)
        show()
        if (animated) {
            entrance = enter(card)
            dimTo(DIM, FADE_IN_MS, DecelerateInterpolator())
        }
        if (outsideCancels) card.postDelayed({ setCanceledOnTouchOutside(true) }, PromptCard.ARM_DELAY_MS)
    }

    /**
     * One question with [confirm] (the caller's button, with its own listener) and 取消. The cancel
     * button, back and a tap beside the card all end in the cancel listener. [detail] is small print
     * for checking, such as a hash.
     */
    fun ask(
        title: String, body: String, confirm: TextView, confirmLabel: String, cancelLabel: String, detail: String? = null,
    ) {
        val look = PromptCard(host)
        val card = look.frame(title)
        val content = look.column()
        content.addView(look.body(body), look.below(8))
        if (detail != null) content.addView(look.note(detail), look.below(12))
        val no = look.style(Button(host), cancelLabel, PromptCard.Tone.QUIET)
        no.setOnClickListener { cancel() }
        content.addView(
            look.buttons(listOf(look.style(confirm, confirmLabel, PromptCard.Tone.PRIMARY), no)),
            look.below(20),
        )
        card.addView(look.scroll(content), look.below(0))
        // Read out by TalkBack as the window's name; not drawn.
        setTitle(title)
        present(card, maxWidthDp = 320)
    }

    override fun cancel() {
        answered = true
        // Sends the cancel message, then calls dismiss().
        super.cancel()
    }

    override fun dismiss() {
        if (leaving) return
        val card = card
        if (!answered || card == null || !isShowing || !ValueAnimator.areAnimatorsEnabled()) {
            close()
            return
        }
        leaving = true
        // What is behind takes over already: the fading card neither keeps the focus nor eats a tap.
        window?.addFlags(
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,
        )
        host.window.decorView.addOnAttachStateChangeListener(hostGone)
        entrance?.cancel()
        dimTo(0f, EXIT_MS, AccelerateInterpolator())
        card.animate().scaleX(EXIT_SCALE).scaleY(EXIT_SCALE).alpha(0f)
            .setDuration(EXIT_MS).setInterpolator(AccelerateInterpolator()).withEndAction { close() }.start()
    }

    private fun close() {
        host.window.decorView.removeOnAttachStateChangeListener(hostGone)
        entrance?.cancel()
        dim?.cancel()
        // A cancelled ViewPropertyAnimator drops its end action.
        card?.animate()?.cancel()
        super.dismiss()
    }

    private fun setDim(amount: Float) {
        dimmed = amount
        window?.setDimAmount(amount)
    }

    private fun dimTo(amount: Float, millis: Long, curve: TimeInterpolator) {
        dim?.cancel()
        dim = ValueAnimator.ofFloat(dimmed, amount).apply {
            duration = millis
            interpolator = curve
            addUpdateListener { setDim(it.animatedValue as Float) }
            start()
        }
    }

    companion object {
        private const val DIM = 0.4f
        private const val ENTER_MS = 360L
        private const val FADE_IN_MS = 150L
        private const val EXIT_MS = 160L
        private const val ENTER_SCALE = 0.88f
        private const val EXIT_SCALE = 0.94f

        /** Springs [card] up to its size, fading in apart from that: a spring would overshoot the alpha. */
        fun enter(card: View): Animator? {
            if (!ValueAnimator.areAnimatorsEnabled()) return null
            val grow = ObjectAnimator.ofPropertyValuesHolder(
                card,
                PropertyValuesHolder.ofFloat(View.SCALE_X, ENTER_SCALE, 1f),
                PropertyValuesHolder.ofFloat(View.SCALE_Y, ENTER_SCALE, 1f),
            ).apply { duration = ENTER_MS; interpolator = Spring }
            val fade = ObjectAnimator.ofFloat(card, View.ALPHA, 0f, 1f)
                .apply { duration = FADE_IN_MS; interpolator = DecelerateInterpolator() }
            card.alpha = 0f
            card.scaleX = ENTER_SCALE
            card.scaleY = ENTER_SCALE
            return AnimatorSet().apply { playTogether(grow, fade); start() }
        }

        /** A damped spring over 0..1: damping ratio 0.75, so it passes 1 once, by 3%, and settles. */
        private object Spring : TimeInterpolator {
            private const val RATIO = 0.75f
            private const val OMEGA = 8f
            private val omegaD = OMEGA * sqrt(1 - RATIO * RATIO)

            override fun getInterpolation(t: Float): Float = if (t >= 1f) 1f else
                1f - exp(-RATIO * OMEGA * t) * (cos(omegaD * t) + RATIO * OMEGA / omegaD * sin(omegaD * t))
        }
    }
}
