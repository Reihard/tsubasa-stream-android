package dev.reihard.tsubasa.stream

import java.net.URI

/**
 * Routing policy is owned by the App, not by the server enrollment. The server
 * TOML only carries connection settings (password, exits, tun-addr, transport,
 * FEC/obfs/streams); [RoutePolicy.renderRoute] produces the [route] section
 * that is merged in at connect time.
 */
enum class RouteMode(val wire: String) {
    /** All IPv4 traffic goes through the tunnel. */
    GLOBAL("global"),

    /** Networks registered in China go direct, everything else through the tunnel. */
    CN_DIRECT("cn"),

    /** User-authored Yamabiko name rules and extra direct IPv4 CIDRs. */
    CUSTOM("custom");

    companion object {
        fun fromWire(value: String): RouteMode? = entries.firstOrNull { it.wire == value }
    }
}

/**
 * Persistent routing preferences. [legacyRoute] / [legacyNames] are the verbatim
 * [route] / [names] sections of a pre-profile-policy enrollment: they are emitted
 * unchanged while the user has not replaced them from the custom rule editor, so
 * an old policy is never silently dropped or reinterpreted. [rules] and [direct]
 * are the editable custom lists; they are used only when no legacy section is
 * preserved.
 */
data class RoutePrefs(
    val mode: RouteMode = RouteMode.CN_DIRECT,
    val rules: List<String> = emptyList(),
    val direct: List<String> = emptyList(),
    val customDomesticCn: Boolean = false,
    val legacyRoute: String? = null,
    val legacyNames: String? = null,
)

/** A user-facing routing problem. Messages are fixed and never echo secrets. */
class RouteConfigException(message: String) : IllegalArgumentException(message)

/**
 * Validation and TOML rendering for the custom rule editor. It is deliberately
 * stricter than Yamabiko's parser: the App only emits the subset it can validate
 * exactly, so a malformed or injected value can never reach the TOML document.
 */
internal object RoutePolicy {
    const val MAX_RULES = 256
    const val MAX_DIRECT = 256
    const val MAX_RULE_CHARS = 1024
    const val MAX_EDITOR_CHARS = 64 * 1024
    const val MAX_ROUTE_BYTES = 256 * 1024

    const val MESSAGE_TOO_LONG = "自定义规则过长，请减少规则数量。"
    const val MESSAGE_TOO_MANY_RULES = "名称规则不能超过 256 条。"
    const val MESSAGE_TOO_MANY_DIRECT = "直连 CIDR 不能超过 256 条。"

    private const val RULE_FORMAT = "规则格式应为 kind,value,way（三段，逗号分隔）。"
    private const val RULE_KIND = "不支持的规则类型，仅支持 suffix、domain、keyword、list。"
    private const val RULE_WAY = "不支持的规则去向，仅支持 direct、proxy、block。"
    private const val RULE_DOMAIN = "suffix/domain 规则必须是有效域名（ASCII 字母、数字、连字符和点）。"
    private const val RULE_KEYWORD = "keyword 不能为空，且不能包含逗号、引号、反斜杠、# 或控制字符。"
    private const val RULE_LIST_SCHEME = "list 规则仅支持 https:// 文本规则集地址。"
    private const val RULE_LIST_URL = "list 地址必须是不含用户信息、片段或空白字符的有效 https URL。"
    private const val RULE_LENGTH = "单条规则不能超过 1024 个字符。"
    private const val DIRECT_FORMAT = "直连 CIDR 必须是 IPv4 网段，例如 192.168.0.0/16。"
    private const val DIRECT_PREFIX = "直连 CIDR 的前缀必须在 1..32 之间（/0 会绕过全部隧道）。"

    /** Parse one rule line into its canonical form, or throw a fixed message. */
    fun normalizeRule(raw: String): String {
        if (raw.length > MAX_RULE_CHARS) throw RouteConfigException(RULE_LENGTH)
        val parts = raw.split(',')
        if (parts.size != 3) throw RouteConfigException(RULE_FORMAT)
        val kind = when (parts[0].trim().lowercase()) {
            "suffix", "domain-suffix" -> "suffix"
            "domain", "full" -> "domain"
            "keyword", "domain-keyword" -> "keyword"
            "list" -> "list"
            "cidr", "ip-cidr", "ip" ->
                throw RouteConfigException("cidr 规则不受支持，请把 IP 网段填写到“直连 CIDR”。")
            else -> throw RouteConfigException(RULE_KIND)
        }
        val value = parts[1].trim()
        val way = when (parts[2].trim().lowercase()) {
            "direct" -> "direct"
            "proxy" -> "proxy"
            "block", "reject" -> "block"
            else -> throw RouteConfigException(RULE_WAY)
        }
        val normalized = when (kind) {
            "suffix" -> normalizeDomain(value, wildcard = true)
            "domain" -> normalizeDomain(value, wildcard = false)
            "keyword" -> normalizeKeyword(value)
            else -> normalizeListUrl(value)
        }
        return "$kind,$normalized,$way"
    }

