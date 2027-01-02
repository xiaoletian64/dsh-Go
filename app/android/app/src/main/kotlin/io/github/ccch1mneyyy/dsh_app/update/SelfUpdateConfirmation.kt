package io.github.ccch1mneyyy.dsh_app.update

import android.app.Activity
import android.os.Handler
import android.widget.Button
import io.github.ccch1mneyyy.dsh_app.i18n.AppStrings
import io.github.ccch1mneyyy.dsh_app.prompt.PromptDialog
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit

/** A foreground, one-attempt native confirmation; never inherits phone-task waivers. */
internal class SelfUpdateConfirmation(
    private val main: Handler,
    private val activity: () -> Activity?,
) {
    private class Request(val host: Activity, val answer: CompletableFuture<Boolean>) {
        var dialog: PromptDialog? = null
    }
    // Only the main thread owns the visible request.
    private var visible: Request? = null

    /** [detail] is what exactly gets installed, in small print under [message]. */
    fun ask(
        title: Int, message: String, positive: Int, detail: String? = null, allowed: () -> Boolean = { true },
    ): Boolean {
        val answer = CompletableFuture<Boolean>()
        var request: Request? = null
        main.post {
            val host = activity()
            if (answer.isDone || !allowed() || visible != null || host == null || host.isFinishing ||
                host.isDestroyed || !host.hasWindowFocus()) {
                answer.complete(false)
                return@post
            }
            val current = Request(host, answer)
            request = current
            visible = current
            try {
                val dialog = PromptDialog(host)
                current.dialog = dialog
                dialog.setOnCancelListener {
                    answer.complete(false)
                    // Answered: a next question needn't wait for this card to fade.
                    if (visible === current) visible = null
                }
                dialog.setOnDismissListener {
                    answer.complete(false)
                    if (visible === current) visible = null
                }
                val confirm = Button(host)
                confirm.setOnClickListener {
                    val valid = allowed() && visible === current && activity() === host &&
                        !host.isFinishing && !host.isDestroyed
                    answer.complete(valid)
                    if (visible === current) visible = null
                    dialog.answered = true
                    dialog.dismiss()
                }
                dialog.ask(
                    title = AppStrings.get(host, title),
                    body = message,
                    confirm = confirm,
                    confirmLabel = AppStrings.get(host, positive),
                    cancelLabel = AppStrings.context(host).getString(android.R.string.cancel),
                    detail = detail,
                )
            } catch (_: RuntimeException) {
                if (visible === current) visible = null
                answer.complete(false)
            }
        }
        return try {
            answer.get(90, TimeUnit.SECONDS) && allowed() && request?.let {
                activity() === it.host && !it.host.isFinishing && !it.host.isDestroyed
            } == true
        } catch (_: Exception) {
            false
        } finally {
            answer.complete(false)
            main.post {
                val current = request
                if (current != null && visible === current) {
                    visible = null
                    current.dialog?.dismiss()
                }
            }
        }
    }

    fun cancelPending() {
        main.post {
            val current = visible ?: return@post
            visible = null
            current.answer.complete(false)
            current.dialog?.dismiss()
        }
    }
}
