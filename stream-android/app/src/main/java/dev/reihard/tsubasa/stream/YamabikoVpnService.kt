package dev.reihard.tsubasa.stream

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.InetAddresses
import android.net.IpPrefix
import android.net.Network
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.ParcelFileDescriptor
import android.system.OsConstants
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import mobile.Mobile

enum class Phase { IDLE, CONNECTING, CONNECTED, STOPPING, ERROR }

data class VpnState(
    val phase: Phase = Phase.IDLE,
    val detail: String = "",
    val received: Long = 0,
    val sent: Long = 0,
)

internal class VpnRequest(private val toml: String, val resolver: ResolverMode, val resolverAddress: String) {
    val stopped = CompletableDeferred<Unit>()

    @Volatile
    private var restartRequested = false

    /**
     * The TOML stays in memory for the lifetime of this request: a network
     * switch restarts the Go core with the same configuration. It is never
     * logged, persisted in plaintext, or put into an Intent.
     */
    val config: String get() = toml

    /** The routing preferences the request was made with; see [DirectList.systemDns]. */
    val routePrefs: RoutePrefs get() = RoutePrefs(resolver = resolver, resolverAddress = resolverAddress)

    /** True after the default network changed and the core must be restarted. */
    val restartPending: Boolean get() = restartRequested

    fun requestRestart() {
        restartRequested = true
    }

    /** Clear a pending network-switch restart before a fresh core attempt. */
    fun clearRestart() {
        restartRequested = false
    }
}

private const val CONNECT = "dev.reihard.tsubasa.stream.CONNECT"
private const val DISCONNECT = "dev.reihard.tsubasa.stream.DISCONNECT"
private const val DUMP_LOGS = "dev.reihard.tsubasa.stream.DUMP_LOGS"
private const val CHANNEL_ID = "vpn"
private const val NOTIFICATION_ID = 1

/**
 * UI and service live in the same process. Neither system intents nor
 * notifications carry the TOML. A new request waits for the old core to stop.
 */
object VpnSession {
    private val mutableState = MutableStateFlow(VpnState())
    val state: StateFlow<VpnState> = mutableState.asStateFlow()
    @Volatile internal var current: VpnRequest? = null
        private set

    @Synchronized
    internal fun reserve(config: String, resolver: ResolverMode = ResolverMode.PUBLIC, resolverAddress: String = ""): VpnRequest? {
        if (current != null) return null
        val request = VpnRequest(config, resolver, resolverAddress)
        current = request
        mutableState.value = VpnState(Phase.CONNECTING)
        return request
    }

    fun connect(context: Context, config: String, resolver: ResolverMode = ResolverMode.PUBLIC, resolverAddress: String = "") {
        val request = reserve(config, resolver, resolverAddress) ?: return
        try {
            checkNotNull(context.startForegroundService(
                Intent(context, YamabikoVpnService::class.java).setAction(CONNECT),
            ))
        } catch (_: Exception) {
            finish(request, "无法启动 VPN 服务，请回到前台重试。")
        }
    }

    @Suppress("UNUSED_PARAMETER")
    fun disconnect(context: Context) {
        current?.let { stop(it) }
    }

    @Synchronized
    fun clearError() {
        if (current == null && mutableState.value.phase == Phase.ERROR) mutableState.value = VpnState()
    }

    @Synchronized
    internal fun stop(request: VpnRequest) {
        if (request !== current) return
        mutableState.value = mutableState.value.copy(phase = Phase.STOPPING)
        request.stopped.complete(Unit)
    }

    /**
     * The default network changed (or its metering changed) while this request
     * is active. The service restarts the Go core over the new network; the VPN
     * interface is rebuilt as part of that restart. Stale callbacks for an old
     * request are ignored.
     */
    @Synchronized
    internal fun networkChanged(request: VpnRequest, detail: String = "网络已切换，正在重新连接") {
        if (current !== request || request.stopped.isCompleted) return
        mutableState.value = VpnState(Phase.CONNECTING, detail = detail)
        request.requestRestart()
    }

