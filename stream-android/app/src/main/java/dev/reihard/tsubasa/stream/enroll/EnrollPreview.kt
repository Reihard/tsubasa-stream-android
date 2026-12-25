package dev.reihard.tsubasa.stream.enroll

/**
 * Display-only, best-effort summary of a decoded enrollment TOML.
 *
 * It intentionally carries no password, node URI or other credential-bearing value:
 * only the server endpoints (credentials stripped), tunnel address, DNS servers and
 * non-secret feature switches are kept so the confirmation screen can show the user
 * what they are about to save without revealing the secret.
 */
data class EnrollSummary(
    val servers: List<String>,
    val tunAddr: String?,
    val dns: List<String>,
    val fec: Boolean?,
    val obfs: Boolean?,
    val tcp: Boolean?,
    val udp: Boolean?,
    val routeSplit: String?,
    val routeDomestic: String?,
    val active: String?,
    val transport: String?,
    val hasPassword: Boolean,
)

object EnrollPreview {
    private const val MAX_LISTED = 8
    private const val MAX_VALUE_CHARS = 96

    fun summarize(toml: String): EnrollSummary {
        val top = LinkedHashMap<String, String>()
        val sections = LinkedHashMap<String, LinkedHashMap<String, String>>()
        var section = ""
        for (rawLine in toml.lineSequence()) {
            val line = rawLine.trim()
            if (line.isEmpty() || line.startsWith("#")) continue
            if (line.startsWith("[")) {
                section = line.trimStart('[').trimEnd(']').trim().lowercase()
                continue
            }
            val eq = line.indexOf('=')
            if (eq <= 0) continue
            val key = line.substring(0, eq).trim().lowercase()
            val value = stripComment(line.substring(eq + 1)).trim()
            if (key.isEmpty()) continue
            if (section.isEmpty()) {
                if (key !in top) top[key] = value
            } else {
                sections.getOrPut(section) { LinkedHashMap() }.let { if (key !in it) it[key] = value }
            }
        }

        val nodeTokens = quotedStrings(top["nodes"] ?: "")
        val servers = ArrayList<String>()
        fun addServers(value: String?) {
            if (value == null) return
            for (token in quotedStrings(value)) {
                val endpoint = sanitizeEndpoint(token) ?: continue
                if (servers.size < MAX_LISTED && endpoint !in servers) servers.add(endpoint)
            }
        }
        addServers(top["exits"])
        for (token in nodeTokens) {
            val endpoint = sanitizeEndpoint(token) ?: continue
            if (servers.size < MAX_LISTED && endpoint !in servers) servers.add(endpoint)
        }
        addServers(top["server"])

        return EnrollSummary(
            servers = servers,
            tunAddr = quotedStrings(top["tun-addr"] ?: "").firstOrNull()?.let(::cleanScalar),
            dns = quotedStrings(top["dns"] ?: "").mapNotNull(::cleanScalar).take(MAX_LISTED),
            fec = bool(sections["fec"]?.get("enabled")),
            obfs = bool(sections["obfs"]?.get("enabled")),
            tcp = bool(sections["streams"]?.get("tcp")),
            udp = bool(sections["streams"]?.get("udp")),
            routeSplit = quotedStrings(sections["route"]?.get("split") ?: "").firstOrNull()?.let(::cleanScalar),
            routeDomestic = quotedStrings(sections["route"]?.get("domestic") ?: "").firstOrNull()?.let(::cleanScalar),
            active = quotedStrings(top["active"] ?: "").firstOrNull()?.let(::cleanScalar),
            transport = quotedStrings(top["transport"] ?: "").firstOrNull()?.let(::cleanScalar),
            // A password may also be embedded in a node URI (`scheme://pw@host:port`).
            hasPassword = quotedStrings(top["password"] ?: "").any { it.isNotEmpty() } ||
                nodeTokens.any { '@' in it }
        )
    }

    /** Cuts an unquoted TOML comment while respecting basic and literal strings. */
    private fun stripComment(value: String): String {
        var inBasic = false
        var inLiteral = false
        var escaped = false
        for (i in value.indices) {
            val c = value[i]
            when {
                escaped -> escaped = false
                inBasic && c == '\\' -> escaped = true
                inBasic && c == '"' -> inBasic = false
                inLiteral && c == '\'' -> inLiteral = false
                !inBasic && !inLiteral && c == '"' -> inBasic = true
                !inBasic && !inLiteral && c == '\'' -> inLiteral = true
                !inBasic && !inLiteral && c == '#' -> return value.substring(0, i)
            }
        }
        return value
    }

    /** Extracts basic (`"..."`) and literal (`'...'`) string tokens from a value. */
    private fun quotedStrings(value: String): List<String> {
        val result = ArrayList<String>()
        var i = 0
        while (i < value.length) {
            val quote = value[i]
            if (quote != '"' && quote != '\'') {
                i++
                continue
            }
            val sb = StringBuilder()
            i++
            var closed = false
            while (i < value.length) {
                val c = value[i]
                if (quote == '"' && c == '\\' && i + 1 < value.length) {
                    val next = value[i + 1]
                    if (next == '"' || next == '\\') {
                        sb.append(next)
                        i += 2
                        continue
                    }
                }
                if (c == quote) {
                    closed = true
                    i++
                    break
                }
                sb.append(c)
                i++
            }
            if (closed) result.add(sb.toString())
        }
        return result
    }

    private fun bool(value: String?): Boolean? = when (value?.trim()?.lowercase()) {
        "true" -> true
        "false" -> false
        else -> null
    }

    /** Restricts a short scalar to printable ASCII; anything else is hidden. */
    private fun cleanScalar(value: String): String? {
        val v = value.trim()
        return v.takeIf {
            it.isNotEmpty() && it.length <= MAX_VALUE_CHARS && it.all { c -> c.code in 0x20..0x7E }
        }
    }

    /**
     * Keeps only host:port-ish endpoints. Exit names (`name=host:port`), URI schemes,
     * userinfo (`user:pass@`) and `#fragment` labels are stripped.
     */
    private fun sanitizeEndpoint(token: String): String? {
        var s = token.trim()
        val hash = s.indexOf('#')
        if (hash >= 0) s = s.substring(0, hash)
        val eq = s.indexOf('=')
        if (eq > 0) {
            val name = s.substring(0, eq)
            if (name.none { it == '/' || it == ':' || it == '@' }) s = s.substring(eq + 1)
        }
        val at = s.lastIndexOf('@')
        if (at >= 0) s = s.substring(at + 1)
        val scheme = s.indexOf("://")
        if (scheme >= 0) s = s.substring(scheme + 3)
        s = s.trim()
        return s.takeIf {
            it.isNotEmpty() && it.length <= 128 && it.all { c -> c.code in 0x21..0x7E }
        }
    }
}
