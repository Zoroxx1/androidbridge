package com.androidbridge.receivers

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import com.androidbridge.service.BridgeService
import com.androidbridge.shared.BridgePrefs

/**
 * Restarts the background service after a reboot.
 *
 * The bridge must survive a phone restart without the user ever opening the app
 * whenever SMS, Calls, or Notifications were enabled before shutdown.
 */
class BootReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED &&
            intent.action != Intent.ACTION_LOCKED_BOOT_COMPLETED
        ) {
            return
        }
        if (!BridgePrefs.anyAutoStartFeatureEnabled(context)) {
            return
        }
        val serviceIntent = Intent(context, BridgeService::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            context.startForegroundService(serviceIntent)
        } else {
            context.startService(serviceIntent)
        }
    }
}