    @Synchronized
    internal fun connected(request: VpnRequest, received: Long, sent: Long) {
        if (current === request && !request.stopped.isCompleted) {
            mutableState.value = VpnState(Phase.CONNECTED, received = received, sent = sent)
        }
    }

    @Synchronized
    internal fun finish(request: VpnRequest, error: String?) {
        if (current !== request) return
        current = null
        mutableState.value = if (error == null || request.stopped.isCompleted) {
            VpnState()
        } else {
            VpnState(Phase.ERROR, error)
        }
    }
}

class YamabikoVpnService : VpnService() {
    @Volatile private var active: VpnRequest? = null
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    @Volatile private var underlying: Network? = null
    @Volatile private var underlyingNotMetered: Boolean? = null
    private var hadNetwork = false

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == DUMP_LOGS) {
            // Debug builds only: hand the core's in-memory log (Mobile.Logs is the
            // only sink; nothing reaches logcat) to the app's private dir so adb
            // `run-as` can read it. Never touches a running tunnel.
            if (BuildConfig.DEBUG) dumpCoreLogs()
            return START_NOT_STICKY
        }
        if (intent?.action == DISCONNECT) {
            // The notification action must also cancel a request that is still
            // connecting, before the worker has become active.
            VpnSession.current?.let { VpnSession.stop(it) }
            if (active == null) {
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelfResult(startId)
            }
            return START_NOT_STICKY
        }
        if (active != null) return START_NOT_STICKY

        val request = VpnSession.current
        if (request == null || intent?.action != CONNECT) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelfResult(startId)
            return START_NOT_STICKY
        }
        active = request
        startNetworkMonitoring(request)
        scope.launch {
            var error: String? = null
            try {
                foreground("正在连接")
                error = withContext(Dispatchers.IO) { runTunnel(request) }
            } catch (e: CancellationException) {
                throw e
            } catch (_: LinkageError) {
                error = "无法加载 Yamabiko 核心，请检查安装包与设备架构。"
            } catch (_: Exception) {
                error = "无法启动 VPN 服务，请检查系统权限。"
            } finally {
                // Cleanup is unconditional: stop, revocation, errors and
                // cancellation all release the interface, the core, the network
                // callback and the notification here.
                active = null
                stopNetworkMonitoring()
                stopForeground(STOP_FOREGROUND_REMOVE)
                getSystemService(NotificationManager::class.java)?.cancel(NOTIFICATION_ID)
                // Finish the session before stopSelf(): onDestroy() also calls
                // VpnSession.stop(), and a late stop must not turn an error
                // into a silent IDLE state.
                VpnSession.finish(request, error)
                stopSelf()
            }
        }
        return START_NOT_STICKY
    }

    override fun onRevoke() {
        // The user revoked consent or another VPN took over. Stop the core even
        // if the service has not started its worker yet.
        VpnSession.current?.let { VpnSession.stop(it) } ?: stopSelf()
    }

    override fun onDestroy() {
        active?.let { VpnSession.stop(it) }
        stopNetworkMonitoring()
        scope.cancel()
        super.onDestroy()
    }

    /**
     * Track the default (underlying) network. The app itself is excluded from
     * the VPN, so its default network is the physical network the core uses.
     * Updating the underlying networks keeps metering and system bookkeeping
     * correct; restarting the core on an actual switch gives the Go sockets a
     * new network to bind to instead of leaving them on the old one.
     */
    private fun startNetworkMonitoring(request: VpnRequest) {
        if (networkCallback != null) return
        val manager = getSystemService(ConnectivityManager::class.java) ?: return
        val initial = try {
            manager.activeNetwork?.let { network ->
                manager.getNetworkCapabilities(network)
                    ?.takeUnless { it.hasTransport(NetworkCapabilities.TRANSPORT_VPN) }
                    ?.let { network to it.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED) }
            }
        } catch (_: RuntimeException) {
            null
        }
        underlying = initial?.first
        underlyingNotMetered = initial?.second
        hadNetwork = initial != null
        applyUnderlyingNetworks(underlying)
        val callback = object : ConnectivityManager.NetworkCallback() {
            private fun isCurrent() = networkCallback === this && active === request && !request.stopped.isCompleted

            override fun onLost(network: Network) {
                if (!isCurrent()) return
                if (underlying == network) {
                    underlying = null
                    underlyingNotMetered = null
                    applyUnderlyingNetworks(null)
                }
            }

            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                if (!isCurrent()) return
                // Capabilities always follow onAvailable, carried by this callback;
                // they are a more reliable VPN check than a fresh lookup at
                // onAvailable time, which may still see a transitional state.
                // Adopting our own VPN network would restart it in a loop.
                if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return
                val notMetered = capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                if (underlying != network) {
                    val changed = hadNetwork
                    underlying = network
                    underlyingNotMetered = notMetered
                    hadNetwork = true
                    applyUnderlyingNetworks(network)
                    if (changed) VpnSession.networkChanged(request)
                    return
                }
                applyUnderlyingNetworks(network)
                val previous = underlyingNotMetered
                underlyingNotMetered = notMetered
                // Builder.setMetered() is fixed when the interface is created.
                // If the same network's metering changes (for example Wi-Fi is
                // marked metered), rebuild the tunnel so it is reflected. A
                // first reading (null) is not a change.
                if (previous != null && previous != notMetered) {
                    VpnSession.networkChanged(request, "网络计费状态变化，正在重新连接")
                }
            }
        }
        try {
            // Serialize callback identity checks and updates with service start/stop.
            manager.registerDefaultNetworkCallback(callback, Handler(mainLooper))
            networkCallback = callback
        } catch (_: RuntimeException) {
            // Without network state access the tunnel still uses the system
            // default route; only live switching is unavailable.
        }
    }

    /** Debug builds only: append what the Go core logged, and the live names-desk
     *  state, to `noBackupFilesDir/tunnel/core.log`. */
    private fun dumpCoreLogs() {
        try {
            val dir = noBackupFilesDir.resolve("tunnel").apply { mkdirs() }
            val sb = StringBuilder()
            sb.append("=== ").append(java.util.Date()).append(" core logs ===\n").append(Mobile.logs()).append('\n')
            for (target in listOf("/names", "/status")) {
                val r = try {
                    val answer = Mobile.tunnelControl("GET", target, "")
                    "status=${answer.status}\n" +
                        String(answer.body ?: ByteArray(0), Charsets.UTF_8)
                } catch (e: Exception) {
                    "ERR ${e.javaClass.simpleName}"
                }
                sb.append("=== control ").append(target).append(" ===\n").append(r).append('\n')
            }
            dir.resolve("core.log").appendText(sb.toString())
        } catch (_: Exception) {
            // Diagnostics only: never let it interfere with the service.
        }
    }

    private fun stopNetworkMonitoring() {
        networkCallback?.let { callback ->
            try {
                getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(callback)
            } catch (_: RuntimeException) {
                // Already unregistered or the process is tearing down.
            }
        }
        networkCallback = null
        underlying = null
        underlyingNotMetered = null
        hadNetwork = false
        applyUnderlyingNetworks(null)
    }

    /** null when unknown; callers treat unknown as metered (conservative). */
    private fun isNotMetered(network: Network?): Boolean? {
        if (network == null) return null
        return try {
            getSystemService(ConnectivityManager::class.java)
                ?.getNetworkCapabilities(network)
                ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        } catch (_: RuntimeException) {
            null
        }
    }

    private fun applyUnderlyingNetworks(network: Network?) {
        try {
            setUnderlyingNetworks(network?.let { arrayOf(it) })
        } catch (_: RuntimeException) {
            // Best effort: the VPN interface itself is unaffected.
        }
    }

    private suspend fun runTunnel(request: VpnRequest): String? {
        var attempts = 0
        while (true) {
            if (request.stopped.isCompleted) return null
            request.clearRestart()
            val flow = TunnelPackets()
            try {
                val json = try {
                    startCore(request, flow)
                } catch (e: Exception) {
                    if (request.stopped.isCompleted) return null
                    if (request.restartPending) {
                        attempts++
                        if (!pauseBeforeRestart(request, attempts)) return null
                        continue
                    }
                    // Parser errors may quote the exact secret or a complete node URI.
                    return safeStartError(e.message.orEmpty())
                }
                if (request.stopped.isCompleted) return null
                if (request.restartPending) {
                    attempts++
                    if (!pauseBeforeRestart(request, attempts)) return null
                    continue
                }
                val tunnel = try {
                    establishTunnel(TunnelSettings.parse(json), request.config, request.routePrefs)
                } catch (_: Exception) {
                    return "无法建立 VPN 接口，请检查隧道地址、DNS 和 MTU。"
                } ?: return "系统未授予 VPN 权限，请重新连接。"

                val end = tunnel.use {
                    if (request.stopped.isCompleted) return null
                    if (request.restartPending) return@use ForwardEnd.RESTART
                    foreground("已连接")
                    attempts = 0
                    try {
                        flow.forward(tunnel, request)
                    } catch (_: Exception) {
                        return "VPN 隧道已中断，请检查网络后重新连接。"
                    }
                }
                when (end) {
                    ForwardEnd.STOPPED -> return null
                    ForwardEnd.RESTART -> {
                        attempts++
                        foreground("正在重新连接")
                        if (!pauseBeforeRestart(request, attempts)) return null
                    }
                }
            } finally {
                // Always release the Go tunnel, including handshake failures,
                // interface failures, network-switch restarts and cancellation.
                Mobile.stopTunnel()
            }
        }
    }

    /** Wait before a network-switch restart; returns false when Stop won the race. */
    private suspend fun pauseBeforeRestart(request: VpnRequest, attempt: Int): Boolean {
        val waitMs = minOf(1_000L shl minOf(attempt, 3), 4_000L)
        return withTimeoutOrNull(waitMs) {
            request.stopped.await()
            false
        } ?: true
    }

    private suspend fun startCore(request: VpnRequest, flow: TunnelPackets): String = coroutineScope {
        val dir = noBackupFilesDir.resolve("tunnel").apply { mkdirs() }
        // CN direct references the bundled list by relative name. The core reads
        // it once at startTunnel and a missing file fails the connect, so install
        // it (idempotently) first; global mode has no such rule and never touches
        // the asset. Any failure becomes one fixed message, never the exception.
        if (request.config.contains(DirectList.ruleLine()) || request.config.contains(DirectList.proxyRuleLine())) {
            try {
                DirectList.installReferenced(dir, request.config, asset = { assets.open(it) })
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                throw IllegalStateException(DirectList.MESSAGE_INSTALL_FAILED)
            }
        }
        // startTunnel waits synchronously for the server's handshake. Cancel it
        // from another thread so Stop and a network switch also work during
        // that wait.
        val interrupt = launch(Dispatchers.IO) {
            while (!request.stopped.isCompleted && !request.restartPending) delay(50)
            while (!Mobile.tunnelRunning()) delay(50)
            Mobile.stopTunnel()
        }
        try {
            Mobile.startTunnel(request.config, dir.absolutePath, flow)
        } finally {
            interrupt.cancelAndJoin()
        }
    }

    private fun establishTunnel(settings: TunnelSettings, config: String, prefs: RoutePrefs): ParcelFileDescriptor? {
        val builder = Builder()
            .setSession("Tsubasa")
            .setConfigureIntent(openApp())
            .setBlocking(false)
            .setMtu(settings.mtu)
            .addAddress(settings.address, settings.prefix)
            // All upstream sockets, including direct connections opened later,
            // belong to this UID. Keep them outside our own TUN.
            .addDisallowedApplication(packageName)
        if (Build.VERSION.SDK_INT >= 29) {
            // Never force the VPN to be non-metered. Follow the underlying
            // network's NOT_METERED capability; if it is unknown, stay
            // conservative and report the VPN as metered.
            val notMetered = underlyingNotMetered ?: isNotMetered(underlying) ?: false
            builder.setMetered(!notMetered)
        }
        // In list mode hand the system a resolver nobody serves DoT on, so its
        // questions arrive as plain UDP 53 for the names desk (see DirectList.systemDns).
        // The core keeps its own `dns` for the names the list does not cover.
        val systemDns = DirectList.systemDns(config, prefs, settings.dns)
        for (dns in systemDns) builder.addDnsServer(dns)
        val routes = ipv4Routes(settings.outside, Build.VERSION.SDK_INT >= 33)
        for (route in routes.include) builder.addRoute(route.address, route.prefix)
        if (Build.VERSION.SDK_INT >= 33) {
            for (route in routes.exclude) {
                builder.excludeRoute(IpPrefix(InetAddresses.parseNumericAddress(route.address), route.prefix))
            }
        }
        if (settings.address6 != null) {
            builder.addAddress(settings.address6, settings.prefix6)
            builder.addRoute("::", 0)
        } else {
            builder.allowFamily(OsConstants.AF_INET6)
        }
        val tun = builder.establish()
        if (tun != null) applyUnderlyingNetworks(underlying)
        return tun
    }

    private fun openApp() = PendingIntent.getActivity(
        this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
        PendingIntent.FLAG_IMMUTABLE,
    )

    private fun foreground(status: String) {
        val manager = getSystemService(NotificationManager::class.java)
        checkNotNull(manager).createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "VPN 连接", NotificationManager.IMPORTANCE_LOW),
        )
        val disconnect = PendingIntent.getService(
            this, 1, Intent(this, YamabikoVpnService::class.java).setAction(DISCONNECT),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_vpn)
            .setContentTitle("Tsubasa 流模式")
            .setContentText(status)
            .setContentIntent(openApp())
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .addAction(Notification.Action.Builder(null, "断开", disconnect).build())
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        val notification = builder.build()
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }
}

