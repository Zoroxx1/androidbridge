package com.androidbridge.shared

import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import com.androidbridge.security.KeystoreCipher

/**
 * Every persisted value in AndroidBridge.
 */
object BridgePrefs {

    private const val SECURE_FILE = "bridge_secure"
    private const val TOGGLE_FILE = "bridge_toggles"

    private const val KEY_PAIRED_MAC_TOKEN = "paired_mac_token"
    private const val KEY_PAIRED_MAC_NAME = "paired_mac_name"
    private const val KEY_LAST_LINK = "last_link_description"

    private const val KEY_PENDING_CODE = "pending_pairing_code"
    private const val KEY_PENDING_CODE_EXPIRES = "pending_pairing_code_expires"
    private const val KEY_PAIR_ATTEMPTS = "pair_code_attempts"
    private const val MAX_PAIR_ATTEMPTS = 5

    private const val KEY_PROJECTION_GRANTED = "mirror_projection_granted"
    private const val KEY_MP_RESULT_CODE = "mp_result_code"
    private const val KEY_MP_INTENT_URI = "mp_intent_uri"

    private const val KEY_LAST_ACTIVITY_TEXT = "last_activity_text"
    private const val KEY_LAST_ACTIVITY_TIME = "last_activity_time"
    private const val KEY_NOTIF_QUICK_ACTIONS = "show_quick_actions_in_notification"

    @Volatile
    private var secureCache: SharedPreferences? = null

    @Volatile
    private var toggleCache: SharedPreferences? = null

    @Volatile
    private var cachedProjectionResultCode: Int = 0

    @Volatile
    private var cachedProjectionData: Intent? = null

    private fun secure(context: Context): SharedPreferences {
        secureCache?.let { return it }
        synchronized(this) {
            secureCache?.let { return it }
            val prefs = context.applicationContext
                .getSharedPreferences(SECURE_FILE, Context.MODE_PRIVATE)
            secureCache = prefs
            return prefs
        }
    }

    private fun toggles(context: Context): SharedPreferences {
        toggleCache?.let { return it }
        synchronized(this) {
            toggleCache?.let { return it }
            val prefs = context.applicationContext
                .getSharedPreferences(TOGGLE_FILE, Context.MODE_PRIVATE)
            toggleCache = prefs
            return prefs
        }
    }

    // ---------------------------------------------------------------- pairing

    fun pairedToken(context: Context): String {
        val stored = secure(context).getString(KEY_PAIRED_MAC_TOKEN, "") ?: ""
        if (stored.isEmpty()) return ""
        return KeystoreCipher.decrypt(stored) ?: ""
    }

    fun hasPaired(context: Context): Boolean = pairedToken(context).isNotEmpty()

    fun storePairedToken(context: Context, token: String) {
        secure(context).edit()
            .putString(KEY_PAIRED_MAC_TOKEN, KeystoreCipher.encrypt(token))
            .apply()
    }

    fun pairedMacName(context: Context): String =
        secure(context).getString(KEY_PAIRED_MAC_NAME, "") ?: "Mac"

    fun storePairedMacName(context: Context, name: String) {
        secure(context).edit().putString(KEY_PAIRED_MAC_NAME, name).apply()
    }

    fun clearPairing(context: Context) {
        secure(context).edit()
            .remove(KEY_PAIRED_MAC_TOKEN)
            .remove(KEY_PAIRED_MAC_NAME)
            .apply()
    }

    fun publishPairingCode(context: Context, code: String) {
        secure(context).edit()
            .putString(KEY_PENDING_CODE, code)
            .putLong(KEY_PENDING_CODE_EXPIRES, System.currentTimeMillis() + 5 * 60_000L)
            .putInt(KEY_PAIR_ATTEMPTS, 0)
            .apply()
    }

    fun currentPairingCode(context: Context): String {
        val prefs = secure(context)
        val code = prefs.getString(KEY_PENDING_CODE, "") ?: ""
        val expires = prefs.getLong(KEY_PENDING_CODE_EXPIRES, 0L)
        return if (code.isNotEmpty() && System.currentTimeMillis() <= expires) code else ""
    }

    fun clearPairingCode(context: Context) {
        secure(context).edit()
            .remove(KEY_PENDING_CODE)
            .remove(KEY_PENDING_CODE_EXPIRES)
            .remove(KEY_PAIR_ATTEMPTS)
            .apply()
    }

    fun consumePairingCode(context: Context, code: String): Boolean {
        val prefs = secure(context)
        val stored = prefs.getString(KEY_PENDING_CODE, "") ?: ""
        val expires = prefs.getLong(KEY_PENDING_CODE_EXPIRES, 0L)
        if (stored.isEmpty() || code.isEmpty() || System.currentTimeMillis() > expires) {
            if (stored.isNotEmpty() && System.currentTimeMillis() > expires) clearPairingCode(context)
            return false
        }
        val matches = java.security.MessageDigest.isEqual(
            stored.toByteArray(Charsets.UTF_8),
            code.toByteArray(Charsets.UTF_8),
        )
        if (!matches) {
            val attempts = prefs.getInt(KEY_PAIR_ATTEMPTS, 0) + 1
            if (attempts >= MAX_PAIR_ATTEMPTS) {
                clearPairingCode(context)
            } else {
                prefs.edit().putInt(KEY_PAIR_ATTEMPTS, attempts).apply()
            }
            return false
        }
        clearPairingCode(context)
        return true
    }

