package io.github.ccch1mneyyy.dsh_app.phone.background

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

/** In-memory preview ownership. No Android objects or agent observation identifiers live here. */
internal class BackgroundPreviewState {
    data class RawFrame(val width: Int, val height: Int, val pixels: ByteArray)
    data class Frame(
        val width: Int, val height: Int, val pixels: IntArray, val jpeg: ByteArray,
        // An oversized HD frame can be sent at standard size. Compare future pixels at the sampled size.
        val sampled: PreviewSize = PreviewSize(width, height),
    )
    data class Snapshot(val generation: Long, val sequence: Long, val state: String,
        val reason: String? = null, val frame: Frame? = null, val pollIntervalMs: Long = INTERVAL_MS)
    class Ticket internal constructor(val readerEpoch: Long, val candidate: RawFrame?, val hd: Boolean)

    private var enabled = false
    private var blocked = false
    private var readerEpoch = 0L
    private var generation = 0L
    private var sequence = 0L
    private var snapshot = Snapshot(0, 0, "off")
    private var pending: Ticket? = null
    private var candidate: RawFrame? = null
    private var lastStarted: Long? = null
    private var lastPublished: Long? = null

    @Synchronized fun snapshot(): Snapshot = snapshot
    @Synchronized fun acceptsCandidate(): Boolean = enabled && !blocked

    @Synchronized fun configure(value: Boolean) {
        if (enabled == value) return
        enabled = value
        invalidate()
    }

    /** New display/task, off/on, or release: retire both work and visible content. */
    @Synchronized fun invalidate() {
        readerEpoch++
        generation++
        candidate = null
        blocked = false
        update(if (enabled) "waiting" else "off")
        // Keep the physical in-flight slot until its worker exits, even after cancellation.
    }

    /** Same display, new reader: retire work, retaining the visible frame and deduplication baseline. */
    @Synchronized fun readerChanged() {
        readerEpoch++
        candidate = null
        blocked = false
    }

    /** An Agent capture found no usable frame; an earlier picture must not mask that outcome. */
    @Synchronized fun observationUnavailable(reason: String?) {
        if (!enabled || blocked) return
        readerEpoch++ // Capture can fail before readerChanged; a late encoder must not restore its old frame.
        candidate = null
        update(if (reason == null) "waiting" else "unavailable", reason)
    }

    /** The caller has already checked the observation's explicit secure-window result. */
    @Synchronized fun captured(raw: RawFrame) {
        if (enabled && !blocked) candidate = raw
    }

    @Synchronized fun protect() {
        if (!enabled || blocked) return
        readerEpoch++
        generation++
        candidate = null
        blocked = true
        update("protected")
    }

    @Synchronized fun begin(now: Long, hd: Boolean = false): Ticket? {
        if (!enabled || blocked || pending != null || lastStarted?.let { now - it < INTERVAL_MS } == true ||
            lastPublished?.let { now - it < INTERVAL_MS } == true) return null
        lastStarted = now
        return Ticket(readerEpoch, candidate, hd).also { pending = it }
    }

    @Synchronized fun current(ticket: Ticket): Boolean = enabled && !blocked &&
        pending === ticket && ticket.readerEpoch == readerEpoch

    @Synchronized fun consumed(ticket: Ticket) {
        if (current(ticket)) candidate = null
    }

    @Synchronized fun changed(ticket: Ticket, pixels: IntArray, width: Int, height: Int): Boolean {
        if (!current(ticket)) return false
        val old = snapshot.frame
        return old == null || old.sampled.width != width || old.sampled.height != height || !old.pixels.contentEquals(pixels)
    }

    @Synchronized fun publish(ticket: Ticket, frame: Frame, now: Long) {
        if (current(ticket)) {
            // The next capture must start at least INTERVAL_MS after publication.
            // A fixed poll from the previous start misses that boundary by the
            // encode time and wastes every other poll even for a fast encoder.
            val elapsed = (now - checkNotNull(lastStarted)).coerceIn(0, INTERVAL_MS)
            lastPublished = now
            update("frame", frame = frame, pollIntervalMs = INTERVAL_MS + elapsed)
        }
    }

    @Synchronized fun unavailable(ticket: Ticket, reason: String) {
        if (current(ticket)) update("unavailable", reason)
    }

    @Synchronized fun finish(ticket: Ticket) {
        if (pending === ticket) pending = null
    }

    private fun update(state: String, reason: String? = null, frame: Frame? = null,
        pollIntervalMs: Long = INTERVAL_MS) {
        if (snapshot.generation == generation && snapshot.state == state &&
            snapshot.reason == reason && snapshot.frame === frame) return
        sequence++
        snapshot = Snapshot(generation, sequence, state, reason, frame, pollIntervalMs)
    }

    companion object {
        const val INTERVAL_MS = 200L
        const val MAX_BYTES = 128 * 1024
    }
}

internal data class PreviewSize(val width: Int, val height: Int) {
    companion object {
        fun fit(width: Int, height: Int, hd: Boolean = false): PreviewSize {
            val scale = minOf(1f, (if (hd) 540f else 360f) / minOf(width, height),
                (if (hd) 1200f else 800f) / maxOf(width, height))
            return PreviewSize((width * scale).toInt().coerceAtLeast(1), (height * scale).toInt().coerceAtLeast(1))
        }
    }
}

/** A tightly packed RGBA plane can be copied straight to the Bitmap while the Image is open. */
internal fun previewRgba(buffer: ByteBuffer, rowStride: Int, width: Int, height: Int): ByteBuffer {
    val rowBytes = width * 4
    val source = buffer.duplicate()
    source.position(0)
    if (rowStride == rowBytes) {
        source.limit(rowBytes * height)
        return source
    }
    val packed = ByteBuffer.allocate(rowBytes * height)
    for (row in 0 until height) {
        val start = row * rowStride
        source.limit(start + rowBytes)
        source.position(start)
        packed.put(source)
    }
    packed.flip()
    return packed
}

internal inline fun previewFrame(sampled: PreviewSize, standard: PreviewSize, pixels: IntArray,
                                 encode: (PreviewSize) -> ByteArray?): BackgroundPreviewState.Frame? {
    var size = sampled
    var bytes = encode(size)
    if (bytes == null && size != standard) {
        size = standard
        bytes = encode(size)
    }
    return bytes?.let { BackgroundPreviewState.Frame(size.width, size.height, pixels, it, sampled) }
}

private val hdQualities = intArrayOf(80, 65)
private val standardQualities = intArrayOf(80, 65, 45)

/** Keep text sharp at the ordinary screenshot quality when it fits the existing IPC budget. */
internal inline fun previewJpeg(hd: Boolean = false, encode: (Int, ByteArrayOutputStream) -> Unit): ByteArray? {
    val output = ByteArrayOutputStream()
    for (quality in if (hd) hdQualities else standardQualities) {
        output.reset()
        encode(quality, output)
        if (output.size() <= BackgroundPreviewState.MAX_BYTES) return output.toByteArray()
    }
    return null
}
