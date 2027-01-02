package io.github.ccch1mneyyy.dsh_app.files

import android.content.ClipData
import android.content.ComponentName
import android.content.Intent
import android.content.pm.ResolveInfo
import android.net.Uri
import android.provider.MediaStore

/** Android may reserve implicit IMAGE_CAPTURE for the system camera. A camera app
 * can still handle a package-scoped capture, even when that camera is disabled. */
@Suppress("DEPRECATION")
internal fun cameraCaptureFallback(capture: Intent, query: (Intent) -> List<ResolveInfo>): Intent? {
    if (capture.action != MediaStore.ACTION_IMAGE_CAPTURE || capture.component != null || capture.`package` != null) return null
    val output = capture.getParcelableExtra<Uri>(MediaStore.EXTRA_OUTPUT) ?: return null
    // A failed start can deliver RESULT_CANCELED before the fallback returns.
    // Choose before dispatch, so the caller gets exactly one result.
    if (query(capture).isNotEmpty()) return null
    val choices = query(Intent(MediaStore.INTENT_ACTION_STILL_IMAGE_CAMERA))
        .map { it.activityInfo.packageName }
        .distinct()
        .mapNotNull { pkg ->
            val request = Intent(capture).setPackage(pkg)
            val target = query(request).firstOrNull { it.activityInfo.exported }?.activityInfo ?: return@mapNotNull null
            request.component = ComponentName(pkg, target.name)
            // The implicit query used by image_picker couldn't see this handler.
            // Grant only the chosen activity temporary access to its output.
            request.clipData = ClipData.newRawUri(null, output)
            request.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        }
    return when (choices.size) {
        0 -> null
        1 -> choices.single()
        else -> Intent.createChooser(choices.first(), null)
            .putExtra(Intent.EXTRA_ALTERNATE_INTENTS, choices.drop(1).toTypedArray())
    }
}