    fun lastLinkDescription(context: Context): String =
        secure(context).getString(KEY_LAST_LINK, "") ?: ""

    fun storeLastLinkDescription(context: Context, description: String) {
        secure(context).edit().putString(KEY_LAST_LINK, description).apply()
    }

    // -------------------------------------------------------- screen mirror token

    fun storeProjectionToken(context: Context, resultCode: Int, data: Intent) {
        cachedProjectionResultCode = resultCode
        cachedProjectionData = Intent(data)
        val serialized = try {
            data.toUri(Intent.URI_INTENT_SCHEME)
        } catch (_: Throwable) {
            ""
        }
        secure(context).edit()
            .putBoolean(KEY_PROJECTION_GRANTED, true)
            .putInt(KEY_MP_RESULT_CODE, resultCode)
            .putString(KEY_MP_INTENT_URI, serialized)
            .apply()
    }

    fun projectionToken(context: Context? = null): Pair<Int, Intent>? {
        cachedProjectionData?.let { data ->
            return Pair(cachedProjectionResultCode, Intent(data))
        }
        if (context == null) return null
        val prefs = secure(context)
        if (!prefs.getBoolean(KEY_PROJECTION_GRANTED, false)) return null
        val code = prefs.getInt(KEY_MP_RESULT_CODE, 0)
        val uriStr = prefs.getString(KEY_MP_INTENT_URI, "") ?: ""
        if (code == 0 || uriStr.isEmpty()) return null
        return try {
            val restored = Intent.parseUri(uriStr, Intent.URI_INTENT_SCHEME)
            Pair(code, restored)
        } catch (_: Throwable) {
            null
        }
    }

    fun clearProjectionToken(context: Context) {
        cachedProjectionResultCode = 0
        cachedProjectionData = null
        secure(context).edit()
            .remove(KEY_PROJECTION_GRANTED)
            .remove(KEY_MP_RESULT_CODE)
            .remove(KEY_MP_INTENT_URI)
            .apply()
    }

    // -------------------------------------------------------- last activity & notification prefs

    fun storeLastActivity(context: Context, text: String, timestamp: Long = System.currentTimeMillis()) {
        secure(context).edit()
            .putString(KEY_LAST_ACTIVITY_TEXT, text)
            .putLong(KEY_LAST_ACTIVITY_TIME, timestamp)
            .apply()
    }

    fun lastActivityText(context: Context): String =
        secure(context).getString(KEY_LAST_ACTIVITY_TEXT, "") ?: ""

    fun lastActivityTime(context: Context): Long =
        secure(context).getLong(KEY_LAST_ACTIVITY_TIME, 0L)

    fun showQuickActionsInNotification(context: Context): Boolean =
        toggles(context).getBoolean(KEY_NOTIF_QUICK_ACTIONS, true)

    fun setShowQuickActionsInNotification(context: Context, show: Boolean) {
        toggles(context).edit().putBoolean(KEY_NOTIF_QUICK_ACTIONS, show).apply()
    }

    private const val KEY_WEBCAM_QUALITY = "webcam_quality"

    fun webcamQuality(context: Context): String =
        toggles(context).getString(KEY_WEBCAM_QUALITY, "hd") ?: "hd"

    fun setWebcamQuality(context: Context, mode: String) {
        toggles(context).edit().putString(KEY_WEBCAM_QUALITY, mode).apply()
    }

    // --------------------------------------------------------------- features

    fun hasExplicitFeature(context: Context, feature: Feature): Boolean =
        toggles(context).contains(feature.prefKey)

    fun featureEnabled(context: Context, feature: Feature): Boolean =
        toggles(context).getBoolean(feature.prefKey, feature.defaultOn)

    fun anyAutoStartFeatureEnabled(context: Context): Boolean =
        featureEnabled(context, Feature.SMS) ||
            featureEnabled(context, Feature.CALLS) ||
            featureEnabled(context, Feature.NOTIFICATIONS)

    fun setFeatureEnabled(context: Context, feature: Feature, enabled: Boolean) {
        toggles(context).edit().putBoolean(feature.prefKey, enabled).apply()
    }
}

enum class Feature(
    val prefKey: String,
    val label: String,
    val explanation: String,
    val defaultOn: Boolean,
) {
    SMS("sms", "SMS", "explain_sms", false),
    CALLS("calls", "Calls", "explain_calls", false),
    NOTIFICATIONS("notifications", "Notifications", "explain_notifications", false),
    CLIPBOARD("clipboard", "Clipboard", "explain_clipboard", false),
    FILES("files", "Files", "explain_files", false),
    SCREEN_MIRROR("screen_mirror", "Screen Mirror", "explain_screen_mirror", false),
    WEBCAM("webcam", "Webcam", "explain_webcam", false),
}
