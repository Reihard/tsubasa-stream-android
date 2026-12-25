package dev.reihard.tsubasa.stream

import android.content.Context
import org.json.JSONArray

/**
 * Persistent, non-secret routing preferences (mode, custom rule lines and a
 * preserved legacy [route] section). Connection credentials stay in
 * [ProfileStore]'s Keystore-encrypted file; nothing here is a password or a
 * server address. The app has allowBackup=false, so this file is not exported
 * by cloud backup or device transfer either.
 */
internal object RouteStore {
    private const val FILE = "route-policy"

    fun load(context: Context): RoutePrefs {
        val store = context.getSharedPreferences(FILE, Context.MODE_PRIVATE)
        return RoutePrefsCodec.decode(
            mapOf(
                RoutePrefsCodec.MODE to store.getString(RoutePrefsCodec.MODE, null),
                RoutePrefsCodec.RULES to store.getString(RoutePrefsCodec.RULES, null),
                RoutePrefsCodec.DIRECT to store.getString(RoutePrefsCodec.DIRECT, null),
                RoutePrefsCodec.DOMESTIC_CN to store.getBoolean(RoutePrefsCodec.DOMESTIC_CN, false).toString(),
                RoutePrefsCodec.LEGACY to store.getString(RoutePrefsCodec.LEGACY, null),
                RoutePrefsCodec.LEGACY_NAMES to store.getString(RoutePrefsCodec.LEGACY_NAMES, null),
            )
        )
    }

    /** Blocking commit: callers run this on Dispatchers.IO and report a fixed error on failure. */
    fun save(context: Context, prefs: RoutePrefs) {
        val values = RoutePrefsCodec.encode(prefs)
        val editor = context.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit()
        editor.putString(RoutePrefsCodec.MODE, values[RoutePrefsCodec.MODE])
        editor.putString(RoutePrefsCodec.RULES, values[RoutePrefsCodec.RULES])
        editor.putString(RoutePrefsCodec.DIRECT, values[RoutePrefsCodec.DIRECT])
        editor.putBoolean(RoutePrefsCodec.DOMESTIC_CN, values[RoutePrefsCodec.DOMESTIC_CN] == "true")
        editor.putString(RoutePrefsCodec.LEGACY, values[RoutePrefsCodec.LEGACY])
        editor.putString(RoutePrefsCodec.LEGACY_NAMES, values[RoutePrefsCodec.LEGACY_NAMES])
        check(editor.commit()) { "routing preferences were not written" }
    }
}

/** Pure map codec so the persisted shape can be unit-tested on the JVM. */
internal object RoutePrefsCodec {
    const val MODE = "mode"
    const val RULES = "rules"
    const val DIRECT = "direct"
    const val DOMESTIC_CN = "domesticCn"
    const val LEGACY = "legacyRoute"
    const val LEGACY_NAMES = "legacyNames"

    fun encode(prefs: RoutePrefs): Map<String, String?> = mapOf(
        MODE to prefs.mode.wire,
        RULES to JSONArray(prefs.rules).toString(),
        DIRECT to JSONArray(prefs.direct).toString(),
        DOMESTIC_CN to prefs.customDomesticCn.toString(),
        LEGACY to prefs.legacyRoute,
        LEGACY_NAMES to prefs.legacyNames,
    )

    fun decode(values: Map<String, String?>): RoutePrefs = RoutePrefs(
        mode = RouteMode.fromWire(values[MODE].orEmpty()) ?: RouteMode.CN_DIRECT,
        rules = strings(values[RULES]),
        direct = strings(values[DIRECT]),
        customDomesticCn = values[DOMESTIC_CN] == "true",
        legacyRoute = values[LEGACY]?.takeIf { it.isNotBlank() },
        legacyNames = values[LEGACY_NAMES]?.takeIf { it.isNotBlank() },
    )

    private fun strings(value: String?): List<String> {
        if (value.isNullOrBlank()) return emptyList()
        return try {
            val array = JSONArray(value)
            List(array.length()) { i -> array.optString(i, "") }.filter { it.isNotEmpty() }
        } catch (_: Exception) {
            // A corrupt preference must not crash the app or invent rules; the
            // renderer re-validates whatever is loaded before it reaches TOML.
            emptyList()
        }
    }
}
