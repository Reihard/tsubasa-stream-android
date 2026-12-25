package dev.reihard.tsubasa.stream.qr

import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer

/**
 * Pure QR decoding from a luminance plane. No Android framework types are referenced
 * here, so the decoder can be unit-tested on the JVM with ZXing core only.
 */
object QrLuminanceDecoder {
    private val HINTS: Map<DecodeHintType, Any> = mapOf(
        DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
        DecodeHintType.TRY_HARDER to true,
    )

    /**
     * @param luminance one byte per pixel, row-major, 8-bit luminance.
     * @return the decoded QR text, or null when this frame contains no readable QR code.
     */
    fun decode(luminance: ByteArray, width: Int, height: Int): String? {
        if (width <= 0 || height <= 0 || luminance.size != width * height) return null
        return try {
            val source = PlanarYUVLuminanceSource(
                luminance, width, height, 0, 0, width, height, false
            )
            val bitmap = BinaryBitmap(HybridBinarizer(source))
            val reader = MultiFormatReader()
            reader.setHints(HINTS)
            reader.decodeWithState(bitmap).text
        } catch (_: ReaderException) {
            // NotFoundException is the normal "no QR in this frame" path.
            null
        } catch (_: RuntimeException) {
            // ZXing can throw on pathological frames; never let one frame kill analysis.
            null
        }
    }
}
