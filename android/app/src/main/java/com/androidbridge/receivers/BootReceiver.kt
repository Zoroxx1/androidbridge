package com.androidbridge.receivers

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import com.androidbridge.service.BridgeService

/**
 * Restarts the background service after a reboot.
 *
 * The bridge must survive a phone restart without the user ever opening the app,
 * so BOOT_COMPLETED starts the foreground service directly (API 26+ requires
 * startForegroundService, which the service answers with its notification).
 */
class BootReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED &&
            intent.action != Intent.ACTION_LOCKED_BOOT_COMPLETED
        ) {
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