    private fun normalizeDomain(raw: String, wildcard: Boolean): String {
        var value = raw.trim().lowercase()
        if (wildcard) {
            while (true) {
                value = when {
                    value.startsWith("*.") || value.startsWith("+.") -> value.substring(2)
                    value.startsWith(".") -> value.substring(1)
                    else -> break
                }
            }
        }
        if (value.endsWith(".")) value = value.dropLast(1)
        if (value.isEmpty() || value.length > 253) throw RouteConfigException(RULE_DOMAIN)
        for (label in value.split('.')) {
            if (label.isEmpty() || label.length > 63) throw RouteConfigException(RULE_DOMAIN)
            if (!label.all { it in 'a'..'z' || it in '0'..'9' || it == '-' }) {
                throw RouteConfigException(RULE_DOMAIN)
            }
            if (label.startsWith('-') || label.endsWith('-')) throw RouteConfigException(RULE_DOMAIN)
        }
        return value
    }

    private fun normalizeKeyword(raw: String): String {
        if (raw.isEmpty() || raw.length > 128) throw RouteConfigException(RULE_KEYWORD)
        if (raw.any { it.code < 0x20 || it.code == 0x7f || it == ',' || it == '"' || it == '\\' || it == '#' }) {
            throw RouteConfigException(RULE_KEYWORD)
        }
        return raw
    }

    private fun normalizeListUrl(raw: String): String {
        if (raw.length > MAX_RULE_CHARS) throw RouteConfigException(RULE_LENGTH)
        if (!raw.startsWith("https://", ignoreCase = true)) throw RouteConfigException(RULE_LIST_SCHEME)
        if (raw.any { it.code <= 0x20 || it.code == 0x7f || it == '"' || it == '\\' || it == '#' || it == ',' }) {
            throw RouteConfigException(RULE_LIST_URL)
        }
        val uri = try {
            URI(raw)
        } catch (_: Exception) {
            throw RouteConfigException(RULE_LIST_URL)
        }
        if (!uri.scheme.equals("https", ignoreCase = true) || uri.host.isNullOrBlank() ||
            uri.userInfo != null || uri.fragment != null || uri.isOpaque
        ) {
            throw RouteConfigException(RULE_LIST_URL)
        }
        return "https://" + raw.substring("https://".length)
    }

    /** Parse and canonicalize an IPv4 CIDR. /0 is rejected: it would bypass the tunnel entirely. */
    fun normalizeDirect(raw: String): String {
        val value = raw.trim()
        val slash = value.indexOf('/')
        if (slash <= 0 || slash != value.lastIndexOf('/')) throw RouteConfigException(DIRECT_FORMAT)
        val octets = value.substring(0, slash).split('.')
        if (octets.size != 4) throw RouteConfigException(DIRECT_FORMAT)
        var address = 0L
        for (octet in octets) {
            if (octet.isEmpty() || octet.length > 3 || octet.any { it !in '0'..'9' }) {
                throw RouteConfigException(DIRECT_FORMAT)
            }
            if (octet.length > 1 && octet.startsWith('0')) throw RouteConfigException(DIRECT_FORMAT)
            val n = octet.toInt()
            if (n !in 0..255) throw RouteConfigException(DIRECT_FORMAT)
            address = (address shl 8) or n.toLong()
        }
        val prefixText = value.substring(slash + 1)
        if (prefixText.isEmpty() || prefixText.length > 2 || prefixText.any { it !in '0'..'9' }) {
            throw RouteConfigException(DIRECT_FORMAT)
        }
        val prefix = prefixText.toInt()
        if (prefix !in 0..32) throw RouteConfigException(DIRECT_PREFIX)
        if (prefix == 0) throw RouteConfigException(DIRECT_PREFIX)
        val mask = if (prefix == 32) 0xFFFFFFFFL else (0xFFFFFFFFL shl (32 - prefix)) and 0xFFFFFFFFL
        val network = address and mask
        val host = (3 downTo 0).joinToString(".") { ((network shr (it * 8)) and 255).toString() }
        return "$host/$prefix"
    }

