package dev.reihard.tsubasa.stream

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class RoutePolicyTest {
    private val client = """
        password = "p#a=ss"
        exits = ["home=192.0.2.10:15300"]
        active = "home"
        transport = "udp"
        tun-addr = "10.9.0.2/24"
        dns = ["1.1.1.1", "8.8.8.8"]

        [fec]
        enabled = true

        [obfs]
        enabled = true

        [streams]
        tcp = true
        udp = false
    """.trimIndent()

    // ---- defaults and the three modes -------------------------------------------------

    @Test fun defaultsToCnDirect() {
        assertEquals(RouteMode.CN_DIRECT, RoutePrefs().mode)
        assertEquals(RouteMode.CN_DIRECT, RoutePrefsCodec.decode(emptyMap()).mode)
        assertEquals(RouteMode.CN_DIRECT, RouteMode.fromWire("cn"))
        assertEquals(RouteMode.GLOBAL, RouteMode.fromWire("global"))
        assertNull(RouteMode.fromWire("custom"))
        assertNull(RouteMode.fromWire("system"))
    }

    @Test fun presetModesRenderExactRoute() {
        assertEquals(
            "[route]\ndomestic = \"none\"\nsplit = \"client\"\nipv6 = \"block\"\n",
            RoutePolicy.renderRoute(RoutePrefs(mode = RouteMode.GLOBAL)),
        )
        assertEquals(
            "[route]\ndomestic = \"cn\"\nsplit = \"client\"\nipv6 = \"block\"\n" +
        "rules = [\n  \"list,cn-proxy.txt,proxy\",\n  \"list,cn-direct.txt,direct\",\n]\n",
            RoutePolicy.renderRoute(RoutePrefs(mode = RouteMode.CN_DIRECT)),
        )
    }

    @Test fun mergeWithoutLegacyRouteKeepsEveryConnectionField() {
        val merged = RouteToml.merge(client, RoutePrefs(mode = RouteMode.CN_DIRECT))
        assertTrue(merged.startsWith(client.trimEnd()))
        assertTrue(merged.contains("password = \"p#a=ss\""))
        assertTrue(merged.contains("exits = [\"home=192.0.2.10:15300\"]"))
        assertTrue(merged.contains("active = \"home\""))
        assertTrue(merged.contains("transport = \"udp\""))
        assertTrue(merged.contains("tun-addr = \"10.9.0.2/24\""))
        assertTrue(merged.contains("dns = [\"1.1.1.1\", \"8.8.8.8\"]"))
        assertTrue(merged.contains("[fec]\nenabled = true"))
        assertTrue(merged.contains("[obfs]\nenabled = true"))
        assertTrue(merged.contains("[streams]\ntcp = true\nudp = false"))
        assertEquals(1, Regex("(?m)^\\[route]$").findAll(merged).count())
        assertEquals(1, Regex("(?m)^\\[names]$").findAll(merged).count())
        assertTrue(
            merged.endsWith(
                "[route]\ndomestic = \"cn\"\nsplit = \"client\"\nipv6 = \"block\"\n" +
        "rules = [\n  \"list,cn-proxy.txt,proxy\",\n  \"list,cn-direct.txt,direct\",\n]\n\n" +
                    "[names]\nenabled = true\n"
            )
        )
    }

    @Test fun mergingIsDeterministicAndIdempotentForTheSameInputs() {
        // merge is a pure function of (connection profile, prefs): same inputs give
        // the same bytes. Its OUTPUT is never merged again (it already carries the
        // App's [route]/[names] and would be refused as a legacy table).
        for (mode in RouteMode.entries) {
            val prefs = RoutePrefs(mode = mode)
            assertEquals(mode.name, RouteToml.merge(client, prefs), RouteToml.merge(client, prefs))
        }
    }

    @Test fun mergedConfigOverLimitIsRejected() {
        val big = "tun-addr = \"10.9.0.2/24\"\n#" + "x".repeat(262_100) + "\npassword = \"p\"\n"
        assertTrue(big.encodeToByteArray().size <= 256 * 1024)
        val error = assertThrows(RouteConfigException::class.java) {
            RouteToml.merge(big, RoutePrefs(mode = RouteMode.CN_DIRECT))
        }
        assertEquals(RouteToml.MESSAGE_MERGED_TOO_LONG, error.message)
    }

    @Test fun generatedPoliciesRenderTheModeSpecificNamesBlock() {
        // New server profiles have no [names]; the App renders the names desk per
        // mode: off for GLOBAL (all traffic tunnels, no probe delay), on for
        // CN_DIRECT (list first, probe for the rest) and for editable CUSTOM rules.
        val expectedSuffix = mapOf(
            RouteMode.GLOBAL to "\n\n[names]\nenabled = false\n",
            RouteMode.CN_DIRECT to "\n\n[names]\nenabled = true\n",
        )
        for (mode in RouteMode.entries) {
            val policy = RoutePolicy.renderPolicy(RoutePrefs(mode = mode))
            assertTrue(mode.name, policy.endsWith(expectedSuffix.getValue(mode)))
            assertEquals(mode.name, 1, Regex("(?m)^\\[route]$").findAll(policy).count())
            assertEquals(mode.name, 1, Regex("(?m)^\\[names]$").findAll(policy).count())
        }
        val editable = RoutePrefs(mode = RouteMode.CN_DIRECT, rules = listOf("suffix,example.cn,direct"))
        assertTrue(RoutePolicy.renderPolicy(editable).endsWith("\n\n[names]\nenabled = true\n"))
    }

    @Test fun cnDirectPolicyBundlesTheDirectListRuleAndKeepsTheProbeForUnlistedNames() {
        // The probe must stay on: it is the only answerer for names outside the
        // list once the system resolver is the dummy address.
        val policy = RoutePolicy.renderPolicy(RoutePrefs(mode = RouteMode.CN_DIRECT))
        assertTrue(policy.contains("domestic = \"cn\""))
        assertTrue(policy.contains("split = \"client\""))
        assertTrue(policy.contains("ipv6 = \"block\""))
        assertEquals(1, Regex("(?m)^rules = \\[$").findAll(policy).count())
        // Foreign list first: at equal specificity order decides, so a probe can
        // never pull google.com to a mainland resolver.
        assertTrue(policy.contains("rules = [\n  \"list,cn-proxy.txt,proxy\",\n  \"list,cn-direct.txt,direct\",\n]\n"))
        assertTrue(policy.endsWith("\n\n[names]\nenabled = true\n"))
        assertFalse(policy.contains("auto = false"))
    }

    @Test fun globalPolicyHasNoListRuleAndNoNamesDesk() {
        val policy = RoutePolicy.renderPolicy(RoutePrefs(mode = RouteMode.GLOBAL))
        assertFalse(policy.contains("rules ="))
        assertFalse(policy.contains("list,"))
        assertTrue(policy.endsWith("\n\n[names]\nenabled = false\n"))
        assertFalse(policy.contains("enabled = true"))
        assertFalse(policy.contains("auto ="))
    }

    @Test fun cnDirectPolicySurvivesMergeWithAStoredConnectionProfile() {
        val profile = """
            password = "x"
            exits = ["home=192.0.2.10:15300"]
            tun-addr = "10.9.0.2/24"

            [fec]
            enabled = true

            [streams]
            tcp = true
        """.trimIndent()
        val merged = RouteToml.merge(profile, RoutePrefs(mode = RouteMode.CN_DIRECT))
        assertTrue(merged.startsWith(profile))
        assertTrue(merged.contains("password = \"x\""))
        assertTrue(merged.contains("exits = [\"home=192.0.2.10:15300\"]"))
        assertTrue(merged.contains("tun-addr = \"10.9.0.2/24\""))
        assertTrue(merged.contains("[fec]\nenabled = true"))
        assertTrue(merged.contains("[streams]\ntcp = true"))
        assertEquals(1, Regex("(?m)^\\[route]$").findAll(merged).count())
        assertEquals(1, Regex("(?m)^\\[names]$").findAll(merged).count())
        assertTrue(merged.contains("\"list,cn-proxy.txt,proxy\""))
        assertTrue(merged.contains("\"list,cn-direct.txt,direct\""))
        assertFalse(merged.contains("auto = false"))
        assertTrue(merged.encodeToByteArray().size < RouteToml.MAX_MERGED_BYTES)
    }

    @Test fun ruleAliasesAndValuesAreCanonicalized() {
        assertEquals("suffix,example.com,direct", RoutePolicy.normalizeRule("domain-suffix, *.Example.COM ,direct"))
        assertEquals("suffix,example.com,direct", RoutePolicy.normalizeRule("suffix,+.example.com,direct"))
        assertEquals("suffix,example.com,direct", RoutePolicy.normalizeRule("suffix,.example.com,direct"))
        assertEquals("domain,www.example.org,proxy", RoutePolicy.normalizeRule("full,www.example.org,proxy"))
        assertEquals("keyword,Tracker,block", RoutePolicy.normalizeRule("domain-keyword,Tracker,reject"))
        assertEquals("list,https://lists.example.org/cn.txt,direct", RoutePolicy.normalizeRule("list,https://lists.example.org/cn.txt,direct"))
    }

    @Test fun invalidRulesAreRejectedWithFixedMessages() {
        val bad = listOf(
            "suffix,example.com",
            "suffix,example.com,direct,extra",
            "regexp,.*,direct",
            "suffix,example.com,lane",
            "suffix,bad_domain.com,direct",
            "suffix,-bad.example.com,direct",
            "suffix,,direct",
            "keyword,,direct",
            "keyword,a\"b,direct",
            "keyword,a#b,direct",
            "keyword,a\\b,direct",
            "list,http://lists.example.org/cn.txt,direct",
            "list,file.txt,direct",
            "list,https://user:pass@lists.example.org/cn.txt,direct",
            "list,https://lists.example.org/cn.txt#frag,direct",
            "list,https:///missing-host,direct",
            "cidr,192.168.0.0/16,direct",
        )
        for (rule in bad) {
            val error = assertThrows(rule, RouteConfigException::class.java) { RoutePolicy.normalizeRule(rule) }
            assertNotNull(rule, error.message)
        }
        val cidr = assertThrows(RouteConfigException::class.java) { RoutePolicy.normalizeRule("cidr,192.168.0.0/16,direct") }
        assertTrue(cidr.message.orEmpty().contains("直连 CIDR"))
        assertThrows(RouteConfigException::class.java) { RoutePolicy.normalizeRule("keyword," + "a".repeat(129) + ",direct") }
        assertThrows(RouteConfigException::class.java) { RoutePolicy.normalizeRule("suffix," + "a".repeat(1025) + ",direct") }
    }

    @Test fun ruleTextSkipsBlankLinesAndCommentsAndReportsLineNumbers() {
        val parsed = RoutePolicy.parseRulesText(
            "\n# comment\n  suffix,Example.CN,direct  \n\nsuffix,example.cn,direct\nkeyword,ads,block\n"
        )
        assertEquals(listOf("suffix,example.cn,direct", "keyword,ads,block"), parsed)
        val error = assertThrows(RouteConfigException::class.java) {
            RoutePolicy.parseRulesText("suffix,ok.cn,direct\n\nbogus")
        }
        assertTrue(error.message.orEmpty().startsWith("第 3 行："))
        assertFalse(error.message.orEmpty().contains("password"))
        val tooMany = assertThrows(RouteConfigException::class.java) {
            RoutePolicy.parseRulesText((1..257).joinToString("\n") { "suffix,d$it.example,direct" })
        }
        assertEquals(RoutePolicy.MESSAGE_TOO_MANY_RULES, tooMany.message)
        val tooLong = assertThrows(RouteConfigException::class.java) {
            RoutePolicy.parseRulesText("x".repeat(RoutePolicy.MAX_EDITOR_CHARS + 1))
        }
        assertEquals(RoutePolicy.MESSAGE_TOO_LONG, tooLong.message)
    }

    @Test fun directCidrsAreNormalizedAndValidated() {
        assertEquals("192.168.0.0/16", RoutePolicy.normalizeDirect("192.168.1.5/16"))
        assertEquals("0.0.0.0/1", RoutePolicy.normalizeDirect("0.0.0.0/1"))
        assertEquals("10.0.0.1/32", RoutePolicy.normalizeDirect("10.0.0.1/32"))
        assertEquals("203.0.113.0/24", RoutePolicy.normalizeDirect("203.0.113.7/24"))
        val bad = listOf(
            "0.0.0.0/0",
            "10.0.0.0/33",
            "10.0.0.0",
            "10.0.0/24",
            "010.0.0.1/24",
            "10.0.0.256/24",
            "10.0.0.1/-1",
            "10.0.0.1/24/1",
            "2001:db8::/32",
            "10.0.0.1 /24",
            "",
        )
        for (value in bad) {
            assertThrows(value, RouteConfigException::class.java) { RoutePolicy.normalizeDirect(value) }
        }
        val message = assertThrows(RouteConfigException::class.java) { RoutePolicy.normalizeDirect("0.0.0.0/0") }.message
        assertTrue(message.orEmpty().contains("/0"))
    }

    @Test fun directTextParsesLinesAndDeduplicates() {
        val parsed = RoutePolicy.parseDirectText("# lan\n192.168.1.5/16\n\n192.168.0.0/16\n10.0.0.1/32\n")
        assertEquals(listOf("192.168.0.0/16", "10.0.0.1/32"), parsed)
        val error = assertThrows(RouteConfigException::class.java) {
            RoutePolicy.parseDirectText("10.0.0.0/8\nnot-a-cidr")
        }
        assertTrue(error.message.orEmpty().startsWith("第 2 行："))
        val tooMany = assertThrows(RouteConfigException::class.java) {
            RoutePolicy.parseDirectText((1..257).joinToString("\n") { "10.0.${it % 256}.0/24" })
        }
        assertEquals(RoutePolicy.MESSAGE_TOO_MANY_DIRECT, tooMany.message)
    }

    @Test fun persistedRulesAreRevalidatedBeforeRendering() {
        val injectedRule = RoutePrefs(
            mode = RouteMode.CN_DIRECT,
            rules = listOf("suffix,example.com,direct\"\n[gateway]\nenabled = true"),
        )
        assertThrows(RouteConfigException::class.java) { RoutePolicy.renderRoute(injectedRule) }
        val injectedDirect = RoutePrefs(
            mode = RouteMode.CN_DIRECT,
            direct = listOf("192.168.0.0/16\"]\n[apps]\nenabled = true"),
        )
        assertThrows(RouteConfigException::class.java) { RoutePolicy.renderRoute(injectedDirect) }
        val tooMany = RoutePrefs(mode = RouteMode.CN_DIRECT, rules = List(RoutePolicy.MAX_RULES + 1) { "suffix,d$it.example,direct" })
        assertThrows(RouteConfigException::class.java) { RoutePolicy.renderRoute(tooMany) }
    }

    // ---- persisted shape -------------------------------------------------------------

    @Test fun routePrefsCodecRoundTripsAllFields() {
        val prefs = RoutePrefs(
            mode = RouteMode.GLOBAL,
            rules = listOf("suffix,example.cn,direct", "keyword,tracker,block"),
            direct = listOf("192.168.0.0/16"),
            resolver = ResolverMode.CUSTOM,
            resolverAddress = "192.0.2.53",
        )
        val encoded = RoutePrefsCodec.encode(prefs)
        assertEquals(prefs, RoutePrefsCodec.decode(encoded))
        assertEquals("global", encoded[RoutePrefsCodec.MODE])
        assertEquals("custom", encoded[RoutePrefsCodec.RESOLVER])
        // Only the live keys are written; nothing from the retired legacy/custom fields.
        assertEquals(
            setOf(RoutePrefsCodec.MODE, RoutePrefsCodec.RULES, RoutePrefsCodec.DIRECT, RoutePrefsCodec.RESOLVER, RoutePrefsCodec.RESOLVER_ADDRESS),
            encoded.keys,
        )
    }

    @Test fun persistedRetiredResolverValuesFallBackToPublic() {
        // resolver="tunnel"/"config" were retired; a stored value must land on the default.
        assertEquals(ResolverMode.PUBLIC, ResolverMode.fromWire("tunnel"))
        assertEquals(ResolverMode.PUBLIC, RoutePrefsCodec.decode(mapOf(RoutePrefsCodec.RESOLVER to "config")).resolver)
        assertEquals(ResolverMode.PUBLIC, RoutePrefsCodec.decode(mapOf(RoutePrefsCodec.RESOLVER to "bogus")).resolver)
    }

    @Test fun routePrefsCodecFallsBackSafely() {
        val decoded = RoutePrefsCodec.decode(
            mapOf(
                RoutePrefsCodec.MODE to "bogus",
                RoutePrefsCodec.RULES to "not json",
                RoutePrefsCodec.DIRECT to "[\"10.0.0.0/8\"]",
                // A retired key a previous build may still have stored is ignored.
                "domesticCn" to "true",
                "legacyRoute" to "[route]",
            )
        )
        assertEquals(RouteMode.CN_DIRECT, decoded.mode)
        assertTrue(decoded.rules.isEmpty())
        assertEquals(listOf("10.0.0.0/8"), decoded.direct)
        assertEquals(ResolverMode.PUBLIC, decoded.resolver)
        assertEquals(RoutePrefs(), RoutePrefsCodec.decode(emptyMap()))
        // A persisted "custom" mode (retired) decodes to the default mode too.
        assertEquals(RouteMode.CN_DIRECT, RoutePrefsCodec.decode(mapOf(RoutePrefsCodec.MODE to "custom")).mode)
    }
    // ---- new contract: user rules first, legacy tables rejected ----------------------

    @Test fun userRulesAreRenderedBeforeTheBundledLists() {
        // The core picks the longest suffix and, at equal length, the rule written
        // first: a user rule that corrects a list entry of the same suffix length
        // must therefore precede the two bundled list lines.
        val prefs = RoutePrefs(
            mode = RouteMode.CN_DIRECT,
            rules = listOf("suffix,corp.internal,direct", "domain,api.example.com,proxy"),
            direct = listOf("10.0.0.0/8"),
        )
        val route = RoutePolicy.renderRoute(prefs)
        assertEquals(
            "[route]\ndomestic = \"cn\"\nsplit = \"client\"\nipv6 = \"block\"\n" +
                "rules = [\n  \"suffix,corp.internal,direct\",\n  \"domain,api.example.com,proxy\",\n" +
                "  \"list,cn-proxy.txt,proxy\",\n  \"list,cn-direct.txt,direct\",\n]\n" +
                "direct = [\n  \"10.0.0.0/8\",\n]\n",
            route,
        )
        val iUser = route.indexOf("\"suffix,corp.internal,direct\"")
        val iProxy = route.indexOf("\"list,cn-proxy.txt,proxy\"")
        val iDirect = route.indexOf("\"list,cn-direct.txt,direct\"")
        assertTrue(iUser < iProxy && iProxy < iDirect)
    }

    @Test fun defaultCnDirectStillBundlesBothLists() {
        // No user rules: the bundled lists must still be referenced, or the mode
        // would install nothing and route nothing.
        val route = RoutePolicy.renderRoute(RoutePrefs())
        assertTrue(route.contains("\"list,cn-proxy.txt,proxy\""))
        assertTrue(route.contains("\"list,cn-direct.txt,direct\""))
        assertFalse(route.contains("direct = ["))
    }

    @Test fun legacyTableIsRejectedNotMigrated() {
        val withRoute = client + "\n\n[route]\ndomestic = \"cn\"\n"
        val withNames = client + "\n\n[names]\nenabled = false\n"
        val spaced = client + "\n\n[route ]\ndomestic = \"cn\"\n"
        assertTrue(RouteToml.hasLegacyTable(withRoute))
        assertTrue(RouteToml.hasLegacyTable(withNames))
        assertTrue(RouteToml.hasLegacyTable(spaced))
        for (profile in listOf(withRoute, withNames, spaced)) {
            val e = assertThrows(RouteConfigException::class.java) { RouteToml.merge(profile, RoutePrefs()) }
            assertEquals(RouteToml.MESSAGE_LEGACY_TABLE, e.message)
        }
    }

    @Test fun cleanConnectionProfileHasNoLegacyTable() {
        assertFalse(RouteToml.hasLegacyTable(client))
        // A table-like line inside a quoted value or a comment is not a header.
        val tricky = client + "\n# [route] in a comment\npassword = \"x[route]y\"\n"
        assertFalse(RouteToml.hasLegacyTable(tricky))
        val merged = RouteToml.merge(client, RoutePrefs())
        assertTrue(merged.startsWith(client.trimEnd()))
        assertEquals(1, Regex("(?m)^\\[route]$").findAll(merged).count())
        assertEquals(1, Regex("(?m)^\\[names]$").findAll(merged).count())
        assertTrue(merged.contains("[names]\nenabled = true\n"))
    }

    @Test fun renderNamesFollowsTheMode() {
        assertEquals("[names]\nenabled = false\n", RoutePolicy.renderNames(RoutePrefs(mode = RouteMode.GLOBAL)))
        assertEquals("[names]\nenabled = true\n", RoutePolicy.renderNames(RoutePrefs(mode = RouteMode.CN_DIRECT)))
        for (mode in RouteMode.entries) {
            val policy = RoutePolicy.renderPolicy(RoutePrefs(mode = mode))
            assertEquals(1, Regex("(?m)^\\[route]$").findAll(policy).count())
            assertEquals(1, Regex("(?m)^\\[names]$").findAll(policy).count())
        }
    }
}