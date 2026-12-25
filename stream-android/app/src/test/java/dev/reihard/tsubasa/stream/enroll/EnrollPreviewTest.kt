package dev.reihard.tsubasa.stream.enroll

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class EnrollPreviewTest {
    private val fakePassword = "unit-test-fake-password-not-real"

    @Test fun summarizesTheServerWithoutShowingThePassword() {
        val toml = """
            password = "$fakePassword"
            exits = ["main=192.0.2.10:15300"]
            active = "main"
            transport = "udp"
            tun-addr = "10.9.0.2/24"
            dns = ["192.0.2.53", "198.51.100.53"]

            [fec]
            enabled = true

            [obfs]
            enabled = true

            [streams]
            tcp = true
            udp = false

            [route]
            domestic = "none"
            split = "client"
        """.trimIndent()
        val summary = EnrollPreview.summarize(toml)
        assertEquals(listOf("192.0.2.10:15300"), summary.servers)
        assertEquals("10.9.0.2/24", summary.tunAddr)
        assertEquals(listOf("192.0.2.53", "198.51.100.53"), summary.dns)
        assertEquals("main", summary.active)
        assertEquals("udp", summary.transport)
        assertEquals(true, summary.fec)
        assertEquals(true, summary.obfs)
        assertEquals(true, summary.tcp)
        assertEquals(false, summary.udp)
        assertEquals("client", summary.routeSplit)
        assertEquals("none", summary.routeDomestic)
        assertTrue(summary.hasPassword)
        assertFalse(summary.toString().contains(fakePassword))
    }

    @Test fun stripsCredentialsFromNodeUrisAndExitNames() {
        val toml = """
            password = 'another-unit-test-fake'
            nodes = ["tsubasa://user:super-secret@192.0.2.10:15300#home", "direct=198.51.100.7:443"]
            server = ["198.51.100.9:443"]
            tun-addr = "10.9.0.2/24" # inline comment
            dns = ["192.0.2.53"] # inline comment
        """.trimIndent()
        val summary = EnrollPreview.summarize(toml)
        assertEquals(
            listOf("192.0.2.10:15300", "198.51.100.7:443", "198.51.100.9:443"),
            summary.servers
        )
        assertEquals("10.9.0.2/24", summary.tunAddr)
        assertEquals(listOf("192.0.2.53"), summary.dns)
        assertTrue(summary.hasPassword)
        val text = summary.toString()
        assertFalse(text.contains("super-secret"))
        assertFalse(text.contains("user"))
        assertFalse(text.contains("another-unit-test-fake"))
        assertFalse(text.contains("tsubasa://"))
    }

    @Test fun handlesEmptyOrUnparseableInputWithoutThrowing() {
        for (toml in listOf("", "not toml at all", "password =", "[fec]\n", "exits = []")) {
            val summary = EnrollPreview.summarize(toml)
            assertFalse(summary.hasPassword)
            assertTrue(summary.servers.isEmpty())
        }
    }
}