    /** One rule per line; blank lines and lines starting with # are ignored. */
    fun parseRulesText(text: String): List<String> {
        if (text.length > MAX_EDITOR_CHARS) throw RouteConfigException(MESSAGE_TOO_LONG)
        val out = ArrayList<String>()
        var lineNo = 0
        for (rawLine in text.lineSequence()) {
            lineNo++
            val line = rawLine.trim()
            if (line.isEmpty() || line.startsWith("#")) continue
            val normalized = try {
                normalizeRule(line)
            } catch (e: RouteConfigException) {
                throw RouteConfigException("第 $lineNo 行：${e.message}")
            }
            if (out.size >= MAX_RULES) throw RouteConfigException(MESSAGE_TOO_MANY_RULES)
            out.add(normalized)
        }
        return out.distinct()
    }

    /** One IPv4 CIDR per line; blank lines and lines starting with # are ignored. */
    fun parseDirectText(text: String): List<String> {
        if (text.length > MAX_EDITOR_CHARS) throw RouteConfigException(MESSAGE_TOO_LONG)
        val out = ArrayList<String>()
        var lineNo = 0
        for (rawLine in text.lineSequence()) {
            lineNo++
            val line = rawLine.trim()
            if (line.isEmpty() || line.startsWith("#")) continue
            val normalized = try {
                normalizeDirect(line)
            } catch (e: RouteConfigException) {
                throw RouteConfigException("第 $lineNo 行：${e.message}")
            }
            if (out.size >= MAX_DIRECT) throw RouteConfigException(MESSAGE_TOO_MANY_DIRECT)
            out.add(normalized)
        }
        return out.distinct()
    }

    /**
     * Render the complete [route] section for the selected mode. The two preset
     * modes always force split="client" and ipv6="block". Custom mode emits the
     * legacy section verbatim when one is still preserved; otherwise it builds a
     * section from validated rules/direct and the optional domestic="cn" choice.
     */
    fun renderRoute(prefs: RoutePrefs): String {
        val body = when (prefs.mode) {
            RouteMode.GLOBAL -> "[route]\ndomestic = \"none\"\nsplit = \"client\"\nipv6 = \"block\"\n"
            RouteMode.CN_DIRECT -> "[route]\ndomestic = \"cn\"\nsplit = \"client\"\nipv6 = \"block\"\n"
            RouteMode.CUSTOM -> renderCustom(prefs)
        }
        if (body.encodeToByteArray().size > MAX_ROUTE_BYTES) throw RouteConfigException(MESSAGE_TOO_LONG)
        return body
    }

    private fun renderCustom(prefs: RoutePrefs): String {
        val legacy = prefs.legacyRoute
        if (legacy != null) {
            val body = legacy.trim()
            if (!body.startsWith("[route]") || '\u0000' in body) {
                throw RouteConfigException(RouteToml.MESSAGE_LEGACY_MISSING)
            }
            return body + "\n"
        }
        if (prefs.rules.size > MAX_RULES) throw RouteConfigException(MESSAGE_TOO_MANY_RULES)
        if (prefs.direct.size > MAX_DIRECT) throw RouteConfigException(MESSAGE_TOO_MANY_DIRECT)
        // Re-validate: persisted values must never be able to inject TOML.
        val rules = prefs.rules.map { normalizeRule(it) }.distinct()
        val direct = prefs.direct.map { normalizeDirect(it) }.distinct()
        val sb = StringBuilder()
        sb.append("[route]\n")
        sb.append("domestic = \"").append(if (prefs.customDomesticCn) "cn" else "none").append("\"\n")
        sb.append("split = \"client\"\n")
        sb.append("ipv6 = \"block\"\n")
        if (rules.isNotEmpty()) {
            sb.append("rules = [\n")
            for (rule in rules) sb.append("  \"").append(rule).append("\",\n")
            sb.append("]\n")
        }
        if (direct.isNotEmpty()) {
            sb.append("direct = [\n")
            for (cidr in direct) sb.append("  \"").append(cidr).append("\",\n")
            sb.append("]\n")
        }
        return sb.toString()
    }

