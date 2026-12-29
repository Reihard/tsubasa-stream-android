package dev.reihard.tsubasa.stream

import java.net.URI

/**
 * Routing policy is owned by the App, not by the server enrollment. The server
 * TOML only carries connection settings (password, exits, tun-addr, transport,
 * FEC/obfs/streams); [RoutePolicy.renderRoute] produces the [route] section
 * that is merged in at connect time.
 *
 * Exclave-style policy: user rules come first, then the bundled foreign domain
 * list (proxy) and the bundled China domain list (direct); the core's China-IP
 * table is the IP fallback and unmatched -> proxy. The App owns the policy, the
 * core only executes it. [RoutePolicy.renderNames] enables the names desk for CN
 * direct; global mode keeps it off.
 */
enum class RouteMode(val wire: String) {
    /** All IPv4 traffic goes through the tunnel. */
    GLOBAL("global"),

    /**
     * The bundled China domain list goes direct, the core's China-IP table is
     * the IP fallback, and everything else goes through the tunnel. User rules
     * and extra direct IPv4 CIDRs are layered on top of the bundled lists.
     */
    CN_DIRECT("cn");

    companion object {
        fun fromWire(v: String): RouteMode? = entries.firstOrNull { it.wire == v }
    }
}

/**
 * Persistent routing preferences. [rules] are user rules ("kind,value,way")
 * and [direct] are user IPv4 CIDRs; in CN direct mode they are emitted ahead of
 * the bundled lists so a user rule can override a list entry. [resolver] and
 * [resolverAddress] choose the DNS address the App hands the Android system in
 * list mode (see [DirectList.systemDns]).
 */
data class RoutePrefs(
    val mode: RouteMode = RouteMode.CN_DIRECT,
    val rules: List<String> = emptyList(),      // user rules, each "kind,value,way"
    val direct: List<String> = emptyList(),     // user IPv4 CIDRs
    val resolver: ResolverMode = ResolverMode.PUBLIC,
    val resolverAddress: String = "",
)

/**
 * Which DNS address the App hands the Android system in list mode (CN direct
 * with the bundled lists). The core's own `dns` line is never changed; this only
 * decides where the system's plain questions are sent so the names desk can read
 * them — see [DirectList.systemDns].
 */
enum class ResolverMode(val wire: String) {
    /**
     * Public resolvers that serve plain UDP 53 without a DoT certificate on TCP
     * 853 ([DirectList.PUBLIC_DNS]). Handed to the system only in list mode so
     * Android keeps its questions in plain UDP where the names desk reads them.
     */
    PUBLIC("public"),

    /** An address the user runs, or a public resolver that serves no DoT on 853. */
    CUSTOM("custom");

    companion object {
        /** Unknown or retired values ("tunnel", "config", null) read as PUBLIC. */
        fun fromWire(v: String?): ResolverMode =
            if (v == CUSTOM.wire) CUSTOM else PUBLIC
    }
}

/** A user-facing routing problem. Messages are fixed and never echo secrets. */
class RouteConfigException(message: String) : IllegalArgumentException(message)

