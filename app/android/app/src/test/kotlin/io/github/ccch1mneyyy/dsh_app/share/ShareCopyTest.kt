package io.github.ccch1mneyyy.dsh_app.share

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.nio.file.Files
import org.junit.Assert.*
import org.junit.Test

class ShareCopyTest {
    private fun withTarget(block: (File) -> Unit) {
        val slot = Files.createTempDirectory("share").toFile()
        try {
            block(File(slot, "note.png"))
        } finally {
            slot.deleteRecursively()
        }
    }

    @Test fun originalImageCanBeInspectedAndKeptAfterOnlyOneProviderOpen() = withTarget { target ->
        val png = byteArrayOf(1, 2, 3)
        var opened = false
        val copy = copySharedFile(target, 3, prepare = { cached ->
            assertArrayEquals(png, cached.readBytes())
            assertArrayEquals(png, cached.readBytes())
            null // The image already fits.
        }) {
            check(!opened)
            opened = true
            png.inputStream()
        }
        assertEquals(SharedCopy(target, resized = false), copy)
        assertArrayEquals(png, target.readBytes())
        assertEquals(listOf(target), target.parentFile!!.listFiles()!!.toList())
    }

    @Test fun resizedImageKeepsItsOriginalNameAndRemovesTheIntermediateFile() = withTarget { target ->
        val copy = copySharedFile(target, 30, prepare = { cached ->
            assertNotEquals(target, cached)
            target.writeText("resized")
            target
        }) { "original".byteInputStream() }
        assertEquals(SharedCopy(target, resized = true), copy)
        assertEquals("resized", target.readText())
        assertEquals(listOf(target), target.parentFile!!.listFiles()!!.toList())
    }

    @Test fun refusesOversizeInputAndDiscardsAnInterruptedCopy() = withTarget { target ->
        val tooLarge = copySharedFile(target, 2, prepare = { error("oversize input") }) {
            byteArrayOf(1, 2, 3).inputStream()
        }
        assertNull(tooLarge)
        try {
            copySharedFile(target, 3) {
                object : InputStream() {
                    override fun read(): Int = throw IOException("closed")
                }
            }
            fail("read error lost")
        } catch (_: IOException) {}
        assertTrue(target.parentFile!!.listFiles()!!.isEmpty())
    }
}