    /**
     * The `[names]` table that makes Yamabiko's name desk apply `route.rules` and
     * sort unlisted names by probe. A legacy `[names]` (typically the old server's
     * `enabled = false`) is emitted verbatim while the legacy policy is preserved;
     * every App-generated policy explicitly enables the desk, otherwise custom
     * name rules would be silently ignored.
     */
    fun renderNames(prefs: RoutePrefs): String {
        val legacy = prefs.legacyNames
        if (prefs.mode == RouteMode.CUSTOM && legacy != null) {
            val body = legacy.trim()
            if (!body.startsWith("[names]") || '\u0000' in body) {
                throw RouteConfigException(RouteToml.MESSAGE_LEGACY_NAMES_MISSING)
            }
            return body + "\n"
        }
        return "[names]\nenabled = true\n"
    }

    /** The complete routing block merged into the connection profile: [route] + [names]. */
    fun renderPolicy(prefs: RoutePrefs): String = renderRoute(prefs) + "\n" + renderNames(prefs)

    /**
     * Preferences after the user explicitly saves editable custom rules. Any
     * preserved legacy tables are replaced, never kept alongside the new rules.
     */
    fun customPrefs(rules: List<String>, direct: List<String>, domesticCn: Boolean): RoutePrefs =
        RoutePrefs(mode = RouteMode.CUSTOM, rules = rules, direct = direct, customDomesticCn = domesticCn)
}

/**
 * Pure TOML plumbing between the connection profile and the App-owned routing
 * policy. It never parses the whole document: it only recognises top-level
 * `[route]` and `[names]` table headers (outside arrays and multi-line strings),
 * keeps those sections verbatim for legacy migration and removes them before
 * merging.
 */
internal object RouteToml {
    const val MAX_MERGED_BYTES = 256 * 1024

    const val MESSAGE_LEGACY_MISSING = "旧配置中的 [route] 已损坏，无法按原样保留。请在“编辑自定义规则”中重新填写。"
    const val MESSAGE_LEGACY_NAMES_MISSING = "旧配置中的 [names] 已损坏，无法按原样保留。请在“编辑自定义规则”中重新填写。"
    const val MESSAGE_DUPLICATE_ROUTE = "配置中包含多个 [route] 表，无法迁移；请只保留一个 [route]。"
    const val MESSAGE_DUPLICATE_NAMES = "配置中包含多个 [names] 表，无法迁移；请只保留一个 [names]。"
    const val MESSAGE_MERGED_TOO_LONG = "合并分流规则后的配置超过 256 KiB 上限，请减少规则或配置内容。"
    const val MESSAGE_MIGRATED = "旧配置中的路由表（[route]/[names]）已迁移为“自定义规则”并原样保留；可在首页查看或切换分流模式。"

    /**
     * [connection] keeps every non-routing line verbatim; [route] and [names] are
     * the legacy routing sections, or null when the profile has no such table.
     */
    data class Split(val connection: String, val route: String?, val names: String? = null)

    data class Migration(val profile: String, val prefs: RoutePrefs, val migrated: Boolean)

    /** True when the profile contains a migratable `[route]` table. */
    fun hasRoute(profile: String): Boolean = try {
        split(profile).route != null
    } catch (_: RouteConfigException) {
        false
    }

    /** True when the profile carries a legacy [route] or [names] table to migrate. */
    fun hasLegacyRouting(profile: String): Boolean = try {
        val split = split(profile)
        split.route != null || split.names != null
    } catch (_: RouteConfigException) {
        false
    }

