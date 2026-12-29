package dev.reihard.tsubasa.stream

import android.Manifest
import android.content.ClipboardManager
import android.content.pm.PackageManager
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.view.View
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.Image
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.LocalSaveableStateRegistry
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.Dp
import dev.reihard.tsubasa.stream.enroll.EnrollPreview
import dev.reihard.tsubasa.stream.qr.QrScannerScreen
import java.util.Locale

class MainActivity : ComponentActivity() {
    private val editor by viewModels<ProfileEditor>()
    private val files = registerForActivityResult(ActivityResultContracts.OpenDocument()) {
        if (it != null) editor.importFile(it)
    }
    private val notifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) { }
    private val consent = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) {
        if (it.resultCode == RESULT_OK) connect(authorized = true)
        else editor.problem = "未获得 VPN 授权，请在连接时允许系统请求。"
    }
    // The scanner is an in-activity Compose screen (dev.reihard.tsubasa.stream.qr), not a
    // separate Activity: the raw URI and decoded TOML stay in memory and never pass through
    // an Intent, logs or saved state. Only the scanned text reaches importScannedEnrollment.
    // Clipboard paste uses the same seam and never clears the user's clipboard.

    /**
     * QR enrollment seam for the stream-qr scanner UI. The payload is decoded and opened
     * in the existing preview/editor screen; nothing is saved or connected until the user
     * confirms. Unknown or malformed payloads only produce a fixed error message.
     */
    internal fun importScannedEnrollment(raw: String) {
        editor.importEnrollment(raw)
    }

    /**
     * Clipboard enrollment entry. The clipboard text is held in a local only and handed
     * to the shared [ProfileEditor.importEnrollment] seam: it is never logged, never
     * remembered in saved state, and the system clipboard is left untouched. This is
     * not gated on the enrollment prefix; an empty or foreign clip is rejected by the
     * decoder with its fixed message.
     */
    private fun importClipboardEnrollment() {
        val raw = try {
            getSystemService(ClipboardManager::class.java)
                ?.primaryClip?.takeIf { it.itemCount > 0 }
                ?.getItemAt(0)?.coerceToText(this)?.toString()
        } catch (_: Exception) {
            // Never surface clipboard/provider exception details; the decoder answers
            // with its fixed message for the empty fallback below.
            null
        }.orEmpty()
        editor.importEnrollment(raw, PreviewSource.CLIPBOARD)
    }

    private fun connect(authorized: Boolean = false) {
        if (editor.profile.isBlank()) {
            editor.problem = "请等待配置加载后重新连接。"
            return
        }
        // A routing-policy write may still be in flight; never connect with stale prefs.
        if (editor.busy) return
        editor.problem = null
        // The App owns the routing policy: merge it into the connection profile
        // here, in memory. The merged TOML never leaves the process.
        val config = try {
            editor.mergedConfig()
        } catch (e: RouteConfigException) {
            editor.problem = e.message ?: "分流规则无效，请在首页检查分流设置。"
            return
        }
        try {
            val request = VpnService.prepare(this)
            if (request != null) {
                if (authorized) editor.problem = "系统未授予 VPN 权限，请检查其他 VPN 的常开设置。"
                else consent.launch(request)
                return
            }
            VpnSession.connect(this, config, editor.routePrefs.resolver, editor.routePrefs.resolverAddress)
        } catch (_: RuntimeException) {
            editor.problem = "无法启动 VPN，请检查系统 VPN 设置。"
            return
        }
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            !getPreferences(MODE_PRIVATE).getBoolean("askedNotifications", false)
        ) {
            // Optional. The foreground service also works with notifications disabled.
            getPreferences(MODE_PRIVATE).edit().putBoolean("askedNotifications", true).apply()
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        window.decorView.importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
        setContent {
            val state by VpnSession.state.collectAsState()
            val draft = editor.draft
            var scanning by remember { mutableStateOf(false) }
            val dark = isSystemInDarkTheme()
            val colors = if (dark) {
                darkColorScheme(
                    primary = Color(0xFF83DB9A), onPrimary = Color(0xFF003918),
                    surface = Color(0xFF101511), onSurface = Color(0xFFE0E8DF),
                    onSurfaceVariant = Color(0xFFBFCAC0), outlineVariant = Color(0xFF404A42)
                )
            } else {
                lightColorScheme(
                    primary = Color(0xFF126A36), onPrimary = Color.White,
                    surface = Color(0xFFFAFCF8), onSurface = Color(0xFF162019),
                    onSurfaceVariant = Color(0xFF47554A), outlineVariant = Color(0xFFCED9CE)
                )
            }
            MaterialTheme(colorScheme = colors) {
                Surface(Modifier.fillMaxSize()) {
                    BoxWithConstraints(Modifier.safeDrawingPadding(), contentAlignment = Alignment.TopCenter) {
                        val height = maxHeight
                        // Keep the scanned payload, preview and TOML out of screenshots and recents.
                        val secure = scanning || draft != null
                        DisposableEffect(secure) {
                            if (secure) window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                            else window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                            onDispose { if (secure) window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE) }
                        }
                        when {
                            scanning -> CompositionLocalProvider(LocalSaveableStateRegistry provides null) {
                                QrScannerScreen(
                                    onBack = { scanning = false },
                                    onEnrollment = { raw ->
                                        // Only the scanned text crosses into the existing import seam.
                                        scanning = false
                                        importScannedEnrollment(raw)
                                    }
                                )
                            }
                            draft == null -> Dashboard(
                                height, state, editor, { connect() }, { VpnSession.disconnect(this@MainActivity) },
                                importFile = {
                                    try {
                                        files.launch(arrayOf("*/*"))
                                    } catch (_: RuntimeException) {
                                        editor.problem = "无法打开文件选择器，请手动填写配置。"
                                    }
                                },
                                scan = {
                                    editor.problem = null
                                    scanning = true
                                },
                                paste = { importClipboardEnrollment() }
                            )
                            else -> CompositionLocalProvider(LocalSaveableStateRegistry provides null) {
                                ConfigScreen(editor, draft)
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
@OptIn(ExperimentalLayoutApi::class)
private fun Dashboard(
    height: Dp,
    state: VpnState,
    editor: ProfileEditor,
    connect: () -> Unit,
    disconnect: () -> Unit,
    importFile: () -> Unit,
    scan: () -> Unit,
    paste: () -> Unit
) {
    val ready = editor.profile.isNotBlank()
    val active = state.phase != Phase.IDLE && state.phase != Phase.ERROR
    val status = when (state.phase) {
        Phase.IDLE -> "未连接"
        Phase.CONNECTING -> "正在连接"
        Phase.CONNECTED -> "已连接"
        Phase.STOPPING -> "正在断开"
        Phase.ERROR -> "连接失败"
    }
    val scheme = MaterialTheme.colorScheme
    val type = MaterialTheme.typography
    val enabled = !editor.busy && !active
    val short = height < 480.dp
    Column(
        Modifier.widthIn(max = 560.dp).fillMaxWidth().verticalScroll(rememberScrollState())
            .heightIn(min = height).padding(horizontal = 24.dp, vertical = if (short) 8.dp else 20.dp),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Image(painterResource(R.drawable.ic_launcher), null, Modifier.size(40.dp))
            Spacer(Modifier.width(10.dp))
            Column {
                Text("Tsubasa", style = type.headlineSmall, fontWeight = FontWeight.Bold)
                Text("流模式", style = type.bodySmall, color = scheme.onSurfaceVariant)
            }
        }
        if (editor.busy) LinearProgressIndicator(Modifier.fillMaxWidth().padding(top = 12.dp))
        if (!short) {
            Spacer(Modifier.height(48.dp))
            ConnectionTrack(state.phase)
            Spacer(Modifier.height(20.dp))
        }
        Text(
            status,
            Modifier.semantics { heading(); liveRegion = LiveRegionMode.Polite },
            style = type.headlineMedium,
            fontWeight = FontWeight.SemiBold,
            color = when (state.phase) {
                Phase.CONNECTED -> scheme.primary
                Phase.ERROR -> scheme.error
                else -> scheme.onSurface
            }
        )
        Spacer(Modifier.height(8.dp))
        val problem = editor.problem ?: state.detail.takeIf { state.phase == Phase.ERROR && it.isNotEmpty() }
        if (problem != null) {
            Problem(problem)
        } else if (state.phase == Phase.CONNECTED) {
            Row(Modifier.fillMaxWidth().padding(top = 8.dp)) {
                Traffic("已接收", state.received, Modifier.weight(1f))
                Traffic("已发送", state.sent, Modifier.weight(1f))
            }
        } else {
            Text(
                when {
                    state.phase == Phase.CONNECTING -> state.detail.ifEmpty { "正在与服务器建立隧道" }
                    state.phase == Phase.STOPPING -> "正在关闭隧道"
                    ready -> "已保存本机配置"
                    editor.busy -> "正在读取配置"
                    else -> "扫码或导入 Tsubasa 流模式配置后即可连接"
                },
                textAlign = TextAlign.Center, color = scheme.onSurfaceVariant, style = type.bodyLarge
            )
        }

        Spacer(Modifier.height(if (short) 12.dp else 32.dp))
        val action = Modifier.fillMaxWidth().heightIn(min = 52.dp)
        val button = when {
            active -> disconnect
            ready -> connect
            else -> scan
        }
        Button(
            onClick = button, modifier = action,
            enabled = if (active) state.phase != Phase.STOPPING else enabled
        ) {
            Text(
                when (state.phase) {
                    Phase.CONNECTING -> "取消连接"
                    Phase.CONNECTED, Phase.STOPPING -> "断开连接"
                    else -> if (ready) "连接 VPN" else "扫码连接"
                },
                style = type.titleMedium
            )
        }
        if (!active) {
            Spacer(Modifier.height(8.dp))
            if (ready) {
                OutlinedButton(onClick = { editor.edit() }, modifier = action, enabled = enabled) {
                    Text("查看和编辑配置", style = type.titleMedium)
                }
                FlowRow(
                    Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.Center,
                    verticalArrangement = Arrangement.Center,
                ) {
                    TextButton(onClick = scan, enabled = enabled) { Text("扫码更换配置") }
                    TextButton(onClick = importFile, enabled = enabled) { Text("导入其他配置") }
                    TextButton(onClick = paste, enabled = enabled) { Text("粘贴配置码") }
                }
            } else {
                OutlinedButton(onClick = importFile, modifier = action, enabled = enabled) {
                    Text("导入配置文件", style = type.titleMedium)
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Center) {
                    TextButton(onClick = { editor.edit() }, enabled = enabled) { Text("按示例手动填写") }
                    TextButton(onClick = paste, enabled = enabled) { Text("粘贴配置码") }
                }
            }
        }
        Spacer(Modifier.height(28.dp))
        RouteModeSection(state, editor, enabled)
        Spacer(Modifier.height(if (short) 12.dp else 20.dp))
        HorizontalDivider()
        Spacer(Modifier.height(20.dp))
        Text(
            when {
                active -> "VPN 运行期间不能切换分流模式或修改配置，请先断开连接。"
                ready -> "配置仅保存在本机。首次连接时，请允许 Android 建立 VPN 连接。"
                else -> "请使用“扫码连接”扫描管理员提供的配置二维码，或导入可信的 TOML 文件。二维码与配置文件包含密码，请勿分享或截图。"
            },
            Modifier.fillMaxWidth(), style = type.bodyMedium, color = scheme.onSurfaceVariant
        )
        Spacer(Modifier.weight(1f))
        Text(
            "Tsubasa 流模式 · Yamabiko 核心 ${BuildConfig.CORE_VERSION}",
            Modifier.padding(top = 28.dp), style = type.bodySmall, color = scheme.onSurfaceVariant
        )
    }
}

@Composable
private fun Traffic(label: String, bytes: Long, modifier: Modifier) {
    var value = bytes.toDouble()
    val units = listOf("B", "KiB", "MiB", "GiB", "TiB")
    var i = 0
    while (value >= 1024 && i < units.lastIndex) {
        value /= 1024
        i++
    }
    Column(modifier, horizontalAlignment = Alignment.CenterHorizontally) {
        Text(label, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(
            String.format(Locale.ROOT, if (i == 0) "%.0f %s" else "%.1f %s", value, units[i]),
            style = MaterialTheme.typography.titleLarge, textAlign = TextAlign.Center
        )
    }
}

@Composable
private fun Problem(text: String) {
    Text(
        text, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.error,
        textAlign = TextAlign.Center
    )
}

/**
 * App-owned routing policy: global / CN direct. CN direct exposes the DNS
 * entry and an optional advanced-rule editor layered over the bundled lists.
 * Switching is refused while a session is starting or active; the ViewModel
 * enforces the same rule, the disabled controls here only make it visible.
 */
@Composable
private fun RouteModeSection(state: VpnState, editor: ProfileEditor, enabled: Boolean) {
    val prefs = editor.routePrefs
    val scheme = MaterialTheme.colorScheme
    val type = MaterialTheme.typography
    val active = state.phase != Phase.IDLE && state.phase != Phase.ERROR
    var advanced by remember { mutableStateOf(false) }
    var editingRules by remember { mutableStateOf(false) }
    var editingResolver by remember { mutableStateOf(false) }
    var resolverDraft by remember { mutableStateOf(prefs.resolverAddress) }
    var resolverError by remember { mutableStateOf<String?>(null) }
    Text("联网方式", Modifier.fillMaxWidth(), style = type.titleSmall, fontWeight = FontWeight.SemiBold)
    Spacer(Modifier.height(6.dp))
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        listOf(RouteMode.GLOBAL, RouteMode.CN_DIRECT).forEach { mode ->
            FilterChip(
                selected = prefs.mode == mode,
                onClick = { editor.setRouteMode(mode) },
                enabled = enabled,
                modifier = Modifier.weight(1f),
                label = { Text(routeModeLabel(mode), maxLines = 1, style = type.labelLarge) },
            )
        }
    }
    Spacer(Modifier.height(4.dp))
    Text(
        routeModeHint(prefs), Modifier.fillMaxWidth(),
        style = type.bodySmall, color = scheme.onSurfaceVariant
    )
    if (prefs.mode == RouteMode.CN_DIRECT) {
        Spacer(Modifier.height(6.dp))
        Text("DNS 入口", Modifier.fillMaxWidth(), style = type.titleSmall, fontWeight = FontWeight.SemiBold)
        Spacer(Modifier.height(4.dp))
        Text(
            resolverHint(prefs), Modifier.fillMaxWidth(),
            style = type.bodySmall, color = scheme.onSurfaceVariant
        )
        Spacer(Modifier.height(4.dp))
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            ResolverMode.entries.forEach { mode ->
                FilterChip(
                    selected = prefs.resolver == mode,
                    onClick = {
                        if (mode == ResolverMode.CUSTOM) {
                            resolverDraft = prefs.resolverAddress
                            editingResolver = true
                        } else {
                            editor.setResolver(mode, "")?.let { resolverError = it }
                        }
                    },
                    enabled = enabled,
                    modifier = Modifier.weight(1f),
                    label = { Text(resolverLabel(mode), maxLines = 1, style = type.labelLarge) },
                )
            }
        }
        resolverError?.let {
            Text(
                it, Modifier.fillMaxWidth().padding(top = 4.dp),
                style = type.bodySmall, color = scheme.error
            )
        }
        Spacer(Modifier.height(4.dp))
        TextButton(
            onClick = { advanced = !advanced },
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text(
                if (advanced) "▾ 高级规则"
                else "▸ 高级规则（${prefs.rules.size + prefs.direct.size} 条）",
                style = type.titleSmall
            )
        }
        if (advanced) {
            Text(
                "域名规则 ${prefs.rules.size} 条 · 直连 CIDR ${prefs.direct.size} 条 · 叠加在内置名单之上，用户规则优先",
                Modifier.fillMaxWidth(),
                style = type.bodySmall, color = scheme.onSurfaceVariant
            )
            Spacer(Modifier.height(6.dp))
            OutlinedButton(
                onClick = { editingRules = true },
                modifier = Modifier.fillMaxWidth().heightIn(min = 44.dp),
                enabled = enabled,
            ) {
                Text("编辑高级规则", style = type.titleSmall)
            }
        }
    }
    if (active) {
        Text(
            "连接期间不能切换分流模式或修改规则，请先断开连接。",
            Modifier.fillMaxWidth().padding(top = 6.dp),
            style = type.bodySmall, color = scheme.onSurfaceVariant
        )
    }
    if (editingRules && prefs.mode == RouteMode.CN_DIRECT) {
        RouteRulesDialog(
            prefs = prefs,
            onDismiss = { editingRules = false },
            onSave = { rules, direct ->
                val error = editor.saveCustomRoute(rules, direct)
                if (error == null) editingRules = false
                error
            },
        )
    }
    if (editingResolver) {
        ResolverDialog(
            initial = resolverDraft,
            onDismiss = { editingResolver = false },
            onSave = { address ->
                val error = editor.setResolver(ResolverMode.CUSTOM, address)
                if (error == null) {
                    editingResolver = false
                    resolverError = null
                }
                error
            },
        )
    }
}

private fun resolverLabel(mode: ResolverMode): String = when (mode) {
    ResolverMode.PUBLIC -> "默认"
    ResolverMode.CUSTOM -> "自建"
}

private fun resolverHint(prefs: RoutePrefs): String = when (prefs.resolver) {
    ResolverMode.PUBLIC -> "系统 DNS 指向不提供 DoT 的公共解析器（${DirectList.PUBLIC_DNS.joinToString("、")}），查询经隧道以明文到达，名单生效；国内域名仍由国内 DNS 直连解析。"
    ResolverMode.CUSTOM -> "系统 DNS 指向你填写的地址（${prefs.resolverAddress}）。它必须是不提供 DoT 的真实解析器，否则名单不生效。"
}

@Composable
private fun ResolverDialog(
    initial: String,
    onDismiss: () -> Unit,
    onSave: (String) -> String?,
) {
    var text by remember { mutableStateOf(initial) }
    var error by remember { mutableStateOf<String?>(null) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("自定义 DNS 入口") },
        text = {
            Column {
                Text(
                    "填写你自己服务器的公网 IPv4（可跑任意解析器，只要 53 端口以明文 UDP 回答、853 不提供合法 DoT 证书）。查询由手机直连该地址、不进隧道，出口 IP 不出现在 DNS 查询中；" +
                        "名单外的域名会被转发到这个地址解析。",
                    style = MaterialTheme.typography.bodyMedium,
                )
                Spacer(Modifier.height(8.dp))
                OutlinedTextField(
                    value = text,
                    onValueChange = { text = it; error = null },
                    singleLine = true,
                    label = { Text("IPv4 地址") },
                    isError = error != null,
                    modifier = Modifier.fillMaxWidth(),
                )
                error?.let {
                    Spacer(Modifier.height(6.dp))
                    Text(it, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
                }
            }
        },
        confirmButton = {
            TextButton(onClick = { error = onSave(text) }) { Text("保存") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
}

private fun routeModeLabel(mode: RouteMode): String = when (mode) {
    RouteMode.GLOBAL -> "全局上网"
    RouteMode.CN_DIRECT -> "中国直连"
}

private fun routeModeHint(prefs: RoutePrefs): String = when (prefs.mode) {
    RouteMode.GLOBAL -> "所有流量经服务器出口，DNS 直接在隧道内解析；IPv6 被阻断。"
    RouteMode.CN_DIRECT -> "内置中国域名名单与 IPv4 网段直连，其余经服务器；IPv6 被阻断。"
}

/**
 * Advanced rule editor for CN direct: user rules and direct CIDRs are layered
 * over the bundled lists. All validation errors are fixed messages.
 */
@Composable
private fun RouteRulesDialog(
    prefs: RoutePrefs,
    onDismiss: () -> Unit,
    onSave: (rules: String, direct: String) -> String?,
) {
    var rules by remember { mutableStateOf(prefs.rules.joinToString("\n")) }
    var direct by remember { mutableStateOf(prefs.direct.joinToString("\n")) }
    var error by remember { mutableStateOf<String?>(null) }
    val scheme = MaterialTheme.colorScheme
    val type = MaterialTheme.typography
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("高级规则") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                Text(
                    "每行一条；空行和 # 开头的行会被忽略。kind,value,way 三段用英文逗号分隔。",
                    style = type.bodySmall, color = scheme.onSurfaceVariant
                )
                Spacer(Modifier.height(8.dp))
                OutlinedTextField(
                    value = rules,
                    onValueChange = { rules = it; error = null },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("名称规则") },
                    placeholder = { Text("suffix,example.cn,direct") },
                    textStyle = type.bodyMedium.copy(fontFamily = FontFamily.Monospace),
                    minLines = 3,
                    maxLines = 6,
                    isError = error != null,
                    keyboardOptions = KeyboardOptions(autoCorrectEnabled = false)
                )
                Spacer(Modifier.height(8.dp))
                OutlinedTextField(
                    value = direct,
                    onValueChange = { direct = it; error = null },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("直连 IPv4 CIDR") },
                    placeholder = { Text("192.168.0.0/16") },
                    textStyle = type.bodyMedium.copy(fontFamily = FontFamily.Monospace),
                    minLines = 2,
                    maxLines = 5,
                    isError = error != null,
                    keyboardOptions = KeyboardOptions(autoCorrectEnabled = false)
                )
                Text(
                    "保存后固定 split = \"client\"、ipv6 = \"block\" 并启用名称规则（[names] enabled = true）。可用去向：direct（直连）、proxy（经服务器）、block（拒绝）；cidr 请填到直连 CIDR。",
                    Modifier.padding(top = 8.dp),
                    style = type.bodySmall, color = scheme.onSurfaceVariant
                )
                error?.let {
                    Text(
                        it,
                        Modifier.padding(top = 8.dp).semantics { liveRegion = LiveRegionMode.Polite },
                        style = type.bodyMedium, color = scheme.error
                    )
                }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                val problem = onSave(rules, direct)
                if (problem == null) onDismiss() else error = problem
            }) { Text("保存") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
}

@Composable
private fun ConfigScreen(editor: ProfileEditor, draft: String) {
    if (editor.preview) EnrollmentPreview(editor, draft) else ConfigEditor(editor, draft)
}

/**
 * Post-scan confirmation. The decoded TOML stays in the ViewModel; this screen shows
 * only a credential-free summary and an explicit save action. No auto-save, no connect.
 */
@Composable
private fun EnrollmentPreview(editor: ProfileEditor, draft: String) {
    val summary = remember(draft) { EnrollPreview.summarize(draft) }
    BackHandler(enabled = !editor.busy) { editor.edit(null) }
    Column(
        Modifier.widthIn(max = 560.dp).fillMaxWidth().verticalScroll(rememberScrollState())
            .padding(horizontal = 20.dp, vertical = 10.dp),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            TextButton(onClick = { editor.edit(null) }, enabled = !editor.busy) { Text("取消") }
            Text(
                "确认配置", Modifier.weight(1f).semantics { heading() },
                style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center
            )
            Spacer(Modifier.width(56.dp))
        }
        if (editor.previewSource == PreviewSource.CLIPBOARD) {
            Text(
                "此配置来自剪贴板，含密码。保存后建议手动清除剪贴板。",
                Modifier.fillMaxWidth().padding(top = 10.dp),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center
            )
        }
        if (editor.busy) LinearProgressIndicator(Modifier.fillMaxWidth().padding(top = 8.dp))
        editor.problem?.let { Problem(it) }
        Text(
            when (editor.previewSource) {
                PreviewSource.CLIPBOARD -> "配置码已通过格式校验，但尚未保存。请核对服务器信息后再确认。"
                else -> "二维码内容已通过格式校验，但尚未保存。请核对服务器信息后再确认。"
            },
            Modifier.padding(vertical = 10.dp),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            textAlign = TextAlign.Center
        )
        Surface(
            Modifier.fillMaxWidth(),
            shape = RoundedCornerShape(16.dp),
            color = MaterialTheme.colorScheme.surfaceVariant
        ) {
            Column(Modifier.padding(horizontal = 16.dp, vertical = 12.dp)) {
                PreviewRow(
                    "服务器",
                    if (summary.servers.isEmpty()) "已写入配置（不显示）" else summary.servers.joinToString("\n")
                )
                PreviewRow("隧道地址", summary.tunAddr ?: "未填写")
                PreviewRow("DNS", if (summary.dns.isEmpty()) "未填写" else summary.dns.joinToString("、"))
                val mode = listOfNotNull(
                    summary.transport?.let { "传输 $it" },
                    summary.active?.let { "出口 $it" }
                ).joinToString(" · ")
                if (mode.isNotEmpty()) PreviewRow("模式", mode)
                PreviewRow("FEC", enabledText(summary.fec))
                PreviewRow("OBFS", enabledText(summary.obfs))
                PreviewRow("Streams", streamsText(summary.tcp, summary.udp))
                val route = listOfNotNull(
                    summary.routeSplit?.let { "split = $it" },
                    summary.routeDomestic?.let { "domestic = $it" }
                ).joinToString("\n")
                if (route.isNotEmpty()) PreviewRow("路由", route)
                PreviewRow("密码", if (summary.hasPassword) "已设置（不显示）" else "未设置")
            }
        }
        if (remember(draft) { draft != null && RouteToml.hasLegacyTable(draft) }) {
            Text(
                RouteToml.MESSAGE_LEGACY_TABLE,
                Modifier.padding(top = 8.dp),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.error
            )
        }
        Text(
            "为避免泄露，此页面不显示密码或完整配置文本。保存后配置会加密存放在本机；VPN 只会在你手动点击“连接 VPN”后启动。",
            Modifier.padding(vertical = 12.dp),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )
        Button(
            onClick = { editor.save() },
            enabled = !editor.busy,
            modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)
        ) { Text("保存配置", style = MaterialTheme.typography.titleMedium) }
        Spacer(Modifier.height(4.dp))
        TextButton(onClick = { editor.edit(null) }, enabled = !editor.busy) { Text("放弃，不保存") }
        Spacer(Modifier.height(20.dp))
    }
}

@Composable
private fun PreviewRow(label: String, value: String) {
    Column(Modifier.fillMaxWidth().padding(vertical = 6.dp)) {
        Text(label, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(value, style = MaterialTheme.typography.bodyLarge)
    }
}

private fun enabledText(value: Boolean?): String = when (value) {
    true -> "已启用"
    false -> "未启用"
    null -> "未配置"
}

private fun streamsText(tcp: Boolean?, udp: Boolean?): String {
    if (tcp == null && udp == null) return "未配置"
    return listOfNotNull(
        tcp?.let { "TCP ${if (it) "已启用" else "未启用"}" },
        udp?.let { "UDP ${if (it) "已启用" else "未启用"}" }
    ).joinToString(" · ")
}

@Composable
private fun ConfigEditor(editor: ProfileEditor, draft: String) {
    var confirmDelete by remember { mutableStateOf(false) }
    var confirmDiscard by remember { mutableStateOf(false) }
    val cancel = {
        if (draft == editor.profile) editor.edit(null) else confirmDiscard = true
    }
    BackHandler { if (!editor.busy) cancel() }
    if (confirmDelete || confirmDiscard) {
        val dismiss = { confirmDelete = false; confirmDiscard = false }
        AlertDialog(
            onDismissRequest = dismiss,
            title = { Text(if (confirmDelete) "删除本机配置？" else "放弃未保存的更改？") },
            text = { Text(if (confirmDelete) "删除后需要重新导入或填写配置。" else "原有配置将保持不变。") },
            confirmButton = {
                TextButton(onClick = {
                    if (confirmDelete) editor.save(clear = true) else editor.edit(null)
                    dismiss()
                }) { Text(if (confirmDelete) "删除" else "放弃", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(onClick = dismiss) { Text("继续编辑") } }
        )
    }

    BoxWithConstraints(Modifier.widthIn(max = 760.dp).fillMaxSize()) {
        val compact = maxHeight < 360.dp
        Column(Modifier.fillMaxSize().padding(horizontal = 12.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                TextButton(onClick = cancel, enabled = !editor.busy) { Text("取消") }
                Text(
                    "隧道配置", Modifier.weight(1f).semantics { heading() },
                    style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center
                )
                TextButton(onClick = { editor.save() }, enabled = !editor.busy) { Text("保存") }
            }
            editor.problem?.let { Problem(it) }
            OutlinedTextField(
                value = draft,
                onValueChange = { editor.edit(it) },
                modifier = Modifier.fillMaxWidth().weight(1f).padding(bottom = 8.dp),
                label = { Text("Tsubasa 流模式 TOML") },
                textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
                isError = editor.problem != null,
                readOnly = editor.busy,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false)
            )
            if (!compact) {
                Text(
                    "请保留 tun-addr，移除 socks-listen；分流在首页设置，配置只应包含连接字段。配置包含密码，请勿与他人分享。",
                    Modifier.padding(horizontal = 4.dp, vertical = 8.dp),
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant
                )
                if (editor.profile.isNotBlank()) {
                    TextButton(onClick = { confirmDelete = true }, enabled = !editor.busy) {
                        Text("删除本机配置", color = MaterialTheme.colorScheme.error)
                    }
                }
            }
        }
    }
}
