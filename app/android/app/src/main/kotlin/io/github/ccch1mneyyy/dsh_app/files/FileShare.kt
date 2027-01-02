package io.github.ccch1mneyyy.dsh_app.files

import android.content.Intent

/**
 * Keep the chooser in our task so share_plus gets the selection result. Only
 * the file or log recipient goes to another task: a receiver can push its own
 * contact picker and home screen, then clear the history underneath them.
 */
@Suppress("DEPRECATION")
internal fun separateShareRecipientTask(chooser: Intent) {
    if (chooser.action != Intent.ACTION_CHOOSER) return
    val target = chooser.getParcelableExtra<Intent>(Intent.EXTRA_INTENT) ?: return
    val file = (target.action == Intent.ACTION_SEND || target.action == Intent.ACTION_SEND_MULTIPLE) &&
        target.hasExtra(Intent.EXTRA_STREAM)
    // LogActions supplies a subject. Ordinary text selections do not.
    val log = target.action == Intent.ACTION_SEND && target.type == "text/plain" &&
        target.hasExtra(Intent.EXTRA_SUBJECT) && target.hasExtra(Intent.EXTRA_TEXT)
    if (file || log) target.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
}