    fun split(profile: String): Split {
        val lines = profile.split("\n")
        val connection = StringBuilder()
        val captured = LinkedHashMap<String, String>()
        val current = StringBuilder()
        var capturing: String? = null
        var multiline = '\u0000'
        var arrayDepth = 0

        fun finishCapture() {
            val name = capturing ?: return
            val body = current.toString().trimEnd()
            if (body.isNotEmpty()) captured[name] = body
            current.setLength(0)
            capturing = null
        }

        fun advance(line: String) {
            var i = 0
            var inBasic = false
            var inLiteral = false
            var escaped = false
            while (i < line.length) {
                val c = line[i]
                if (multiline != '\u0000') {
                    val delimiter = if (multiline == '"') "\"\"\"" else "'''"
                    if (multiline == '"' && c == '\\') {
                        i += 2
                        continue
                    }
                    if (line.startsWith(delimiter, i)) {
                        multiline = '\u0000'
                        i += 3
                        continue
                    }
                    i++
                    continue
                }
                if (inBasic) {
                    when {
                        escaped -> {
                            escaped = false
                            i++
                        }
                        c == '\\' -> {
                            escaped = true
                            i++
                        }
                        c == '"' -> {
                            inBasic = false
                            i++
                        }
                        else -> i++
                    }
                    continue
                }
                if (inLiteral) {
                    if (c == '\'') inLiteral = false
                    i++
                    continue
                }
                when {
                    c == '#' -> return
                    c == '"' -> {
                        if (line.startsWith("\"\"\"", i)) {
                            multiline = '"'
                            i += 3
                        } else {
                            inBasic = true
                            i++
                        }
                    }
                    c == '\'' -> {
                        if (line.startsWith("'''", i)) {
                            multiline = '\''
                            i += 3
                        } else {
                            inLiteral = true
                            i++
                        }
                    }
                    c == '[' -> {
                        arrayDepth++
                        i++
                    }
                    c == ']' -> {
                        if (arrayDepth > 0) arrayDepth--
                        i++
                    }
                    else -> i++
                }
            }
        }

        for ((index, raw) in lines.withIndex()) {
            val line = raw.removeSuffix("\r")
            val topLevel = multiline == '\u0000' && arrayDepth == 0
            val header = if (topLevel) tableName(line.trimStart()) else null
            if (header != null) {
                if (header == "route" || header == "names") {
                    if (capturing == header || captured.containsKey(header)) {
                        throw RouteConfigException(
                            if (header == "route") MESSAGE_DUPLICATE_ROUTE else MESSAGE_DUPLICATE_NAMES
                        )
                    }
                    finishCapture()
                    capturing = header
                    current.append('[').append(header).append(']')
                    if (index != lines.lastIndex) current.append('\n')
                } else {
                    finishCapture()
                    connection.append(raw)
                    if (index != lines.lastIndex) connection.append('\n')
                }
                multiline = '\u0000'
                arrayDepth = 0
                continue
            }
            if (capturing != null) {
                current.append(line.trimEnd())
                if (index != lines.lastIndex) current.append('\n')
            } else {
                connection.append(raw)
                if (index != lines.lastIndex) connection.append('\n')
            }
            advance(line)
        }
        finishCapture()
        return Split(connection.toString(), captured["route"], captured["names"])
    }

    /**
     * Move legacy `[route]` / `[names]` tables out of the connection profile into
     * [RoutePrefs] as custom rules. The connection text keeps every other line;
     * the legacy sections are preserved verbatim and are emitted again by [merge].
     */
    fun migrate(profile: String, prefs: RoutePrefs): Migration {
        if (profile.isBlank()) return Migration(profile, prefs, false)
        val split = split(profile)
        val route = split.route
        val names = split.names
        if (route == null && names == null) return Migration(profile, prefs, false)
        val next = prefs.copy(
            mode = RouteMode.CUSTOM,
            rules = emptyList(),
            direct = emptyList(),
            customDomesticCn = false,
            legacyRoute = route,
            legacyNames = names,
        )
        val connection = split.connection.trimEnd()
        return Migration(if (connection.isEmpty()) connection else "$connection\n", next, true)
    }

    /**
     * Connection profile + the `[route]` and `[names]` for the current policy. Any
     * `[route]` / `[names]` still present in [profile] is removed first so the
     * merged TOML always has exactly one of each.
     */
    fun merge(profile: String, prefs: RoutePrefs): String {
        val connection = split(profile).connection.trimEnd()
        val policy = RoutePolicy.renderPolicy(prefs).trimEnd()
        val merged = if (connection.isEmpty()) "$policy\n" else "$connection\n\n$policy\n"
        if (merged.encodeToByteArray().size > MAX_MERGED_BYTES) {
            throw RouteConfigException(MESSAGE_MERGED_TOO_LONG)
        }
        return merged
    }

    /** Table name of a top-level TOML header line, or null when the line is not a header. */
    private fun tableName(trimmed: String): String? {
        if (!trimmed.startsWith("[")) return null
        val array = trimmed.startsWith("[[")
        val close = if (array) "]]" else "]"
        val start = if (array) 2 else 1
        val end = trimmed.indexOf(close, start)
        if (end < 0) return null
        val inner = trimmed.substring(start, end).trim()
        if (inner.isEmpty()) return null
        return inner.split('.').joinToString(".") { part ->
            val value = part.trim()
            if (value.length >= 2 && value.first() == '"' && value.last() == '"') {
                value.substring(1, value.length - 1)
            } else {
                value
            }
        }
    }
}
