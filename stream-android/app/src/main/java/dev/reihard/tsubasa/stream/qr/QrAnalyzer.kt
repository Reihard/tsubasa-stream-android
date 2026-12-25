package dev.reihard.tsubasa.stream.qr

import android.os.SystemClock
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import dev.reihard.tsubasa.stream.enroll.EnrollDecodeResult
import dev.reihard.tsubasa.stream.enroll.EnrollPayload

/**
 * CameraX analyzer for enrollment QR codes.
 *
 * Only the first plane (Y luminance) is read from the in-memory frame; nothing is
 * written to disk, uploaded or logged. The scanned text is handed to the caller only
 * when [EnrollPayload.decode] accepts it, and the analyzer stops immediately after
 * that so the same code cannot be submitted twice.
 */
internal class QrAnalyzer(
    private val onEnrollment: (String) -> Unit,
    private val onMessage: (String?) -> Unit,
    private val clock: () -> Long = { SystemClock.elapsedRealtime() },
) : ImageAnalysis.Analyzer {

    @Volatile private var finished = false
    private var nextAttemptAt = 0L

    /** Stops reporting results; called when the scanner screen goes away. */
    fun stop() {
        finished = true
    }

    override fun analyze(image: ImageProxy) {
        try {
            if (finished) return
            val now = clock()
            if (now < nextAttemptAt) return
            val text = decodeFrame(image) ?: return
            when (val result = EnrollPayload.decode(text)) {
                is EnrollDecodeResult.Decoded -> {
                    finished = true
                    onMessage(null)
                    onEnrollment(text)
                }
                is EnrollDecodeResult.Invalid -> {
                    // Keep scanning, but do not re-report the same bad code every frame.
                    nextAttemptAt = now + REJECT_COOLDOWN_MS
                    onMessage(result.message)
                }
            }
        } catch (_: Exception) {
            // Frame-level failures are expected while the camera focuses; never log
            // the frame, the text or the exception message.
        } finally {
            image.close()
        }
    }

    companion object {
        private const val REJECT_COOLDOWN_MS = 1500L

        /** Copies the Y plane of a YUV_420_888 frame into a contiguous luminance array. */
        internal fun luminanceOf(image: ImageProxy): ByteArray? {
            val width = image.width
            val height = image.height
            if (width <= 0 || height <= 0) return null
            val plane = image.planes.firstOrNull() ?: return null
            val buffer = plane.buffer.duplicate()
            val rowStride = plane.rowStride
            val pixelStride = plane.pixelStride
            if (rowStride <= 0 || pixelStride <= 0) return null
            val out = ByteArray(width * height)
            if (pixelStride == 1 && rowStride == width) {
                if (buffer.remaining() < out.size) return null
                buffer.get(out, 0, out.size)
                return out
            }
            val row = ByteArray(rowStride)
            for (y in 0 until height) {
                val start = y * rowStride
                if (start < 0 || start >= buffer.limit()) return null
                buffer.position(start)
                val available = minOf(rowStride, buffer.remaining())
                if (available < (width - 1) * pixelStride + 1) return null
                buffer.get(row, 0, available)
                for (x in 0 until width) {
                    out[y * width + x] = row[x * pixelStride]
                }
            }
            return out
        }

        private fun decodeFrame(image: ImageProxy): String? {
            val width = image.width
            val height = image.height
            val luminance = luminanceOf(image) ?: return null
            return QrLuminanceDecoder.decode(luminance, width, height)
        }
    }
}
