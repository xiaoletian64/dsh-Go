package io.github.ccch1mneyyy.dsh_app.files.saf

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.github.ccch1mneyyy.dsh_app.files.GuestFiles
import io.github.ccch1mneyyy.dsh_app.runtime.RuntimeController
import kotlin.concurrent.thread

/** The maintenance session that opened the picker owns the export, including across rotation. */
internal class HomeBackup(private val app: Context) : PluginRegistry.ActivityResultListener {
    private class Request(val archive: SafHomeArchive, val dshOnly: Boolean, val reply: MethodChannel.Result)
    private var pending: Request? = null

    fun choose(activity: Activity?, dshOnly: Boolean, reply: MethodChannel.Result) {
        val controller = RuntimeController.get(app)
        if (activity == null || pending != null || !controller.isRootfsSafeForMaintenance()) {
            return reply.error("home_backup_unavailable", null, null)
        }
        val root = GuestFiles.rootfs(app)
        val archive = SafHomeArchive(
            SafPathResolver(root, OsSafPosix(root)), SafSharePrefs.get(app).state, controller::isRootfsSafeForMaintenance,
        )
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/zip"
            putExtra(Intent.EXTRA_TITLE, if (dshOnly) "DSH-Go-dsh.zip" else "DSH-Go-home.zip")
        }
        pending = Request(archive, dshOnly, reply)
        try {
            activity.startActivityForResult(intent, REQUEST)
        } catch (_: Exception) {
            pending = null
            reply.error("home_backup_unavailable", null, null)
        }
    }

    fun cancelPicker() {
        pending?.reply?.success(null)
        pending = null
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST) return false
        val request = pending ?: return false
        pending = null
        val uri = data?.data
        when {
            resultCode != Activity.RESULT_OK -> request.reply.success(null)
            uri == null || uri.scheme != "content" -> request.reply.error("home_backup_unavailable", null, null)
            // The output must not become part of its own input.
            uri.authority == SafSharePrefs.authority(app) -> request.reply.error("home_backup_destination", null, null)
            else -> thread(name = "dsh-home-backup") {
                val result = runCatching {
                    request.archive.write(request.dshOnly) { requireNotNull(app.contentResolver.openOutputStream(uri)) }
                }
                Handler(Looper.getMainLooper()).post {
                    result.fold(
                        { request.reply.success(mapOf("files" to it.files, "skipped" to it.skipped)) },
                        { request.reply.error("home_backup_failed", null, null) },
                    )
                }
            }
        }
        return true
    }

    private companion object { const val REQUEST = 0x5da }
}
