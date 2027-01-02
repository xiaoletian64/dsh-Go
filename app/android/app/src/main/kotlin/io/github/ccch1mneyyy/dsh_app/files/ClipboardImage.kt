package io.github.ccch1mneyyy.dsh_app.files

import android.content.ClipData
import android.content.ContentResolver
import java.io.ByteArrayOutputStream
import java.io.FileNotFoundException
import java.io.IOException

internal class ClipboardImageTooLarge : IOException("clipboard image too large")

/** Only follow a provider's image grant. A copied path, URL or text is never opened.
 * Dart determines the actual image type from the returned bytes. */
internal fun readClipboardImage(resolver: ContentResolver, clip: ClipData, maxBytes: Int): ByteArray? {
    if (!clip.description.hasMimeType("image/*")) return null
    val uri = clip.getItemAt(0).uri ?: return null
    if (uri.scheme != ContentResolver.SCHEME_CONTENT) return null
    val stream = try {
        resolver.openInputStream(uri)
    } catch (_: FileNotFoundException) {
        // A transient screenshot may already have expired.
        return null
    }
    return stream?.use { input ->
        val bytes = ByteArrayOutputStream()
        val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            if (bytes.size() + count > maxBytes) throw ClipboardImageTooLarge()
            bytes.write(buffer, 0, count)
        }
        bytes.toByteArray()
    }
}