/**
 * Validation and TOML rendering for the routing policy editor. It is deliberately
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
     * Render the complete [route] section for the selected mode. Both modes
     * always force split="client" and ipv6="block". CN direct always references
     * the bundled lists ([DirectList.proxyRuleLine] and [DirectList.ruleLine]);
     * their relative paths are resolved against the state directory, so the list
     * files must be installed before the core starts. User rules, when present,
     * are emitted ahead of the bundled lists (see [renderCnDirect]).
     */
    fun renderRoute(prefs: RoutePrefs): String {
        val body = when (prefs.mode) {
            RouteMode.GLOBAL -> "[route]\ndomestic = \"none\"\nsplit = \"client\"\nipv6 = \"block\"\n"
            RouteMode.CN_DIRECT -> renderCnDirect(prefs)
        }
        if (body.encodeToByteArray().size > MAX_ROUTE_BYTES) throw RouteConfigException(MESSAGE_TOO_LONG)
        return body
    }

    /**
     * CN direct: `domestic = "cn"` plus the bundled lists, with the user's rules
     * and extra direct CIDRs layered on top.
     */
    private fun renderCnDirect(prefs: RoutePrefs): String {
        if (prefs.rules.size > MAX_RULES) throw RouteConfigException(MESSAGE_TOO_MANY_RULES)
        if (prefs.direct.size > MAX_DIRECT) throw RouteConfigException(MESSAGE_TOO_MANY_DIRECT)
        // Re-validate: persisted values must never be able to inject TOML.
        val rules = prefs.rules.map { normalizeRule(it) }.distinct()
        val direct = prefs.direct.map { normalizeDirect(it) }.distinct()
        val sb = StringBuilder()
        sb.append("[route]\ndomestic = \"cn\"\nsplit = \"client\"\nipv6 = \"block\"\n")
        sb.append("rules = [\n")
        // User rules come first: the core picks the longest matching suffix and,
        // at equal length, the rule written first wins. A user rule that corrects
        // a bundled list entry of the same suffix length must therefore precede
        // the list lines. The proxy list stays ahead of the direct list so a
        // foreign name is never judged domestic where both lists could match.
        for (rule in rules) sb.append("  \"").append(rule).append("\",\n")
        sb.append("  \"").append(DirectList.proxyRuleLine()).append("\",\n")
        sb.append("  \"").append(DirectList.ruleLine()).append("\",\n")
        sb.append("]\n")
        if (direct.isNotEmpty()) {
            sb.append("direct = [\n")
            for (cidr in direct) sb.append("  \"").append(cidr).append("\",\n")
            sb.append("]\n")
        }
        return sb.toString()
    }

    /**
     * The `[names]` table that tells Yamabiko's names desk how to classify names.
     *
     * - GLOBAL: desk off; all traffic goes through the tunnel and there is no
     *   probe delay on the first DNS resolution of each domain.
     * - CN_DIRECT: desk on. The bundled lists decide the names they cover before
     *   the probe is ever consulted; names they do not cover keep the core's
     *   default `auto` probe, asked from inside the tunnel.
     */
    fun renderNames(prefs: RoutePrefs): String = when (prefs.mode) {
        RouteMode.GLOBAL -> "[names]\nenabled = false\n"
        RouteMode.CN_DIRECT -> "[names]\nenabled = true\n"
    }

    /** The complete routing block merged into the connection profile: [route] + [names]. */
    fun renderPolicy(prefs: RoutePrefs): String = renderRoute(prefs) + "\n" + renderNames(prefs)
}

/**
 * Pure TOML plumbing between the connection profile and the App-owned routing
 * policy. It never parses the whole document: it only recognises top-level
 * `[route]` and `[names]` table headers (outside arrays and multi-line strings).
 * Server-generated profiles must not contain those tables; a profile that still
 * carries one is rejected as an old server's output.
 */
internal object RouteToml {
    const val MAX_MERGED_BYTES = 256 * 1024

    const val MESSAGE_LEGACY_TABLE = "该配置包含旧版服务端的 [route]/[names] 表，请升级服务端后重新生成配置。"
    const val MESSAGE_MERGED_TOO_LONG = "合并分流规则后的配置超过 256 KiB 上限，请减少规则或配置内容。"

    /** True when [profile] has a top-level `[route]` or `[names]` table header. */
    fun hasLegacyTable(profile: String): Boolean =
        topLevelTableNames(profile).any { it == "route" || it == "names" }

    /**
     * Connection profile + the `[route]` and `[names]` for the current policy.
     * A profile that still carries a `[route]` or `[names]` table is an old
     * server-generated profile and is rejected: routing policy belongs to the App.
     */
    fun merge(profile: String, prefs: RoutePrefs): String {
        if (hasLegacyTable(profile)) throw RouteConfigException(MESSAGE_LEGACY_TABLE)
        val connection = profile.trimEnd()
        val policy = RoutePolicy.renderPolicy(prefs).trimEnd()
        val merged = if (connection.isEmpty()) "$policy\n" else "$connection\n\n$policy\n"
        if (merged.encodeToByteArray().size > MAX_MERGED_BYTES) {
            throw RouteConfigException(MESSAGE_MERGED_TOO_LONG)
        }
        return merged
    }

    /**
     * Every top-level table header in [profile], outside arrays and multi-line
     * strings. Duplicates are reported as they appear: callers only check
     * presence, so a duplicated legacy table is simply detected, not rejected.
     */
    private fun topLevelTableNames(profile: String): List<String> {
        val headers = ArrayList<String>()
        var multiline = '\u0000'
        var arrayDepth = 0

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

        for (raw in profile.split("\n")) {
            val line = raw.removeSuffix("\r")
            val topLevel = multiline == '\u0000' && arrayDepth == 0
            val header = if (topLevel) tableName(line.trimStart()) else null
            if (header != null) {
                headers.add(header)
                multiline = '\u0000'
                arrayDepth = 0
                continue
            }
            advance(line)
        }
        return headers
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
