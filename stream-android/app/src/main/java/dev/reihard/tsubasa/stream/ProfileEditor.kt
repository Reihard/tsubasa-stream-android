package dev.reihard.tsubasa.stream

import android.app.Application
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import dev.reihard.tsubasa.stream.enroll.EnrollDecodeResult
import dev.reihard.tsubasa.stream.enroll.EnrollPayload
import java.io.ByteArrayOutputStream
import java.io.InputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private const val MAX_SIZE = 256 * 1024

// Routing policy is not part of the example: it lives in the App's own settings.
private const val EXAMPLE = """# 修改密码、服务器地址和端口
password = ""
exits = ["home=server.example:15300"]

# 每台设备使用独立的隧道地址
tun-addr = "10.9.0.2/24"

# 与服务端的选项保持一致
[fec]
enabled = true

[obfs]
enabled = true
"""

private data class LoadedProfile(val profile: String, val prefs: RoutePrefs, val notice: String?)

/** How the current enrollment preview was opened. Never persisted or saved. */
enum class PreviewSource { SCANNER, CLIPBOARD }

/**
 * Draft, problem and preview markers of [ProfileEditor]. This is plain Compose
 * snapshot state without Android dependencies, so the enrollment import transition
 * (decode result -> editor state) is unit tested directly. The enrollment payload
 * and decoded TOML live only in memory here: nothing is logged, saved or put in
 * saved state, and no method saves or connects.
 */
internal class EnrollmentEditorState {
    var draft by mutableStateOf<String?>(null)
        private set
    var problem by mutableStateOf<String?>(null)
    var preview by mutableStateOf(false)
        private set
    var previewSource by mutableStateOf<PreviewSource?>(null)
        private set

    /** Clear the preview marker: imported files and manual edits are not previews. */
    fun edit(text: String?) {
        problem = null
        preview = false
        previewSource = null
        draft = text
    }

    /**
     * Shared enrollment path for the QR scanner and the clipboard. Decoding stays
     * pure; a malformed payload only sets the decoder's fixed message and keeps
     * [draft]. A decoded document opens the preview and is never saved or connected.
     */
    fun importEnrollment(raw: String, source: PreviewSource) {
        when (val decoded = EnrollPayload.decode(raw)) {
            is EnrollDecodeResult.Decoded -> {
                // Open the masked preview only: never save, never connect.
                edit(decoded.toml)
                preview = true
                previewSource = source
            }
            is EnrollDecodeResult.Invalid -> problem = decoded.message
        }
    }
}

// Keep drafts through rotations without putting credentials in a saved state Bundle.
class ProfileEditor(private val app: Application) : AndroidViewModel(app) {
    private val enrollment = EnrollmentEditorState()

    var profile by mutableStateOf("")
        private set
    val draft: String? get() = enrollment.draft
    var problem: String?
        get() = enrollment.problem
        set(value) { enrollment.problem = value }
    var busy by mutableStateOf(false)
        private set

    /**
     * True while [draft] is a freshly imported enrollment that has not been saved yet.
     * The UI then shows a read-only server summary (never the password) with an
     * explicit save confirmation instead of the raw TOML editor. Kept in the
     * ViewModel across rotation, never in saved state.
     */
    val preview: Boolean get() = enrollment.preview

    /** How the open preview was imported, or null outside an enrollment preview. */
    val previewSource: PreviewSource? get() = enrollment.previewSource

    /** App-owned routing policy, persisted separately from the connection profile. */
    var routePrefs by mutableStateOf(RoutePrefs())
        private set

    /** Migration notice for the dashboard; fixed text, never contains credentials. */
    var routeNotice by mutableStateOf<String?>(null)
        private set

    init {
        transfer("无法读取本机配置，请重新导入。") {
            val loaded = withContext(Dispatchers.IO) { loadAndMigrate() }
            profile = loaded.profile
            routePrefs = loaded.prefs
            routeNotice = loaded.notice
        }
    }

