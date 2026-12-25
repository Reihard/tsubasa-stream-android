package dev.reihard.tsubasa.stream.enroll

import dev.reihard.tsubasa.stream.checkProfile
import java.io.ByteArrayOutputStream
import java.util.Base64
import java.util.zip.DataFormatException
import java.util.zip.Inflater

/**
 * QR enrollment wire contract shared with the server installer and stream-qr:
 *
 *     tsubasa-stream://enroll/v1/<base64url(zlib(TOML))>
 *
 * - The payload is an RFC 1950 zlib stream (first byte 0x78), not raw deflate.
 * - base64url without `=` padding; decoding should also accept padded input.
 * - The inflated bytes are UTF-8 TOML, at most [EnrollPayload.MAX_TOML_BYTES].
 *
 * The raw URI and the decoded TOML are secrets. Neither may be logged, written to
 * saved state or passed through an Intent; errors must use fixed messages.
 */
sealed interface EnrollDecodeResult {
    /** A complete TOML document, ready for preview/validation. Not yet saved. */
    data class Decoded(val toml: String) : EnrollDecodeResult

    /** Fixed, user-safe message. It never echoes the payload or parser output. */
    data class Invalid(val message: String) : EnrollDecodeResult
}

/**
 * Decoder seam owned by stream-qr. [decode] must be pure: no storage, no network,
 * no automatic connect and no logging.
 */
object EnrollPayload {
    const val PREFIX = "tsubasa-stream://enroll/v1/"
    const val MAX_TOML_BYTES = 256 * 1024

    /**
     * Upper bound on the encoded body. A 256 KiB incompressible TOML becomes at most
     * ~350 KiB of unpadded base64url (stored deflate blocks add a few bytes), so any
     * legitimate enrollment code stays well below this. Rejecting earlier keeps a
     * hostile paste from allocating an unbounded decoding buffer.
     */
    private const val MAX_ENCODED_CHARS = 512 * 1024
    private const val ZLIB_FIRST_BYTE = 0x78
    private const val INFLATE_BUFFER_BYTES = 8 * 1024

    // Fixed, payload-free messages. Keep them in sync with the scanner UI tests.
    const val MESSAGE_NOT_ENROLLMENT = "这不是 Tsubasa 流模式配置二维码。"
    const val MESSAGE_MALFORMED = "二维码内容无效或已损坏，请重新生成后扫描。"
    const val MESSAGE_TOO_LARGE = "配置内容超过 256 KiB 上限，无法导入。"

    /** Cheap pre-check so a scanner can tell enrollment codes from arbitrary QR text. */
    fun looksLikeEnrollment(raw: String): Boolean = raw.startsWith(PREFIX)

    fun decode(raw: String): EnrollDecodeResult {
        if (!looksLikeEnrollment(raw)) {
            return EnrollDecodeResult.Invalid(MESSAGE_NOT_ENROLLMENT)
        }
        val encoded = raw.substring(PREFIX.length)
        if (encoded.isEmpty()) {
            return EnrollDecodeResult.Invalid(MESSAGE_MALFORMED)
        }
        if (encoded.length > MAX_ENCODED_CHARS) {
            return EnrollDecodeResult.Invalid(MESSAGE_TOO_LARGE)
        }
        val compressed = decodeBase64Url(encoded)
            ?: return EnrollDecodeResult.Invalid(MESSAGE_MALFORMED)
        val inflated = try {
            inflate(compressed)
        } finally {
            compressed.fill(0)
        }
        val tomlBytes = when (inflated) {
            is Inflated.Ok -> inflated.bytes
            Inflated.TooLarge -> return EnrollDecodeResult.Invalid(MESSAGE_TOO_LARGE)
            Inflated.Malformed -> return EnrollDecodeResult.Invalid(MESSAGE_MALFORMED)
        }
        val toml = try {
            tomlBytes.decodeToString(throwOnInvalidSequence = true)
        } catch (_: Exception) {
            // Strict UTF-8: any invalid sequence, including CESU-8 surrogates and overlong
            // forms, is rejected here. The exception text is never surfaced.
            return EnrollDecodeResult.Invalid(MESSAGE_MALFORMED)
        } finally {
            tomlBytes.fill(0)
        }
        // checkProfile returns only fixed Chinese messages; it never echoes the document.
        val problem = checkProfile(toml)
        return if (problem == null) {
            EnrollDecodeResult.Decoded(toml)
        } else {
            EnrollDecodeResult.Invalid(problem)
        }
    }

    /**
     * Decodes unpadded or canonically padded base64url. Standard base64 characters
     * (`+`, `/`), whitespace, wrong padding and non-canonical trailing bits are rejected.
     */
    private fun decodeBase64Url(encoded: String): ByteArray? {
        var body = encoded
        var padding = 0
        while (body.endsWith('=')) {
            padding++
            body = body.substring(0, body.length - 1)
        }
        if (padding > 2) return null
        if (padding > 0 && encoded.length % 4 != 0) return null
        if (body.isEmpty() || body.length % 4 == 1) return null
        for (c in body) {
            val allowed = c in 'A'..'Z' || c in 'a'..'z' || c in '0'..'9' || c == '-' || c == '_'
            if (!allowed) return null
        }
        val bytes = try {
            Base64.getUrlDecoder().decode(body)
        } catch (_: IllegalArgumentException) {
            return null
        }
        // Reject encodings with non-zero unused trailing bits (malleable encodings).
        if (Base64.getUrlEncoder().withoutPadding().encodeToString(bytes) != body) return null
        return bytes
    }

    private sealed interface Inflated {
        class Ok(val bytes: ByteArray) : Inflated
        data object TooLarge : Inflated
        data object Malformed : Inflated
    }

    private fun inflate(compressed: ByteArray): Inflated {
        // RFC 1950 header: deflate with a 32 KiB window is 0x78 for every zlib encoder
        // used by the installer (and by zlib.compress generally). Raw deflate is rejected.
        if (compressed.size < 2 || (compressed[0].toInt() and 0xFF) != ZLIB_FIRST_BYTE) {
            return Inflated.Malformed
        }
        val inflater = Inflater()
        try {
            inflater.setInput(compressed)
            val out = ByteArrayOutputStream(minOf(MAX_TOML_BYTES, compressed.size * 2 + 64))
            val buffer = ByteArray(INFLATE_BUFFER_BYTES)
            var total = 0
            var idleRounds = 0
            while (!inflater.finished()) {
                val produced = try {
                    inflater.inflate(buffer)
                } catch (_: DataFormatException) {
                    return Inflated.Malformed
                }
                if (produced > 0) {
                    idleRounds = 0
                    total += produced
                    if (total > MAX_TOML_BYTES) {
                        return Inflated.TooLarge
                    }
                    out.write(buffer, 0, produced)
                } else {
                    if (inflater.needsInput() || inflater.needsDictionary()) {
                        return Inflated.Malformed
                    }
                    // Defensive: a non-progressing inflater must never spin forever.
                    idleRounds++
                    if (idleRounds > 2) return Inflated.Malformed
                }
            }
            // finished() means the Adler-32 trailer was read and verified. Anything left
            // in the input after the zlib stream is trailing data and is rejected.
            if (inflater.remaining != 0) return Inflated.Malformed
            return Inflated.Ok(out.toByteArray())
        } finally {
            inflater.end()
        }
    }
}
