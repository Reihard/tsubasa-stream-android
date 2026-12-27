package dev.reihard.tsubasa.stream.enroll

import dev.reihard.tsubasa.stream.RouteToml
import java.io.ByteArrayOutputStream
import java.util.Base64
import java.util.zip.Deflater
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class EnrollPayloadTest {
    // Test-only values. Never a real server address, password or configuration.
    private val fakePassword = "unit-test-fake-password-not-real"
    private val fakeToml = """
        password = "$fakePassword"
        exits = ["home=192.0.2.10:15300"]
        tun-addr = "10.9.0.2/24"
        dns = ["192.0.2.53"]

        [fec]
        enabled = true

        [obfs]
        enabled = true

        [streams]
        tcp = true
        udp = false
    """.trimIndent()

    private fun deflate(bytes: ByteArray, nowrap: Boolean = false): ByteArray {
        val deflater = Deflater(Deflater.DEFAULT_COMPRESSION, nowrap)
        try {
            deflater.setInput(bytes)
            deflater.finish()
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            while (!deflater.finished()) {
                val n = deflater.deflate(buffer)
                out.write(buffer, 0, n)
            }
            return out.toByteArray()
        } finally {
            deflater.end()
        }
    }

    private fun uri(compressed: ByteArray, pad: Boolean = false): String {
        val encoder = Base64.getUrlEncoder()
        val body = if (pad) encoder.encodeToString(compressed) else encoder.withoutPadding().encodeToString(compressed)
        return EnrollPayload.PREFIX + body
    }

    private fun enrollment(toml: String = fakeToml, pad: Boolean = false): String =
        uri(deflate(toml.toByteArray(Charsets.UTF_8)), pad)

    private fun invalid(raw: String): EnrollDecodeResult.Invalid {
        val result = EnrollPayload.decode(raw)
        assertTrue("expected Invalid but got $result", result is EnrollDecodeResult.Invalid)
        return result as EnrollDecodeResult.Invalid
    }

    private fun decoded(raw: String): String {
        val result = EnrollPayload.decode(raw)
        assertTrue("expected Decoded but got $result", result is EnrollDecodeResult.Decoded)
        return (result as EnrollDecodeResult.Decoded).toml
    }

    @Test fun recognizesOnlyTheEnrollPrefix() {
        assertTrue(EnrollPayload.looksLikeEnrollment(EnrollPayload.PREFIX + "abc"))
        assertFalse(EnrollPayload.looksLikeEnrollment("https://example.com"))
        assertFalse(EnrollPayload.looksLikeEnrollment("tsubasa-stream://enroll/v2/abc"))
    }

    @Test fun roundTripsUnpaddedAndPaddedPayloads() {
        // The decoder accepts both spellings for the same document. Pick a TOML whose
        // compressed length is not a multiple of three so the padded form really has `=`.
        var toml = fakeToml
        for (extra in 0 until 8) {
            val candidate = fakeToml + "\n#" + "x".repeat(extra)
            if (enrollment(candidate, pad = true).contains("=")) {
                toml = candidate
                break
            }
        }
        assertTrue(enrollment(toml, pad = true).contains("="))
        assertFalse(enrollment(toml, pad = false).contains("="))
        assertEquals(toml, decoded(enrollment(toml, pad = false)))
        assertEquals(toml, decoded(enrollment(toml, pad = true)))
    }

    @Test fun acceptsTheExactOutputLimit() {
        val target = EnrollPayload.MAX_TOML_BYTES
        val atLimit = fakeToml + "\n#" + " ".repeat(target - fakeToml.length - 2)
        assertEquals(target, atLimit.length)
        assertEquals(atLimit, decoded(enrollment(atLimit)))
    }

    @Test fun rejectsPayloadsWhoseInflatedOutputExceedsTheLimit() {
        val target = EnrollPayload.MAX_TOML_BYTES + 1
        val overLimit = fakeToml + "\n#" + " ".repeat(target - fakeToml.length - 2)
        assertEquals(EnrollPayload.MESSAGE_TOO_LARGE, invalid(enrollment(overLimit)).message)

        // Highly compressible decompression bomb: a small QR must not allocate unbounded output.
        val bomb = "A".repeat(4 * 1024 * 1024)
        assertEquals(EnrollPayload.MESSAGE_TOO_LARGE, invalid(enrollment(bomb)).message)
    }

    @Test fun rejectsOversizedEncodedBodiesBeforeDecoding() {
        val huge = EnrollPayload.PREFIX + "A".repeat(600 * 1024)
        assertEquals(EnrollPayload.MESSAGE_TOO_LARGE, invalid(huge).message)
    }

    @Test fun rejectsMissingOrWrongPrefix() {
        val valid = enrollment()
        for (raw in listOf(
            "",
            "hello",
            "https://example.com",
            "tsubasa-stream://enroll/v1",
            "tsubasa-stream://enroll/v2/abc",
            "TSUBASA-STREAM://ENROLL/V1/abc",
            " $valid",
        )) {
            assertEquals(EnrollPayload.MESSAGE_NOT_ENROLLMENT, invalid(raw).message)
        }
        // A payload that merely looks like enrollment but is empty is malformed, not foreign.
        assertEquals(EnrollPayload.MESSAGE_MALFORMED, invalid(EnrollPayload.PREFIX).message)
        // Trailing whitespace is not trimmed away: the prefix matches, the body is invalid.
        assertEquals(EnrollPayload.MESSAGE_MALFORMED, invalid("$valid\n").message)
    }

    @Test fun rejectsBadBase64Url() {
        val bad = listOf(
            "!!!!",
            "abc\$def",
            "abc def",
            "ab+c",
            "ab/c",
            "A",              // length % 4 == 1
            "AAAAA",          // length % 4 == 1
            "AAAA=",          // wrong padded length
            "AA=A",           // padding in the middle
            "A===",           // too much padding
            "AAAA==",         // length % 4 != 0 with padding
            "AA==AA==",
            "AAAA====",
        )
        for (body in bad) {
            assertEquals("body=$body", EnrollPayload.MESSAGE_MALFORMED, invalid(EnrollPayload.PREFIX + body).message)
        }
    }

    @Test fun rejectsNonCanonicalBase64TrailingBits() {
        // Find a payload whose unpadded body ends with unused bits, then flip those bits.
        var candidate: String? = null
        for (extra in 0 until 32) {
            val encoded = enrollment(fakeToml + "\n#" + "x".repeat(extra), pad = false)
            val body = encoded.removePrefix(EnrollPayload.PREFIX)
            if (body.length % 4 != 0) {
                candidate = body
                break
            }
        }
        assertTrue("no non-multiple-of-4 body found", candidate != null)
        val body = candidate!!
        val alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
        val last = body.last()
        val index = alphabet.indexOf(last)
        val flipped = alphabet[index xor 1]
        assertTrue(flipped != last)
        val tampered = body.dropLast(1) + flipped
        assertEquals(EnrollPayload.MESSAGE_MALFORMED, invalid(EnrollPayload.PREFIX + tampered).message)
    }

    @Test fun rejectsNonZlibStreamsAndCorruptChecksums() {
        val raw = deflate(fakeToml.toByteArray(Charsets.UTF_8))
        val nowrap = deflate(fakeToml.toByteArray(Charsets.UTF_8), nowrap = true)
        val corruptHeader = raw.copyOf().also { it[0] = 0x68 } // valid zlib window variant, not 0x78
        val corruptChecksum = raw.copyOf().also { it[it.size - 1] = (it[it.size - 1].toInt() xor 0xFF).toByte() }
        val truncated = raw.copyOf(raw.size - 4)
        val onlyHeader = raw.copyOf(2)
        for (compressed in listOf(
            nowrap,
            byteArrayOf(0x78, 0x9c.toByte(), 0x00, 0x00, 0x00),
            corruptHeader,
            corruptChecksum,
            truncated,
            onlyHeader,
            byteArrayOf(0x78, 0x9c.toByte()),
        )) {
            assertEquals(EnrollPayload.MESSAGE_MALFORMED, invalid(uri(compressed)).message)
        }
        // A flipped byte in the middle of the stream may fail as bad deflate data, bad
        // UTF-8 or a bad checksum; either way it must never be accepted or echo secrets.
        val corruptBody = raw.copyOf().also { it[it.size / 2] = (it[it.size / 2].toInt() xor 0xFF).toByte() }
        val result = invalid(uri(corruptBody))
        assertFalse(fakePassword in result.message)
    }

    @Test fun rejectsTrailingDataAfterTheZlibStream() {
        val raw = deflate(fakeToml.toByteArray(Charsets.UTF_8))
        for (trailing in listOf(byteArrayOf(0), byteArrayOf(1, 2, 3, 4), raw)) {
            val combined = raw + trailing
            assertEquals(EnrollPayload.MESSAGE_MALFORMED, invalid(uri(combined)).message)
        }
        // Trailing whitespace in the base64 body is also invalid, not silently trimmed.
        val valid = enrollment()
        assertEquals(EnrollPayload.MESSAGE_MALFORMED, invalid(valid + " ").message)
    }

    @Test fun rejectsInvalidUtf8() {
        val invalidSequences = listOf(
            byteArrayOf(0xFF.toByte(), 0xFE.toByte(), 0xFD.toByte()),
            byteArrayOf(0xC0.toByte(), 0xAF.toByte()),                  // overlong '/'
            byteArrayOf(0xED.toByte(), 0xA0.toByte(), 0x80.toByte()),  // UTF-8 encoded surrogate
            fakeToml.toByteArray(Charsets.UTF_8) + byteArrayOf(0x80.toByte()),
        )
        for (bytes in invalidSequences) {
            assertEquals(EnrollPayload.MESSAGE_MALFORMED, invalid(uri(deflate(bytes))).message)
        }
    }

    @Test fun rejectsProfilesThatFailExistingValidation() {
        val noTun = fakeToml.replace("tun-addr = \"10.9.0.2/24\"", "")
        // socks-listen only matters at the TOML root (before the first section).
        val socks = fakeToml.replace(
            "dns = [\"192.0.2.53\"]",
            "dns = [\"192.0.2.53\"]\nsocks-listen = \"127.0.0.1:1080\""
        )
        val noPassword = fakeToml.replace("password = \"$fakePassword\"", "")
        for (toml in listOf("", "   \n", noTun, socks, noPassword, fakeToml + "\u0000")) {
            val result = invalid(enrollment(toml))
            assertTrue(result.message.isNotBlank())
            assertFalse(fakePassword in result.message)
            assertFalse("tsubasa-stream://" in result.message)
        }
        val message = invalid(enrollment(socks)).message
        assertTrue(message.contains("socks-listen"))
        // Fixed message: same input class, same text.
        assertEquals(message, invalid(enrollment(socks)).message)
    }

    @Test fun rejectsEnrollmentsCarryingLegacyRoutingTables() {
        // Client and server upgrade together: a QR that still encodes a server-side
        // [route]/[names] table is refused with the same fixed message as file import.
        val withRoute = fakeToml + "\n\n[route]\ndomestic = \"cn\"\nsplit = \"client\"\n"
        val withNames = fakeToml + "\n\n[names]\nenabled = false\n"
        assertEquals(RouteToml.MESSAGE_LEGACY_TABLE, invalid(enrollment(withRoute)).message)
        assertEquals(RouteToml.MESSAGE_LEGACY_TABLE, invalid(enrollment(withNames)).message)
    }

    @Test fun rejectedPayloadsNeverEchoTheSecret() {
        val secret = "example-secret-password"
        val secretToml = "password = \"$secret\"\ntun-addr = \"10.9.0.2/24\"\n"
        val invalidUtf8 = uri(deflate(byteArrayOf(0xFF.toByte(), 0xFE.toByte())))
        val badToml = enrollment(secretToml) // missing exits/nodes/server
        for (raw in listOf(
            "garbage-$secret",
            EnrollPayload.PREFIX + secret,
            invalidUtf8,
            badToml,
            enrollment(secretToml + "\nsocks-listen = \"127.0.0.1:1080\"\n"),
        )) {
            val result = EnrollPayload.decode(raw)
            assertTrue(result is EnrollDecodeResult.Invalid)
            val message = (result as EnrollDecodeResult.Invalid).message
            assertFalse(secret in message)
            assertFalse(raw in message)
        }
    }

    @Test fun everyFailureUsesAFixedChineseMessage() {
        val failures = listOf(
            "not-an-enrollment",
            EnrollPayload.PREFIX + "!!!!",
            EnrollPayload.PREFIX + "A".repeat(600 * 1024),
            uri(deflate(byteArrayOf(0xFF.toByte()))),
            enrollment("password = \"x\"\n"),
        )
        for (raw in failures) {
            val first = invalid(raw).message
            val second = invalid(raw).message
            assertEquals(first, second)
            assertTrue(first.any { it.code in 0x4E00..0x9FFF })
        }
    }
}
