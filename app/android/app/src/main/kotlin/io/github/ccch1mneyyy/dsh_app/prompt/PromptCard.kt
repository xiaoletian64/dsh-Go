package io.github.ccch1mneyyy.dsh_app.prompt

import android.content.Context
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.os.Build
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import io.github.ccch1mneyyy.dsh_app.phone.a11y.OverlayPalette

/**
 * The look of every native question: the same card as Flutter's ConfirmDialog. Drawing only; who may
 * press a button, and when, stays with the caller's own button.
 */
internal class PromptCard(private val ctx: Context) {
    enum class Tone { PRIMARY, DANGER, QUIET }

    private val dark = ctx.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK ==
        Configuration.UI_MODE_NIGHT_YES
    private val colors = if (dark) OverlayPalette.DARK else OverlayPalette.LIGHT
    private val ground = if (dark) 0xFF232730.toInt() else 0xFFFBFCFF.toInt()
    private val quiet = if (dark) 0x1AE6E9F0 else 0x0F1E232E
    private val medium = Typeface.create("sans-serif-medium", Typeface.NORMAL)

    /** The card with its [title], which stays put while the rest scrolls. */
    fun frame(title: String): LinearLayout = column().apply {
        setPadding(dp(20), dp(24), dp(20), dp(20))
        background = GradientDrawable().apply { setColor(ground); cornerRadius = dp(28).toFloat() }
        addView(text(title, 17f, colors.ink).apply {
            typeface = medium
            gravity = Gravity.CENTER_HORIZONTAL
            if (Build.VERSION.SDK_INT >= 28) isAccessibilityHeading = true
        }, below(0))
    }

    /** A sentence sits in the middle; a request of several lines reads from the start. */
    fun body(words: String): TextView = text(words, 15f, colors.muted).apply {
        setLineSpacing(0f, 1.2f)
        gravity = if ('\n' in words) Gravity.START else Gravity.CENTER_HORIZONTAL
    }

    fun note(words: String = ""): TextView = text(words, 12f, colors.faint).apply {
        gravity = Gravity.CENTER_HORIZONTAL
    }

    fun <T : TextView> style(button: T, label: String, tone: Tone): T = button.apply {
        text = label
        textSize = 15f
        typeface = medium
        gravity = Gravity.CENTER
        setTextColor(when (tone) {
            Tone.PRIMARY -> colors.onAccent
            Tone.DANGER -> if (dark) 0xFF1F0808.toInt() else Color.WHITE
            Tone.QUIET -> colors.ink
        })
        minimumHeight = dp(48)
        setPadding(dp(12), dp(10), dp(12), dp(10))
        // Its own opaque mask: masked by the quiet fill, the ripple would be as faint as that is.
        background = RippleDrawable(ColorStateList.valueOf(colors.ripple), key(when (tone) {
            Tone.PRIMARY -> colors.accent
            Tone.DANGER -> colors.danger
            Tone.QUIET -> quiet
        }), key(Color.WHITE))
    }

    private fun key(color: Int) = GradientDrawable().apply { setColor(color); cornerRadius = dp(14).toFloat() }

    /** The main button first: two short ones share a row with it on the right, the rest stack under it. */
    fun buttons(list: List<View>): View = Buttons(ctx, dp(10)).apply { list.forEach { addView(it) } }

    fun column() = LinearLayout(ctx).apply { orientation = LinearLayout.VERTICAL }

    fun below(top: Int) = LinearLayout.LayoutParams(
        LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT,
    ).apply { topMargin = dp(top) }

    /** [content] scrolls once it is taller than most of the screen (landscape, large text). */
    fun scroll(content: View): View {
        val max = (ctx.resources.displayMetrics.heightPixels * 0.72).toInt().coerceAtLeast(dp(80))
        return object : ScrollView(ctx) {
            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                val limit = if (MeasureSpec.getMode(heightMeasureSpec) == MeasureSpec.UNSPECIFIED) max
                    else minOf(max, MeasureSpec.getSize(heightMeasureSpec))
                super.onMeasure(widthMeasureSpec, MeasureSpec.makeMeasureSpec(limit, MeasureSpec.AT_MOST))
            }
        }.apply { addView(content) }
    }

    fun dp(value: Int) = (ctx.resources.displayMetrics.density * value).toInt()

    private fun text(words: String, size: Float, color: Int) = TextView(ctx).apply {
        text = words
        textSize = size
        setTextColor(color)
    }

    private class Buttons(ctx: Context, private val gap: Int) : ViewGroup(ctx) {
        private var row = false

        override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
            val width = MeasureSpec.getSize(widthMeasureSpec)
            val half = (width - gap) / 2
            val free = MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED)
            val all = (0 until childCount).map { getChildAt(it) }
            row = all.size == 2 && all.all { it.measure(free, free); it.measuredWidth <= half }
            val each = MeasureSpec.makeMeasureSpec(if (row) half else width, MeasureSpec.EXACTLY)
            all.forEach { it.measure(each, free) }
            val height = if (row) all.maxOf { it.measuredHeight }
                else all.sumOf { it.measuredHeight } + gap * (all.size - 1).coerceAtLeast(0)
            setMeasuredDimension(width, height)
        }

        override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
            if (row) {
                val (main, other) = getChildAt(0) to getChildAt(1)
                other.layout(0, 0, other.measuredWidth, other.measuredHeight)
                main.layout(width - main.measuredWidth, 0, width, main.measuredHeight)
                return
            }
            var y = 0
            for (i in 0 until childCount) {
                val child = getChildAt(i)
                child.layout(0, y, child.measuredWidth, y + child.measuredHeight)
                y += child.measuredHeight + gap
            }
        }
    }

    companion object {
        /** A prompt can come up under a finger: until this long after it shows, a tap is not an answer. */
        const val ARM_DELAY_MS = 600L
    }
}
