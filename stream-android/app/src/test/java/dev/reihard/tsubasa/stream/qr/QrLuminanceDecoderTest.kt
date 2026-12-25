package dev.reihard.tsubasa.stream.qr

import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import dev.reihard.tsubasa.stream.enroll.EnrollDecodeResult
import dev.reihard.tsubasa.stream.enroll.EnrollPayload
import java.io.ByteArrayOutputStream
import java.util.Base64
import java.util.zip.Deflater
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class QrLuminanceDecoderTest {
    // Test-only values. Never a real server address, password or configuration.
    private val fakePassword = "unit-test-fake-password-not-real"
    private val fakeToml = """
        password = "$fakePassword"
        exits = ["home=192.0.2.10:15300"]
        tun-addr = "10.9.0.2/24"
    """.trimIndent()

    private fun zlib(bytes: ByteArray): ByteArray {
        val deflater = Deflater()
        try {
            deflater.setInput(bytes)
            deflater.finish()
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(4096)
            while (!deflater.finished()) {
                val n = deflater.deflate(buffer)
                out.write(buffer, 0, n)
            }
            return out.toByteArray()
        } finally {
            deflater.end()
        }
    }

    private fun enrollmentUri(toml: String): String {
        val compressed = zlib(toml.toByteArray(Charsets.UTF_8))
        val body = Base64.getUrlEncoder().withoutPadding().encodeToString(compressed)
        return EnrollPayload.PREFIX + body
    }

    /** Renders [text] as a QR code and returns it as a dark-on-light luminance plane. */
    private fun render(text: String, size: Int = 360): ByteArray {
        val matrix = QRCodeWriter().encode(
            text,
            BarcodeFormat.QR_CODE,
            size,
            size,
            mapOf(EncodeHintType.MARGIN to 2)
        )
        val luminance = ByteArray(size * size)
        for (y in 0 until size) {
            for (x in 0 until size) {
                luminance[y * size + x] = if (matrix[x, y]) 0 else 0xFF.toByte()
            }
        }
        return luminance
    }

    @Test fun decodesEnrollmentUriFromQrLuminance() {
        val uri = enrollmentUri(fakeToml)
        val luminance = render(uri)
        val text = QrLuminanceDecoder.decode(luminance, 360, 360)
        assertEquals(uri, text)
        val result = EnrollPayload.decode(text!!)
        assertTrue(result is EnrollDecodeResult.Decoded)
        assertEquals(fakeToml, (result as EnrollDecodeResult.Decoded).toml)
    }

    @Test fun decodesQrCodeRegardlessOfPayloadContent() {
        val uri = enrollmentUri(fakeToml + "\n#" + "padding ".repeat(10))
        assertEquals(uri, QrLuminanceDecoder.decode(render(uri, 420), 420, 420))
    }

    @Test fun returnsNullForBlankOrMalformedFrames() {
        val blank = ByteArray(120 * 120) { 0xFF.toByte() }
        assertNull(QrLuminanceDecoder.decode(blank, 120, 120))
        assertNull(QrLuminanceDecoder.decode(ByteArray(10), 120, 120))
        assertNull(QrLuminanceDecoder.decode(ByteArray(0), 0, 0))
        assertNull(QrLuminanceDecoder.decode(ByteArray(16), -4, -4))
    }
}