    /**
     * A stored profile from before routing moved into the App still has [route]
     * and/or [names]. Move both into custom preferences verbatim, then rewrite the
     * profile without them. Preferences are written first: a crash in between
     * simply repeats the migration on the next launch instead of losing the old
     * policy.
     */
    private fun loadAndMigrate(): LoadedProfile {
        val stored = ProfileStore.load(app).orEmpty()
        val prefs = try {
            RouteStore.load(app)
        } catch (_: Exception) {
            RoutePrefs()
        }
        if (stored.isBlank()) return LoadedProfile(stored, prefs, null)
        val split = try {
            RouteToml.split(stored)
        } catch (_: RouteConfigException) {
            // Invalid TOML (for example duplicate [route] tables) is left untouched;
            // the core will report it and the user can still edit the profile.
            return LoadedProfile(stored, prefs, null)
        }
        val legacyRoute = split.route
        val legacyNames = split.names
        if (legacyRoute == null && legacyNames == null) return LoadedProfile(stored, prefs, null)
        val migrated = prefs.copy(
            mode = RouteMode.CUSTOM,
            rules = emptyList(),
            direct = emptyList(),
            customDomesticCn = false,
            legacyRoute = legacyRoute,
            legacyNames = legacyNames,
        )
        RouteStore.save(app, migrated)
        val connection = split.connection.trimEnd()
        val storedProfile = if (connection.isEmpty()) connection else "$connection\n"
        ProfileStore.save(app, storedProfile)
        return LoadedProfile(storedProfile, migrated, RouteToml.MESSAGE_MIGRATED)
    }

    fun edit(text: String? = profile.ifBlank { EXAMPLE }) {
        enrollment.edit(text)
    }

    fun importFile(uri: Uri) {
        transfer("无法读取文件。请选择不超过 256 KiB 的 UTF-8 文本。") {
            val text = withContext(Dispatchers.IO) {
                require(uri.scheme == "content")
                val input = requireNotNull(app.contentResolver.openInputStream(uri))
                input.use { readProfile(it) }
            }
            edit(text)
        }
    }

    /**
     * Enrollment entry shared by the QR scanner and the clipboard. Decoding is pure
     * (no I/O, no logging); the decoded TOML only opens the existing preview/editor
     * screen. Saving and connecting remain explicit user actions, and a malformed
     * payload never changes the profile.
     */
    fun importEnrollment(raw: String, source: PreviewSource = PreviewSource.SCANNER) {
        if (busy) return
        enrollment.importEnrollment(raw, source)
    }

    /** True while the routing policy may change: no VPN session is starting or active. */
    fun routeEditable(): Boolean {
        val phase = VpnSession.state.value.phase
        return phase == Phase.IDLE || phase == Phase.ERROR
    }

    /** Switch the global / CN-direct / custom preset. Refused while a session exists. */
    fun setRouteMode(mode: RouteMode) {
        if (busy) return
        if (!routeEditable()) {
            problem = "连接期间不能切换分流模式，请先断开连接。"
            return
        }
        if (mode == routePrefs.mode) return
        applyRoutePrefs(routePrefs.copy(mode = mode))
    }

    /**
     * Validate and persist the editable custom rules. Returns a fixed error message
     * for the dialog, or null once the write has been accepted (the write itself
     * reports failures through [problem]). Saving replaces a preserved legacy
     * [route] only after the user explicitly chose to edit it.
     */
    fun saveCustomRoute(rulesText: String, directText: String, domesticCn: Boolean): String? {
        if (busy) return "请稍候，正在保存设置。"
        if (!routeEditable()) return "连接期间不能修改分流规则，请先断开连接。"
        val rules = try {
            RoutePolicy.parseRulesText(rulesText)
        } catch (e: RouteConfigException) {
            return e.message ?: "名称规则无效。"
        }
        val direct = try {
            RoutePolicy.parseDirectText(directText)
        } catch (e: RouteConfigException) {
            return e.message ?: "直连 CIDR 无效。"
        }
        // Replacing a preserved legacy [route]/[names] is explicit: the editable
        // rules replace both tables (the generated policy enables the name desk).
        val next = RoutePolicy.customPrefs(rules, direct, domesticCn)
        try {
            RoutePolicy.renderPolicy(next)
        } catch (e: RouteConfigException) {
            return e.message ?: "自定义规则无效。"
        }
        applyRoutePrefs(next)
        return null
    }

    /**
     * Final TOML handed to Yamabiko: the saved connection profile (never contains
     * [route]/[names] after migration) plus the routing tables generated for the
     * current mode.
     */
    fun mergedConfig(): String = RouteToml.merge(profile, routePrefs)

