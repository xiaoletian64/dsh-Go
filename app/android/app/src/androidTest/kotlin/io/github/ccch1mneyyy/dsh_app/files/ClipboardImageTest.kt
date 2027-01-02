package io.github.ccch1mneyyy.dsh_app.files

import android.content.ClipData
import android.net.Uri
import android.test.AndroidTestCase
import android.util.Base64
import androidx.core.content.FileProvider
import java.io.File

@Suppress("DEPRECATION")
class ClipboardImageTest : AndroidTestCase() {
    fun testImageGrantIsBoundedAndCanExpire() {
        val png = Base64.decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAYAAACp8Z5+AAAAEklEQVR4nGPwTt/yHxkzkC4AAAPnJlH/osXzAAAAAElFTkSuQmCC",
            Base64.DEFAULT,
        )
        val directory = File(context.cacheDir, "artifacts").apply { mkdirs() }
        val file = File.createTempFile("paste", ".png", directory)
        val resolver = context.contentResolver
        try {
            file.writeBytes(png)
            val uri = FileProvider.getUriForFile(context, context.packageName + ".files", file)
            val clip = ClipData.newUri(resolver, "screenshot", uri)
            assertTrue(png.contentEquals(readClipboardImage(resolver, clip, png.size)))
            try {
                readClipboardImage(resolver, clip, png.size - 1)
                fail("oversized image was accepted")
            } catch (_: ClipboardImageTooLarge) {
            }
            assertNull(readClipboardImage(resolver, ClipData.newRawUri("text", uri), png.size))
            assertTrue(file.delete())
            assertNull(readClipboardImage(resolver, clip, png.size))
        } finally {
            file.delete()
        }
    }

    fun testTextPathsAndWebLinksAreNotOpened() {
        val resolver = context.contentResolver
        assertNull(readClipboardImage(resolver, ClipData.newPlainText("path", "content://files/a.png"), 32))
        for (source in listOf("file:///data/local/tmp/test.png", "https://example.invalid/a.png")) {
            val clip = ClipData("link", arrayOf("image/png"), ClipData.Item(Uri.parse(source)))
            assertNull(readClipboardImage(resolver, clip, 32))
        }
    }
}
