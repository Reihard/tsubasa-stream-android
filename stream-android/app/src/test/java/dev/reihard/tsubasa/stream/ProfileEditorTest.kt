package dev.reihard.tsubasa.stream

import dev.reihard.tsubasa.stream.enroll.EnrollPayload
import java.io.ByteArrayOutputStream
import java.nio.charset.CharacterCodingException
import java.util.Base64
import java.util.zip.Deflater
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class ProfileEditorTest {
    private val tun = "tun-addr = \"10.9.0.2/24\""
    private val client = """
        password = "#a=b"
        exits = ["home=192.0.2.1:15300"]
        $tun
    """.trimIndent()

    @Test fun acceptsTunnelProfiles() {
        assertNull(checkProfile("$client\n[fec]\nenabled = true"))
        assertNull(checkProfile("$client\nsocks-listen = \"\" # not in use"))
        assertNull(checkProfile("""
            $tun
            nodes = ["tsubasa://pw@192.0.2.1:15300#home"]
            [streams]
            tcp = true
        """.trimIndent()))
        assertNull(checkProfile("$tun\nserver = [\"192.0.2.1:15300\"]\npassword = key"))
    }

    @Test fun rejectsLegacyRoutingTablesInsteadOfMigrating() {
        // Client and server upgrade together: a profile that still carries a
        // server-side [route]/[names] table is refused with a fixed message.
        assertEquals(RouteToml.MESSAGE_LEGACY_TABLE, checkProfile("$client\n[route]\nsplit = \"client\""))
        assertEquals(RouteToml.MESSAGE_LEGACY_TABLE, checkProfile("$client\n[names]\nenabled = false"))
        assertNull(checkProfile("$client\n[fec]\nenabled = true\n[obfs]\nenabled = true"))
    }

    @Test fun catchesIncompleteEditsBeforeSaving() {
        assertNotNull(checkProfile(client.replace(tun, "#$tun")))
        assertNotNull(checkProfile(client.replace(tun, "[fec]\n$tun")))
        assertNotNull(checkProfile(client.replace("#a=b", "")))
        assertNotNull(checkProfile(client.replace("192.0.2.1", "server.example")))
        assertNotNull(checkProfile(client.replace("[\"home=192.0.2.1:15300\"]", "[ ]")))
        assertNotNull(checkProfile(client + "\u0000"))
        val message = checkProfile("$client\nsocks-listen = \"127.0.0.1:1080\"")
        assertTrue(message.orEmpty().contains("socks-listen"))
        assertFalse(message.orEmpty().contains("#a=b"))
    }

    @Test fun handlesUtf8BomAndPreservesContent() {
        val text = "# 本机\r\n$client"
        assertEquals(text, readProfile(("\uFEFF" + text).byteInputStream()))
    }

    @Test fun rejectsInvalidDocuments() {
        assertThrows(CharacterCodingException::class.java) {
            readProfile(byteArrayOf(0xC1.toByte(), 0x00).inputStream())
        }
        for (text in listOf("", "  \r\n", "a\u0000b")) {
            assertThrows(IllegalArgumentException::class.java) { readProfile(text.byteInputStream()) }
        }
    }

    @Test fun enforcesLimitInBytesOnImportAndSave() {
        val limit = 256 * 1024
        val atLimit = client + "\n#" + " ".repeat(limit - client.length - 2)
        assertEquals(atLimit, readProfile(atLimit.byteInputStream()))
        assertNull(checkProfile(atLimit))
        val overLimit = atLimit.dropLast(1) + "字"
        assertThrows(IllegalArgumentException::class.java) { readProfile(overLimit.byteInputStream()) }
        assertNotNull(checkProfile(overLimit))
    }

    /** Test-only enrollment URI, same wire format as the server (zlib + base64url). */
    private fun enrollmentUri(toml: String): String {
        val deflater = Deflater()
        val compressed = try {
            deflater.setInput(toml.toByteArray(Charsets.UTF_8))
            deflater.finish()
            ByteArrayOutputStream().also { out ->
                val buffer = ByteArray(4096)
                while (!deflater.finished()) out.write(buffer, 0, deflater.deflate(buffer))
            }.toByteArray()
        } finally {
            deflater.end()
        }
        return EnrollPayload.PREFIX + Base64.getUrlEncoder().withoutPadding().encodeToString(compressed)
    }

    @Test fun importEnrollmentOpensPreviewWithoutSaving() {
        val state = EnrollmentEditorState()
        state.importEnrollment(enrollmentUri(client), PreviewSource.CLIPBOARD)
        // Decoded TOML is handed to the existing preview only; the pure state has no
        // store, so nothing is written before an explicit save.
        assertTrue(state.preview)
        assertEquals(client, state.draft)
        assertNull(state.problem)
    }

    @Test fun importEnrollmentRejectsNonEnrollmentWithFixedMessage() {
        val state = EnrollmentEditorState()
        state.edit(client)
        for (raw in listOf("", "垃圾文本", "https://example.com/not-an-enrollment", "tsubasa-stream://enroll/v2/abc")) {
            state.importEnrollment(raw, PreviewSource.CLIPBOARD)
            assertEquals(EnrollPayload.MESSAGE_NOT_ENROLLMENT, state.problem)
            // The fixed message never echoes the pasted text, and the draft is untouched.
            assertFalse(raw.isNotEmpty() && raw in state.problem.orEmpty())
            assertEquals(client, state.draft)
            assertFalse(state.preview)
            assertNull(state.previewSource)
        }
    }

    @Test fun previewSourceDistinguishesScannerAndClipboard() {
        val state = EnrollmentEditorState()
        val raw = enrollmentUri(client)

        state.importEnrollment(raw, PreviewSource.SCANNER)
        assertEquals(PreviewSource.SCANNER, state.previewSource)

        state.importEnrollment(raw, PreviewSource.CLIPBOARD)
        assertEquals(PreviewSource.CLIPBOARD, state.previewSource)
        assertTrue(state.preview)

        // Leaving the preview (manual edit, file import, cancel) clears the marker.
        state.edit(client)
        assertNull(state.previewSource)
        assertFalse(state.preview)

        // A rejected import never marks a new source and keeps the draft as it was.
        state.importEnrollment("垃圾文本", PreviewSource.CLIPBOARD)
        assertNull(state.previewSource)
        assertEquals(client, state.draft)
    }
}