    private fun applyRoutePrefs(next: RoutePrefs) {
        transfer("无法保存分流设置，请检查设备存储空间后重试。") {
            withContext(Dispatchers.IO) { RouteStore.save(app, next) }
            routePrefs = next
            routeNotice = null
        }
    }

    fun save(clear: Boolean = false) {
        val text = if (clear) "" else (draft ?: return).removePrefix("\uFEFF")
        var migrated: RoutePrefs? = null
        var stored = text
        if (!clear) {
            problem = checkProfile(text)
            if (problem != null) return
            val split = try {
                RouteToml.split(text)
            } catch (e: RouteConfigException) {
                problem = e.message ?: "无法读取配置中的 [route]。"
                return
            }
            if (split.route != null || split.names != null) {
                // A saved/imported profile may still carry legacy routing tables
                // (old server enrollment or hand-edited TOML). Preserve them as custom.
                migrated = routePrefs.copy(
                    mode = RouteMode.CUSTOM,
                    rules = emptyList(),
                    direct = emptyList(),
                    customDomesticCn = false,
                    legacyRoute = split.route,
                    legacyNames = split.names,
                )
                val connection = split.connection.trimEnd()
                stored = if (connection.isEmpty()) connection else "$connection\n"
            }
        }
        val newProfile = stored
        val newPrefs = migrated
        transfer("保存失败，请检查设备存储空间后重试。") {
            withContext(Dispatchers.IO) {
                if (newPrefs != null) {
                    // Persist the preserved policy before removing it from the profile.
                    RouteStore.save(app, newPrefs)
                    ProfileStore.save(app, newProfile)
                } else {
                    ProfileStore.save(app, newProfile)
                }
            }
            if (newPrefs != null) {
                routePrefs = newPrefs
                routeNotice = RouteToml.MESSAGE_MIGRATED
            }
            profile = newProfile
            VpnSession.clearError()
            edit(null)
        }
    }

    private fun transfer(failure: String, action: suspend () -> Unit) {
        if (busy) return
        busy = true
        problem = null
        viewModelScope.launch {
            try {
                action()
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // A parser / content provider error may contain the plaintext configuration.
                problem = failure
            } finally {
                busy = false
            }
        }
    }
}

internal fun readProfile(input: InputStream): String {
    val buffer = ByteArray(8192)
    val bytes = ByteArrayOutputStream()
    while (true) {
        val count = input.read(buffer)
        if (count < 0) break
        require(count > 0 && bytes.size() + count <= MAX_SIZE)
        bytes.write(buffer, 0, count)
    }
    return bytes.toByteArray().decodeToString(throwOnInvalidSequence = true)
        .removePrefix("\uFEFF").also { require(it.isNotBlank() && '\u0000' !in it) }
}

// Catch common mistakes without duplicating the upstream TOML parser.
internal fun checkProfile(text: String): String? {
    if (text.encodeToByteArray().size > MAX_SIZE) return "配置文件不能超过 256 KiB。"
    if ('\u0000' in text) return "配置中包含无效字符。"
    val root = text.lineSequence().map { it.trim() }.takeWhile { !it.startsWith('[') }
        .filter { !it.startsWith('#') && '=' in it }
        .associate { it.substringBefore('=').trim() to it.substringAfter('=').trim() }
    fun present(key: String): Boolean {
        val value = root[key]?.substringBefore('#')?.trim().orEmpty()
        return value.isNotEmpty() && value != "\"\"" && value != "[]" &&
            !(value.startsWith('[') && value.endsWith(']') && value.drop(1).dropLast(1).isBlank())
    }
    return when {
        present("socks-listen") -> "VPN 模式不支持 socks-listen，请移除此项。"
        !present("tun-addr") -> "请在首个分节前填写 tun-addr，例如 10.9.0.2/24。"
        !present("nodes") && !present("exits") && !present("server") ->
            "请填写 exits、nodes 或 server。"
        !present("nodes") && root["exits"]?.substringBefore('#')?.contains("=server.example:") == true ->
            "请将示例地址 server.example 改为实际的服务器地址。"
        !present("nodes") && !present("password") -> "请填写与服务端一致的 password。"
        else -> null
    }
}
