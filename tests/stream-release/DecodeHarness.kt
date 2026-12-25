// QA-only harness (not product code). Exercises the real stream-android
// EnrollPayload decoder on a URI that was encoded into a PNG by
// server/deploy-tsubasa-stream.sh and decoded again with zbarimg.
//
// Usage: java -cp <classes>:<kotlin-stdlib> qa.DecodeHarnessKt <uri-file> <expected-toml>
//
// Prints only counts, fixed messages and status markers; it never prints the URI,
// the TOML or the password.
package qa

import dev.reihard.tsubasa.stream.enroll.EnrollDecodeResult
import dev.reihard.tsubasa.stream.enroll.EnrollPayload
import java.io.File
import kotlin.system.exitProcess

private fun fail(message: String, code: Int): Nothing {
    System.err.println(message)
    exitProcess(code)
}

fun main(args: Array<String>) {
    if (args.size != 2) fail("usage: DecodeHarnessKt <uri-file> <expected-toml>", 64)
    val uri = File(args[0]).readBytes().decodeToString(throwOnInvalidSequence = true)
    val expected = File(args[1]).readBytes()
    if (!EnrollPayload.looksLikeEnrollment(uri)) fail("HARNESS_ERROR prefix not recognized", 10)

    val result = EnrollPayload.decode(uri)
    if (result !is EnrollDecodeResult.Decoded) {
        fail("DECODER_REJECTED ${(result as EnrollDecodeResult.Invalid).message}", 11)
    }
    val actual = result.toml.toByteArray(Charsets.UTF_8)
    if (!actual.contentEquals(expected)) {
        fail("DECODER_MISMATCH expected=${expected.size} actual=${actual.size}", 12)
    }
    println("DECODER_OK toml_bytes=${actual.size}")

    // The same URI with canonical base64url padding must decode identically.
    val body = uri.removePrefix(EnrollPayload.PREFIX)
    val padded = EnrollPayload.PREFIX + body + "=".repeat((4 - body.length % 4) % 4)
    val paddedResult = EnrollPayload.decode(padded)
    if (paddedResult !is EnrollDecodeResult.Decoded || paddedResult.toml != result.toml) {
        fail("PADDED_MISMATCH", 13)
    }
    println("PADDED_OK")

    // A tampered payload must be rejected with a fixed message that does not echo input.
    val last = uri.last()
    val tampered = uri.dropLast(1) + (if (last == 'A') 'B' else 'A')
    val bad = EnrollPayload.decode(tampered)
    if (bad !is EnrollDecodeResult.Invalid) fail("TAMPER_ACCEPTED", 14)
    if (bad.message.isBlank() || bad.message.length > 80 || uri in bad.message || bad.message in uri) {
        fail("TAMPER_MESSAGE_UNSAFE", 15)
    }
    println("TAMPER_REJECTED message=${bad.message}")
}
