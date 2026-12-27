package dev.reihard.tsubasa.stream

import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class DirectListTest {
    @get:Rule val temp = TemporaryFolder()

    private val assetBytes = "# hdr\nDOMAIN-SUFFIX,example.com\n".toByteArray(Charsets.UTF_8)

    private fun fakeAsset(bytes: ByteArray = assetBytes): (String) -> InputStream = { name ->
        assertEquals(DirectList.ASSET_NAME, name)
        ByteArrayInputStream(bytes)
    }

    private fun leftoverTemps(dir: File): List<String> =
        dir.listFiles().orEmpty().filter { it.name.endsWith(".tmp") }.map { it.name }

    @Test fun installWritesTheAssetAtomicallyAndReturnsTheFile() {
        val stateDir = temp.newFolder("state")
        val installed = DirectList.install(stateDir, asset = fakeAsset())
        assertEquals(File(stateDir, DirectList.RULE_FILE), installed)
        assertEquals("cn-direct.txt", installed.name)
        assertTrue(installed.isFile)
        assertArrayEquals(assetBytes, installed.readBytes())
        assertTrue(leftoverTemps(stateDir).isEmpty())
    }

    @Test fun installIsIdempotentWhenTheTargetMatches() {
        val stateDir = temp.newFolder("state")
        val first = DirectList.install(stateDir, asset = fakeAsset())
        val firstModified = first.lastModified()
        val firstBytes = first.readBytes()
        Thread.sleep(1100)
        val second = DirectList.install(stateDir, asset = fakeAsset())
        assertEquals(first, second)
        assertEquals(firstModified, second.lastModified())
        assertArrayEquals(firstBytes, second.readBytes())
        assertTrue(leftoverTemps(stateDir).isEmpty())
    }

    @Test fun installReplacesAStaleOrCorruptedTarget() {
        val staleContents = listOf(
            "DOMAIN-SUFFIX,stale.example\n",
            "x".repeat(assetBytes.size), // same length as the asset, different SHA-256
        )
        for ((index, stale) in staleContents.withIndex()) {
            val stateDir = temp.newFolder("state-$index")
            val target = File(stateDir, DirectList.RULE_FILE)
            target.writeText(stale, Charsets.UTF_8)
            if (index == 1) assertEquals(assetBytes.size.toLong(), target.length())
            val installed = DirectList.install(stateDir, asset = fakeAsset())
            assertEquals(target.absolutePath, installed.absolutePath)
            assertArrayEquals(assetBytes, installed.readBytes())
            assertTrue(leftoverTemps(stateDir).isEmpty())
        }
    }

    @Test fun installPropagatesAssetReadFailures() {
        val stateDir = temp.newFolder("state")
        val target = File(stateDir, DirectList.RULE_FILE)
        val error = assertThrows(IOException::class.java) {
            DirectList.install(stateDir, asset = { throw IOException("boom") })
        }
        assertEquals("boom", error.message)
        assertFalse(target.exists())
        assertTrue(leftoverTemps(stateDir).isEmpty())
    }

    @Test fun installCreatesTheStateDirIfMissing() {
        val stateDir = File(temp.root, "missing/state")
        assertFalse(stateDir.exists())
        val installed = DirectList.install(stateDir, asset = fakeAsset())
        assertTrue(stateDir.isDirectory)
        assertEquals(File(stateDir, DirectList.RULE_FILE), installed)
        assertArrayEquals(assetBytes, installed.readBytes())
        assertTrue(leftoverTemps(stateDir).isEmpty())
    }

    @Test fun installComparesTheExistingTargetThroughTheOpenHook() {
        val stateDir = temp.newFolder("state")
        val target = File(stateDir, DirectList.RULE_FILE)
        target.writeBytes(ByteArray(assetBytes.size) { 'z'.code.toByte() })
        val opened = ArrayList<String>()
        val installed = DirectList.install(
            stateDir,
            open = { path ->
                opened.add(path)
                File(path).inputStream()
            },
            asset = fakeAsset(),
        )
        assertEquals(listOf(target.path), opened)
        assertArrayEquals(assetBytes, installed.readBytes())
    }

    @Test fun ruleLineIsTheExpectedTomlListRule() {
        assertEquals("list,cn-direct.txt,direct", DirectList.ruleLine())
        assertEquals("cn-direct.txt", DirectList.RULE_FILE)
        assertEquals(DirectList.RULE_FILE, DirectList.ASSET_NAME)
        assertEquals("cn-direct.txt", DirectList.ASSET_NAME)
        assertEquals("内置分流名单无法读取，请重新安装应用。", DirectList.MESSAGE_INSTALL_FAILED)
    }
    @Test fun systemDnsKeepsTheConfiguredServersWithoutTheListRule() {
        val prefs = RoutePrefs(mode = RouteMode.GLOBAL, resolver = ResolverMode.CUSTOM, resolverAddress = "192.0.2.53")
        assertEquals(listOf("1.1.1.1", "8.8.8.8"), DirectList.systemDns("password = \"x\"", prefs, listOf("1.1.1.1", "8.8.8.8")))
    }

    @Test fun systemDnsKeepsTheConfiguredServersOutsideListMode() {
        // GLOBAL never carries the list rule: the system gets the `dns` servers
        // exactly as written (the desk is off, so no forwarder is needed).
        val global = RoutePrefs(mode = RouteMode.GLOBAL, resolver = ResolverMode.TUNNEL)
        assertEquals(listOf("1.1.1.1"), DirectList.systemDns("[route]\ndomestic = \"none\"\n", global, listOf("1.1.1.1")))
        // In list mode the default is the tunnel forwarder, never the `dns` servers.
        val config = "[route]\nrules = [\n  \"" + DirectList.ruleLine() + "\",\n]"
        assertEquals(listOf(DirectList.TUNNEL_DNS), DirectList.systemDns(config, RoutePrefs(mode = RouteMode.CN_DIRECT), listOf("1.1.1.1")))
    }

    @Test fun systemDnsUsesTheCustomLiteralOnlyWhenValid() {
        val config = DirectList.ruleLine()
        val custom = RoutePrefs(resolver = ResolverMode.CUSTOM, resolverAddress = " 192.0.2.53 ")
        assertEquals(listOf("192.0.2.53"), DirectList.systemDns(config, custom, listOf("1.1.1.1")))
        for (bad in listOf("dns.example.com", "10.10.0.256", "10.10.0.01", "10.10.0", "", "1.1.1.1:53")) {
            val e = assertThrows(IllegalArgumentException::class.java) {
                DirectList.systemDns(config, custom.copy(resolverAddress = bad), listOf("1.1.1.1"))
            }
            assertEquals(DirectList.MESSAGE_RESOLVER_INVALID, e.message)
        }
    }

    @Test fun resolverPreferenceRoundTripsThroughTheCodec() {
        val prefs = RoutePrefs(resolver = ResolverMode.CUSTOM, resolverAddress = "192.0.2.53")
        assertEquals(prefs, RoutePrefsCodec.decode(RoutePrefsCodec.encode(prefs)))
        assertEquals(ResolverMode.TUNNEL, RoutePrefsCodec.decode(emptyMap<String, String?>()).resolver)
        assertEquals(ResolverMode.TUNNEL, RoutePrefs().resolver)
    }

    @Test fun persistedTunnelValueDecodesToTheTunnelMode() {
        // resolver="tunnel" persisted by any build decodes to TUNNEL, whose address
        // is the forwarder at .254 — never the mesh DNS address 10.10.0.1.
        assertEquals(ResolverMode.TUNNEL, ResolverMode.fromWire("tunnel"))
        assertEquals(ResolverMode.TUNNEL, RoutePrefsCodec.decode(mapOf(RoutePrefsCodec.RESOLVER to "tunnel")).resolver)
    }

    @Test fun systemDnsUsesTheTunnelForwarderInListMode() {
        val prefs = RoutePrefs(mode = RouteMode.CN_DIRECT, resolver = ResolverMode.TUNNEL)
        assertEquals(listOf(DirectList.TUNNEL_DNS), DirectList.systemDns(DirectList.ruleLine(), prefs, listOf("1.1.1.1")))
        assertEquals("10.10.0.254", DirectList.TUNNEL_DNS) // never the mesh DNS address 10.10.0.1
    }
}
