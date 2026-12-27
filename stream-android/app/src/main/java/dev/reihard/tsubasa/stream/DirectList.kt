package dev.reihard.tsubasa.stream

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest

/**
 * Installs the App-bundled China domain list ([ASSET_NAME]) into the tunnel state
 * directory so the core can read it through a relative `route.rules` entry
 * ([ruleLine]). Yamabiko resolves relative list paths against the state directory
 * passed to `Mobile.startTunnel` and reads the file exactly once; a missing file
 * is a startup error, so [install] must run before the core starts.
 *
 * No Android API is used here: the caller supplies the asset opener (the service
 * passes `assets::open`) and, for tests, any other reader. The installed copy is
 * replaced atomically and only when its content differs from the asset, so calling
 * [install] on every connect is cheap and safe.
 */
internal object DirectList {
    /** Asset name under `app/src/main/assets/`. */
    const val ASSET_NAME = "cn-direct.txt"

    /** File name, relative to the state directory, referenced by [ruleLine]. */
    const val RULE_FILE = "cn-direct.txt"

    /**
     * The bundled foreign list (v2fly `geolocation-!cn`, MIT): names that must go
     * through the tunnel whatever a probe makes of their addresses. Without it
     * the core's `auto` probe judges a name by whether ANY address it resolves to
     * lies in the China table, and `google.com` / `youtube.com` resolve to
     * China-reachable Google nodes from a mainland vantage point, so they were
     * judged domestic and poisoned by a mainland resolver. The proxy rule is
     * written before the direct list so it wins where both could match.
     */
    const val PROXY_ASSET_NAME = "cn-proxy.txt"
    const val PROXY_RULE_FILE = "cn-proxy.txt"

    /** Fixed user-facing message; it never carries exception details. */
    const val MESSAGE_INSTALL_FAILED = "内置分流名单无法读取，请重新安装应用。"

    /** Fixed user-facing message when [ResolverMode.CUSTOM] holds no valid IPv4 literal. */
    const val MESSAGE_RESOLVER_INVALID = "DNS 入口地址必须是 IPv4 字面量，例如 10.10.0.254。"

    /**
     * The `route.rules` entry that makes the core read the installed list. The
     * relative path is resolved against the state directory passed to
     * `Mobile.startTunnel`; list entries are suffix rules and direct matches are
     * consulted before the names desk probe.
     */
    fun ruleLine(): String = "list,$RULE_FILE,direct"

    /**
     * The resolver addresses the Android system is to be given. Only a config
     * that carries the list rule gets a substitute; GLOBAL (no list, desk off)
     * keeps the core's `dns` as written. TUNNEL points the system at [TUNNEL_DNS];
     * CUSTOM must be an IPv4 literal or the fixed error is thrown — never a
     * hostname, since the system would have to resolve it before any DNS is in
     * place.
     */
    fun systemDns(config: String, prefs: RoutePrefs, configured: List<String>): List<String> {
        if (!config.contains(ruleLine()) || prefs.mode == RouteMode.GLOBAL) return configured
        return when (prefs.resolver) {
            ResolverMode.TUNNEL -> listOf(TUNNEL_DNS)
            ResolverMode.CUSTOM -> {
                val address = prefs.resolverAddress.trim()
                require(isIpv4Literal(address)) { MESSAGE_RESOLVER_INVALID }
                listOf(address)
            }
        }
    }

    /**
     * The system resolver address for [ResolverMode.TUNNEL]: the forwarder on the
     * exit server, bound to the tunnel network and reached only through the tunnel.
     * Deliberately NOT the tunnel gateway `10.10.0.1`: Yamabiko 313.05's mesh node
     * registers that address as its own DNS (`beside(own)`) and the names desk answers
     * every question sent there as direct, before any rule or probe — on the real
     * device that turned google.com into a poisoned direct answer. `.254` is the
     * last host of the /24, clear of the gateway, the client's own `.2` and the
     * next mesh node.
     */
    const val TUNNEL_DNS = "10.10.0.254"

    /** Strict dotted-quad: four 0..255 decimal octets, nothing else. */
    fun isIpv4Literal(value: String): Boolean {
        val parts = value.split('.')
        if (parts.size != 4) return false
        return parts.all { p ->
            p.isNotEmpty() && p.length <= 3 && p.all { it in '0'..'9' } && (p.toIntOrNull() ?: -1) in 0..255 &&
                (p.length == 1 || p[0] != '0')
        }
    }

    /**
     * Copy the bundled list into `stateDir/[RULE_FILE]`, atomically via a
     * temporary file in the same directory, and return the installed file. When
     * the target already holds the asset's content (same size and SHA-256) it is
     * left untouched.
     *
     * @param open reads an already installed file by absolute path; the default
     *   reads it from disk and tests may substitute an in-memory reader.
     * @param asset opens the bundled asset by name.
     */
    fun install(
        stateDir: File,
        open: (String) -> InputStream = { File(it).inputStream() },
        asset: (String) -> InputStream,
    ): File = installList(stateDir, ASSET_NAME, RULE_FILE, open, asset)

    /**
     * Install every bundled list the config references: the China direct list and
     * the foreign proxy list. Only the lists whose rule line appears in the
     * merged config are installed, so a mode without them never touches the assets.
     */
    fun installReferenced(stateDir: File, config: String, asset: (String) -> InputStream) {
        if (config.contains(ruleLine())) installList(stateDir, ASSET_NAME, RULE_FILE, asset = asset)
        if (config.contains(proxyRuleLine())) installList(stateDir, PROXY_ASSET_NAME, PROXY_RULE_FILE, asset = asset)
    }

    /** The `route.rules` entry that sends the bundled foreign list through the tunnel. */
    fun proxyRuleLine(): String = "list,$PROXY_RULE_FILE,proxy"

    /**
     * Generic installer for one bundled list file. [open] defaults to reading the
     * installed copy from disk.
     */
    fun installList(
        stateDir: File,
        assetName: String,
        fileName: String,
        open: (String) -> InputStream = { File(it).inputStream() },
        asset: (String) -> InputStream,
    ): File {
        val target = File(stateDir, fileName)
        val content = asset(assetName).use { it.readBytes() }
        if (target.isFile && sameContent(target, open, content)) return target

        if (!stateDir.isDirectory && !stateDir.mkdirs() && !stateDir.isDirectory) {
            throw IOException("cannot create the tunnel state directory")
        }
        val tmp = File(stateDir, "$fileName.tmp")
        try {
            tmp.outputStream().use { it.write(content) }
            replace(tmp, target)
        } catch (e: Exception) {
            tmp.delete()
            throw e
        }
        return target
    }

    /** True when the installed file has the asset's size and SHA-256. */
    private fun sameContent(target: File, open: (String) -> InputStream, content: ByteArray): Boolean {
        if (target.length() != content.size.toLong()) return false
        val installed = try {
            open(target.path).use { it.readBytes() }
        } catch (_: Exception) {
            // Unreadable or partially written copy: fall through and rewrite it.
            return false
        }
        if (installed.size != content.size) return false
        return MessageDigest.isEqual(sha256(installed), sha256(content))
    }

    private fun sha256(bytes: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(bytes)

    /** Atomically replace [target] with [tmp]; both live in the same directory. */
    private fun replace(tmp: File, target: File) {
        try {
            Files.move(
                tmp.toPath(),
                target.toPath(),
                StandardCopyOption.ATOMIC_MOVE,
                StandardCopyOption.REPLACE_EXISTING,
            )
        } catch (_: AtomicMoveNotSupportedException) {
            Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
        }
    }
}
