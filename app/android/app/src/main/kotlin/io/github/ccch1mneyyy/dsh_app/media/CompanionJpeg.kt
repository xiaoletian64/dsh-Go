package io.github.ccch1mneyyy.dsh_app.media

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import java.io.ByteArrayOutputStream
import kotlin.math.roundToInt
import kotlin.math.sqrt

/** The encoded image normally fits. A smaller model budget may need a lower
 * resolution. Use the same approved frame throughout, never another capture. */
internal fun companionJpeg(bytes: ByteArray, width: Int, height: Int, maxBytes: Int,
                           original: Bitmap? = null): Map<String, Any>? {
    fun picture(data: ByteArray, w: Int, h: Int) =
        mapOf("bytes" to data, "width" to w, "height" to h, "mime_type" to "image/jpeg")
    if (bytes.isEmpty() || maxBytes < 1) return null
    if (bytes.size <= maxBytes) return picture(bytes, width, height)
    val source = original ?: BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: return null
    try {
        val edge = maxOf(width, height)
        var side = edge
        var size = bytes.size
        while (side > 1) {
            side = maxOf(1, (side * minOf(0.8, sqrt(maxBytes.toDouble() / size) * 0.95)).toInt())
            val scale = side.toDouble() / edge
            val w = maxOf(1, (width * scale).roundToInt())
            val h = maxOf(1, (height * scale).roundToInt())
            val scaled = Bitmap.createScaledBitmap(source, w, h, true)
            try {
                val out = ByteArrayOutputStream()
                if (!scaled.compress(Bitmap.CompressFormat.JPEG, 80, out)) return null
                size = out.size()
                if (size <= maxBytes) return picture(out.toByteArray(), w, h)
            } finally {
                scaled.recycle()
            }
        }
        return null
    } finally {
        if (original == null) source.recycle()
    }
}
