package com.androidbridge.shared

import android.content.Context

/**
 * Headless feature-flag registry (Gate G1).
 *
 * All Phase 2–6 features default to `false` until individually verified on real hardware.
 * Intentionally has no Developer Panel UI; toggle via SharedPreferences / adb during gate testing.
 */
object FeatureFlags {

    private const val PREFS_NAME = "androidbridge_flags"

    const val MULTIPATH_WIFI_RESUME = "flag_multipath_wifi_resume"          // 2.1
    const val UNIVERSAL_OTP_PILL = "flag_universal_otp_pill"                // 2.2
    const val SCREENSHOT_TELEPORT = "flag_screenshot_teleport"              // 2.3
    const val LAZY_CLIPBOARD_2 = "flag_lazy_clipboard_2"                    // 2.4
    const val RICH_NOTIFICATIONS = "flag_rich_notifications"                // 2.5
    const val MAC_TO_APP_DROP = "flag_mac_to_app_drop"                      // 3.1
    const val CALL_MEDIA_AUTO_PAUSE = "flag_call_media_auto_pause"          // 3.2
    const val CONTINUITY_DOC_SCANNER = "flag_continuity_doc_scanner"        // 3.3

    fun isEnabled(context: Context, key: String): Boolean {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(key, false)
    }

    fun setEnabled(context: Context, key: String, enabled: Boolean) {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putBoolean(key, enabled).apply()
    }
}