internal fun safeStartError(raw: String): String = when {
    raw == RouteToml.MESSAGE_LEGACY_TABLE -> RouteToml.MESSAGE_LEGACY_TABLE
    raw == DirectList.MESSAGE_INSTALL_FAILED -> DirectList.MESSAGE_INSTALL_FAILED
    raw == DirectList.MESSAGE_RESOLVER_INVALID -> DirectList.MESSAGE_RESOLVER_INVALID
    "did not come up" in raw || "timeout" in raw -> "连接超时，请核对服务器、密码和网络。"
    "socks-listen" in raw -> "VPN 模式不支持 socks-listen，请从配置中移除。"
    "[apps]" in raw -> "此模式不支持桌面端的 [apps] 规则，请移除后重试。"
    "gateway.enabled" in raw -> "手机端不支持网关模式，请关闭 gateway.enabled。"
    "transport" in raw && ("invalid" in raw || "want udp" in raw) -> "请将 transport 设为 udp（或用 faketcp-auto 应对 UDP 受限网络）。"
    "tun-addr" in raw -> "请检查 tun-addr 隧道地址和 IPv6 设置。"
    "no such host" in raw -> "无法解析服务器地址，请检查主机名和网络。"
    "password" in raw -> "请检查配置中的连接密码。"
    else -> "核心启动失败，请检查 TOML 配置、服务器及网络。"
}
