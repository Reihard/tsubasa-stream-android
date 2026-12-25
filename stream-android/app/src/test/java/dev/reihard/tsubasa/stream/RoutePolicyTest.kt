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

    private val legacyRoute = """
        [route]
        domestic = "none"
        split = "client"
        direct = ["192.168.0.0/16"]
        rules = [
          "suffix,example.cn,direct",
          "domain,www.example.org,proxy",
        ]
    """.trimIndent()

    // ---- defaults and the three modes -------------------------------------------------

    @Test fun defaultsToCnDirect() {
        assertEquals(RouteMode.CN_DIRECT, RoutePrefs().mode)
        assertEquals(RouteMode.CN_DIRECT, RoutePrefsCodec.decode(emptyMap()).mode)
        assertEquals(RouteMode.CN_DIRECT, RouteMode.fromWire("cn"))
        assertEquals(RouteMode.GLOBAL, RouteMode.fromWire("global"))
        assertEquals(RouteMode.CUSTOM, RouteMode.fromWire("custom"))
        assertNull(RouteMode.fromWire("system"))
    }

    @Test fun presetModesRenderExactRoute() {
        assertEquals(
            "[route]\ndomestic = \"none\"\nsplit = \"client\"\nipv6 = \"block\"\n",
            RoutePolicy.renderRoute(RoutePrefs(mode = RouteMode.GLOBAL)),
        )
        assertEquals(
            "[route]\ndomestic = \"cn\"\nsplit = \"client\"\nipv6 = \"block\"\n",
            RoutePolicy.renderRoute(RoutePrefs(mode = RouteMode.CN_DIRECT)),
        )
    }

    @Test fun presetsIgnoreCustomAndLegacyFields() {
        val prefs = RoutePrefs(
            mode = RouteMode.GLOBAL,
            rules = listOf("suffix,example.cn,direct"),
            direct = listOf("192.168.0.0/16"),
            customDomesticCn = true,
            legacyRoute = "[route]\ndomestic = \"cn\"\nrules = [\"suffix,old.example,direct\"]\n",
        )
        val route = RoutePolicy.renderRoute(prefs)
        assertFalse(route.contains("example.cn"))
        assertFalse(route.contains("old.example"))
        assertFalse(route.contains("192.168"))
        assertTrue(route.contains("domestic = \"none\""))
        assertTrue(route.contains("split = \"client\""))
        assertTrue(route.contains("ipv6 = \"block\""))
        assertEquals(1, Regex("(?m)^\\[route]$").findAll(route).count())
    }

    @Test fun customModeRendersValidatedRulesAndDirect() {
        val prefs = RoutePrefs(
            mode = RouteMode.CUSTOM,
            rules = listOf(
                "suffix,Example.CN,direct",
                "domain,www.example.org,proxy",
                "keyword,tracker,block",
                "list,https://lists.example.org/cn.txt,direct",
            ),
            direct = listOf("192.168.1.5/16", "10.0.0.0/8"),
        )
        assertEquals(
            "[route]\n" +
                "domestic = \"none\"\n" +
                "split = \"client\"\n" +
                "ipv6 = \"block\"\n" +
                "rules = [\n" +
                "  \"suffix,example.cn,direct\",\n" +
                "  \"domain,www.example.org,proxy\",\n" +
                "  \"keyword,tracker,block\",\n" +
                "  \"list,https://lists.example.org/cn.txt,direct\",\n" +
                "]\n" +
                "direct = [\n" +
                "  \"192.168.0.0/16\",\n" +
                "  \"10.0.0.0/8\",\n" +
                "]\n",
            RoutePolicy.renderRoute(prefs),
        )
        assertTrue(RoutePolicy.renderRoute(prefs.copy(customDomesticCn = true)).contains("domestic = \"cn\""))
    }

    @Test fun customWithoutRulesKeepsSafeDefaults() {
        assertEquals(
            "[route]\ndomestic = \"none\"\nsplit = \"client\"\nipv6 = \"block\"\n",
            RoutePolicy.renderRoute(RoutePrefs(mode = RouteMode.CUSTOM)),
        )
    }

    // ---- merging with the connection profile -----------------------------------------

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
                "[route]\ndomestic = \"cn\"\nsplit = \"client\"\nipv6 = \"block\"\n\n[names]\nenabled = true\n"
            )
        )
    }

    @Test fun mergeWithoutLegacyRouteWorksForAllModes() {
        for (mode in RouteMode.entries) {
            val prefs = RoutePrefs(mode = mode)
            val merged = RouteToml.merge(client, prefs)
            assertTrue(mode.name, merged.startsWith(client.trimEnd()))
            assertEquals(mode.name, 1, Regex("(?m)^\\[route]$").findAll(merged).count())
            assertEquals(mode.name, 1, Regex("(?m)^\\[names]$").findAll(merged).count())
            assertTrue(mode.name, merged.endsWith(RoutePolicy.renderPolicy(prefs)))
        }
    }

    @Test fun mergingTwiceDoesNotDuplicateRoute() {
        for (mode in RouteMode.entries) {
            val prefs = RoutePrefs(mode = mode)
            val once = RouteToml.merge(client, prefs)
            val twice = RouteToml.merge(once, prefs)
            assertEquals(mode.name, once, twice)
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

    @Test fun routeTableInsideACommentIsNotMigrated() {
        val profile = "# [route]\ntun-addr = \"10.9.0.2/24\"\n# domestic = \"cn\"\n"
        assertFalse(RouteToml.hasRoute(profile))
        val migration = RouteToml.migrate(profile, RoutePrefs())
        assertFalse(migration.migrated)
        assertEquals(profile, migration.profile)
        assertEquals(RoutePrefs(), migration.prefs)
    }

    // ---- legacy migration ------------------------------------------------------------

    @Test fun newServerProfileWithoutRouteNeedsNoMigration() {
        val migration = RouteToml.migrate(client, RoutePrefs(mode = RouteMode.GLOBAL))
        assertFalse(migration.migrated)
        assertEquals(client, migration.profile)
        assertEquals(RouteMode.GLOBAL, migration.prefs.mode)
        assertNull(migration.prefs.legacyRoute)
        assertFalse(RouteToml.hasRoute(client))
    }

    @Test fun legacyRouteIsPreservedAsCustomWithoutDroppingAnything() {
        val profile = client + "\n\n" + legacyRoute + "\n\n[names]\nenabled = false\n"
        val migration = RouteToml.migrate(profile, RoutePrefs(mode = RouteMode.GLOBAL, rules = listOf("suffix,old.cn,direct")))
        assertTrue(migration.migrated)
        assertEquals(RouteMode.CUSTOM, migration.prefs.mode)
        assertEquals(legacyRoute, migration.prefs.legacyRoute)
        assertTrue(migration.prefs.rules.isEmpty())
        assertTrue(migration.prefs.direct.isEmpty())
        assertFalse(migration.prefs.customDomesticCn)
        assertEquals("[names]\nenabled = false", migration.prefs.legacyNames)

        // The connection profile keeps every non-routing line; [route] and [names]
        // moved into the routing preferences, not into the bin.
        assertFalse(migration.profile.contains("[route]"))
        assertFalse(migration.profile.contains("[names]"))
        for (line in client.lines().filter { it.isNotBlank() }) {
            assertTrue("missing connection line: $line", migration.profile.lines().contains(line))
        }

        // Connecting again emits both legacy sections verbatim, exactly once.
        val merged = RouteToml.merge(migration.profile, migration.prefs)
        assertEquals(1, Regex("(?m)^\\[route]$").findAll(merged).count())
        assertEquals(1, Regex("(?m)^\\[names]$").findAll(merged).count())
        assertTrue(merged.contains(legacyRoute))
        assertTrue(merged.contains("[names]\nenabled = false"))
        assertTrue(merged.contains("password = \"p#a=ss\""))
        assertTrue(merged.startsWith(client.trimEnd()))

        // Migrating the stripped profile a second time is a no-op.
        val again = RouteToml.migrate(migration.profile, migration.prefs)
        assertFalse(again.migrated)
        assertEquals(migration.profile, again.profile)
        assertEquals(migration.prefs, again.prefs)
    }

    @Test fun legacyRouteWithoutOtherSectionsIsStillPreserved() {
        val profile = "password = \"x\"\ntun-addr = \"10.9.0.2/24\"\n\n[route]\ndomestic = \"cn\"\nsplit = \"client\"\n"
        val migration = RouteToml.migrate(profile, RoutePrefs())
        assertTrue(migration.migrated)
        assertEquals("[route]\ndomestic = \"cn\"\nsplit = \"client\"", migration.prefs.legacyRoute)
        assertFalse(migration.profile.contains("[route]"))
        val merged = RouteToml.merge(migration.profile, migration.prefs)
        assertEquals(
            "password = \"x\"\ntun-addr = \"10.9.0.2/24\"\n\n[route]\ndomestic = \"cn\"\nsplit = \"client\"\n\n[names]\nenabled = true\n",
            merged,
        )
    }

    @Test fun legacyRouteKeepsItsOwnValuesUntilExplicitlyReplaced() {
        val legacy = "[route]\ndomestic = \"cn\"\nsplit = \"system\"\nipv6 = \"direct\"\nrules = [\"suffix,example.cn,direct\"]"
        val prefs = RoutePrefs(mode = RouteMode.CUSTOM, legacyRoute = legacy)
        val route = RoutePolicy.renderRoute(prefs)
        assertEquals(legacy + "\n", route)
        // Preset modes never reuse the legacy section.
        assertFalse(RoutePolicy.renderRoute(prefs.copy(mode = RouteMode.GLOBAL)).contains("ipv6 = \"direct\""))
    }

    @Test fun crlfProfileIsSplitAndMerged() {
        val profile = "password = \"x\"\r\ntun-addr = \"10.9.0.2/24\"\r\n\r\n[route]\r\ndomestic = \"none\"\r\nsplit = \"client\"\r\n\r\n[names]\r\nenabled = false\r\n"
        val migration = RouteToml.migrate(profile, RoutePrefs())
        assertTrue(migration.migrated)
        assertEquals("[route]\ndomestic = \"none\"\nsplit = \"client\"", migration.prefs.legacyRoute)
        assertFalse(migration.profile.contains("[route]"))
        assertFalse(migration.profile.contains("[names]"))
        assertEquals("[names]\nenabled = false", migration.prefs.legacyNames)
        assertTrue(migration.profile.contains("password = \"x\""))
        assertTrue(migration.profile.contains("tun-addr = \"10.9.0.2/24\""))
        val merged = RouteToml.merge(migration.profile, migration.prefs)
        assertEquals(1, Regex("(?m)^\\[route]$").findAll(merged).count())
        assertEquals(1, Regex("(?m)^\\[names]$").findAll(merged).count())
        assertTrue(merged.contains("[names]\nenabled = false"))
        assertTrue(merged.contains("password = \"x\""))
    }

    @Test fun routeSectionWithSpacedHeaderAndCommentIsRecognised() {
        val profile = "tun-addr = \"10.9.0.2/24\"\n\n[ route ] # legacy policy\nsplit = \"client\"\n"
        val migration = RouteToml.migrate(profile, RoutePrefs())
        assertTrue(migration.migrated)
        assertEquals("[route]\nsplit = \"client\"", migration.prefs.legacyRoute)
        assertFalse(migration.profile.contains("legacy policy"))
    }

    @Test fun duplicateRouteSectionsAreRejectedNotDropped() {
        val profile = "tun-addr = \"10.9.0.2/24\"\n\n[route]\ndomestic = \"none\"\n\n[route]\ndomestic = \"cn\"\n"
        val error = assertThrows(RouteConfigException::class.java) { RouteToml.split(profile) }
        assertEquals(RouteToml.MESSAGE_DUPLICATE_ROUTE, error.message)
        assertFalse(RouteToml.hasRoute(profile))
    }

    @Test fun legacyNamesOnlyProfileIsMigratedAndPreserved() {
        val profile = "password = \"x\"\ntun-addr = \"10.9.0.2/24\"\n\n[names]\nenabled = false\nauto = false\n"
        val migration = RouteToml.migrate(profile, RoutePrefs(mode = RouteMode.GLOBAL))
        assertTrue(migration.migrated)
        assertEquals(RouteMode.CUSTOM, migration.prefs.mode)
        assertNull(migration.prefs.legacyRoute)
        assertEquals("[names]\nenabled = false\nauto = false", migration.prefs.legacyNames)
        assertFalse(migration.profile.contains("[names]"))
        assertTrue(migration.profile.contains("password = \"x\""))
        assertTrue(migration.profile.contains("tun-addr = \"10.9.0.2/24\""))

        val merged = RouteToml.merge(migration.profile, migration.prefs)
        assertEquals(1, Regex("(?m)^\\[route]$").findAll(merged).count())
        assertEquals(1, Regex("(?m)^\\[names]$").findAll(merged).count())
        assertTrue(merged.contains("[names]\nenabled = false\nauto = false"))
        assertTrue(merged.contains("[route]\ndomestic = \"none\"\nsplit = \"client\"\nipv6 = \"block\""))
    }

    @Test fun generatedPoliciesEnableTheNamesDesk() {
        // New server profiles have no [names]; the App must turn the name desk on
        // itself, otherwise route.rules name rules would be silently ignored.
        for (mode in RouteMode.entries) {
            val policy = RoutePolicy.renderPolicy(RoutePrefs(mode = mode))
            assertTrue(mode.name, policy.endsWith("\n\n[names]\nenabled = true\n"))
            assertEquals(mode.name, 1, Regex("(?m)^\\[route]$").findAll(policy).count())
            assertEquals(mode.name, 1, Regex("(?m)^\\[names]$").findAll(policy).count())
        }
        val editable = RoutePrefs(mode = RouteMode.CUSTOM, rules = listOf("suffix,example.cn,direct"))
        assertTrue(RoutePolicy.renderPolicy(editable).endsWith("\n\n[names]\nenabled = true\n"))
    }

    @Test fun savingEditableCustomRulesReplacesLegacyTablesAndEnablesNames() {
        val next = RoutePolicy.customPrefs(
            listOf("suffix,example.cn,direct"),
            listOf("192.168.0.0/16"),
            true,
        )
        assertEquals(RouteMode.CUSTOM, next.mode)
        assertNull(next.legacyRoute)
        assertNull(next.legacyNames)
        assertEquals(listOf("suffix,example.cn,direct"), next.rules)
        assertEquals(listOf("192.168.0.0/16"), next.direct)
        assertTrue(next.customDomesticCn)
        val policy = RoutePolicy.renderPolicy(next)
        assertTrue(policy.contains("domestic = \"cn\""))
        assertTrue(policy.contains("\"suffix,example.cn,direct\""))
        assertTrue(policy.endsWith("\n\n[names]\nenabled = true\n"))
        assertFalse(policy.contains("enabled = false"))
    }

    @Test fun legacyNamesAreKeptForLegacyCustomButNotForPresets() {
        val legacy = RoutePrefs(
            mode = RouteMode.CUSTOM,
            legacyRoute = "[route]\ndomestic = \"none\"\nsplit = \"client\"\nrules = [\"suffix,legacy.example,direct\"]",
            legacyNames = "[names]\nenabled = false",
        )
        val policy = RoutePolicy.renderPolicy(legacy)
        assertTrue(policy.contains("suffix,legacy.example,direct"))
        assertTrue(policy.contains("[names]\nenabled = false"))
        assertFalse(policy.contains("enabled = true"))
        for (mode in listOf(RouteMode.GLOBAL, RouteMode.CN_DIRECT)) {
            val preset = RoutePolicy.renderPolicy(legacy.copy(mode = mode))
            assertTrue(mode.name, preset.contains("[names]\nenabled = true"))
            assertFalse(mode.name, preset.contains("enabled = false"))
            assertFalse(mode.name, preset.contains("legacy.example"))
        }
    }

    @Test fun legacyNamesMustBeANamesSection() {
        val error = assertThrows(RouteConfigException::class.java) {
            RoutePolicy.renderPolicy(RoutePrefs(mode = RouteMode.CUSTOM, legacyNames = "[route]\ndomestic = \"none\"\n"))
        }
        assertEquals(RouteToml.MESSAGE_LEGACY_NAMES_MISSING, error.message)
        val error2 = assertThrows(RouteConfigException::class.java) {
            RoutePolicy.renderPolicy(RoutePrefs(mode = RouteMode.CUSTOM, legacyNames = "[names]\n\u0000"))
        }
        assertEquals(RouteToml.MESSAGE_LEGACY_NAMES_MISSING, error2.message)
    }

    @Test fun duplicateNamesSectionsAreRejectedNotDropped() {
        val profile = "tun-addr = \"10.9.0.2/24\"\n\n[names]\nenabled = false\n\n[names]\nenabled = true\n"
        val error = assertThrows(RouteConfigException::class.java) { RouteToml.split(profile) }
        assertEquals(RouteToml.MESSAGE_DUPLICATE_NAMES, error.message)
        assertFalse(RouteToml.hasLegacyRouting(profile))
    }

    @Test fun namesSectionBeforeRouteAndOtherSectionsKeepTheirPlace() {
        val profile = """
            password = "x"
            tun-addr = "10.9.0.2/24"

            [fec]
            enabled = true

            [names]
            enabled = false

            [streams]
            tcp = true

            [route]
            domestic = "cn"
        """.trimIndent() + "\n"
        val split = RouteToml.split(profile)
        assertEquals("[names]\nenabled = false", split.names)
        assertEquals("[route]\ndomestic = \"cn\"", split.route)
        assertTrue(split.connection.contains("[fec]\nenabled = true"))
        assertTrue(split.connection.contains("[streams]\ntcp = true"))
        assertFalse(split.connection.contains("[route]"))
        assertFalse(split.connection.contains("[names]"))
        assertFalse(split.connection.contains("enabled = false"))

        val migration = RouteToml.migrate(profile, RoutePrefs())
        assertTrue(migration.migrated)
        val merged = RouteToml.merge(migration.profile, migration.prefs)
        assertTrue(merged.contains("[fec]\nenabled = true"))
        assertTrue(merged.contains("[streams]\ntcp = true"))
        assertTrue(merged.contains("[route]\ndomestic = \"cn\""))
        assertTrue(merged.contains("[names]\nenabled = false"))
        assertEquals(1, Regex("(?m)^\\[route]$").findAll(merged).count())
        assertEquals(1, Regex("(?m)^\\[names]$").findAll(merged).count())
    }

    @Test fun headerLikeLinesInsideArraysOrStringsDoNotEndTheRouteSection() {
        val route = """
            [route]
            domestic = "none"
            split = "client"
            rules = [
              "suffix,example.cn,direct",
              "keyword,[names],block",
            ]
        """.trimIndent()
        val profile = "password = \"x\"\ntun-addr = \"10.9.0.2/24\"\n\n" + route + "\n\n[names]\nenabled = false\n"
        val split = RouteToml.split(profile)
        assertEquals(route, split.route)
        assertEquals("[names]\nenabled = false", split.names)
        assertFalse(split.connection.contains("[names]"))
        assertFalse(split.connection.contains("rules = ["))

        val multilineRoute = "[route]\ndomestic = \"none\"\nnote = \"\"\"\n[names]\n\"\"\"\nrules = [\"suffix,example.cn,direct\"]"
        val profile2 = "tun-addr = \"10.9.0.2/24\"\n\n" + multilineRoute + "\n\n[names]\nenabled = false\n"
        val split2 = RouteToml.split(profile2)
        assertEquals(multilineRoute, split2.route)
        assertEquals("[names]\nenabled = false", split2.names)
        assertFalse(split2.connection.contains("[names]"))
    }

    @Test fun legacySectionThatIsNotARouteSectionIsRejected() {
        val error = assertThrows(RouteConfigException::class.java) {
            RoutePolicy.renderRoute(RoutePrefs(mode = RouteMode.CUSTOM, legacyRoute = "[names]\nenabled = false\n"))
        }
        assertEquals(RouteToml.MESSAGE_LEGACY_MISSING, error.message)
        val error2 = assertThrows(RouteConfigException::class.java) {
            RoutePolicy.renderRoute(RoutePrefs(mode = RouteMode.CUSTOM, legacyRoute = "[route]\n\u0000"))
        }
        assertEquals(RouteToml.MESSAGE_LEGACY_MISSING, error2.message)
    }

    // ---- custom rule validation ------------------------------------------------------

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
            mode = RouteMode.CUSTOM,
            rules = listOf("suffix,example.com,direct\"\n[gateway]\nenabled = true"),
        )
        assertThrows(RouteConfigException::class.java) { RoutePolicy.renderRoute(injectedRule) }
        val injectedDirect = RoutePrefs(
            mode = RouteMode.CUSTOM,
            direct = listOf("192.168.0.0/16\"]\n[apps]\nenabled = true"),
        )
        assertThrows(RouteConfigException::class.java) { RoutePolicy.renderRoute(injectedDirect) }
        val tooMany = RoutePrefs(mode = RouteMode.CUSTOM, rules = List(RoutePolicy.MAX_RULES + 1) { "suffix,d$it.example,direct" })
        assertThrows(RouteConfigException::class.java) { RoutePolicy.renderRoute(tooMany) }
    }

    // ---- persisted shape -------------------------------------------------------------

    @Test fun routePrefsCodecRoundTripsAllFields() {
        val prefs = RoutePrefs(
            mode = RouteMode.CUSTOM,
            rules = listOf("suffix,example.cn,direct", "keyword,tracker,block"),
            direct = listOf("192.168.0.0/16"),
            customDomesticCn = true,
            legacyRoute = "[route]\nrules = [\n  \"suffix,example.cn,direct\",\n]\n",
            legacyNames = "[names]\nenabled = false\nauto = false\n",
        )
        val encoded = RoutePrefsCodec.encode(prefs)
        assertEquals(prefs, RoutePrefsCodec.decode(encoded))
        assertEquals("custom", encoded[RoutePrefsCodec.MODE])
    }

    @Test fun routePrefsCodecRoundTripsEveryMode() {
        for (mode in RouteMode.entries) {
            val prefs = RoutePrefs(mode = mode)
            assertEquals(prefs, RoutePrefsCodec.decode(RoutePrefsCodec.encode(prefs)))
        }
    }

    @Test fun routePrefsCodecFallsBackSafely() {
        val decoded = RoutePrefsCodec.decode(
            mapOf(
                RoutePrefsCodec.MODE to "bogus",
                RoutePrefsCodec.RULES to "not json",
                RoutePrefsCodec.DIRECT to "[\"10.0.0.0/8\"]",
                RoutePrefsCodec.DOMESTIC_CN to "true",
                RoutePrefsCodec.LEGACY to "   ",
            )
        )
        assertEquals(RouteMode.CN_DIRECT, decoded.mode)
        assertTrue(decoded.rules.isEmpty())
        assertEquals(listOf("10.0.0.0/8"), decoded.direct)
        assertTrue(decoded.customDomesticCn)
        assertNull(decoded.legacyRoute)
        assertEquals(RoutePrefs(), RoutePrefsCodec.decode(emptyMap()))
    }
}
