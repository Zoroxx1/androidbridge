package com.androidbridge.service

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper
import android.util.Log

/**
 * mDNS lane of the discovery race (Rule 3: it starts at the same instant as WebRTC).
 *
 * Registers  _androidbridge._tcp  on port 8765 so any Mac on the same network
 * (including a phone hotspot) resolves the phone automatically in under two seconds.
 * No IP address is ever typed or hardcoded anywhere in this product.
 */
class MdnsManager(context: Context) {

    companion object {
        const val SERVICE_TYPE = "_androidbridge._tcp"
        const val SERVICE_NAME = "AndroidBridge"
        const val PORT = 8765
        private const val TAG = "AndroidBridge/mDNS"
    }

    private val nsdManager: NsdManager =
        context.applicationContext.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var registration: NsdServiceInfo? = null

    @Volatile
    private var registering: Boolean = false

    @Volatile
    private var listener: NsdManager.RegistrationListener? = null

    /** Registers the service. Idempotent — a second call is a no-op. */
    fun registerService() {
        if (registration != null || registering) return
        registering = true

        val serviceInfo = NsdServiceInfo().apply {
            serviceName = SERVICE_NAME
            serviceType = SERVICE_TYPE
            port = PORT
            setAttribute("agentPort", BridgeAgentService.TLS_PORT.toString())
        }

        val registrationListener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) {
                registering = false
                registration = info
                Log.i(TAG, "registered ${info.serviceName} on port ${info.port}")
            }

            override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) {
                // Never fatal: the WebRTC lane is racing in parallel and mDNS can be
                // retried by the next service start without bothering the user.
                registering = false
                registration = null
                Log.w(TAG, "registration failed code=$errorCode")
            }

            override fun onServiceUnregistered(info: NsdServiceInfo) {
                registering = false
                Log.i(TAG, "unregistered ${info.serviceName}")
            }

            override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) {
                registering = false
                Log.w(TAG, "unregistration failed code=$errorCode")
            }
        }

        listener = registrationListener
        try {
            nsdManager.registerService(serviceInfo, NsdManager.PROTOCOL_DNS_SD, registrationListener)
        } catch (e: IllegalArgumentException) {
            // Thrown when the service is already registered on this process.
            registering = false
            Log.w(TAG, "registerService ignored: ${e.message}")
        }
    }

    /** Unregisters and freshly re-registers NSD after network transitions. */
    fun reregisterService() {
        unregisterService()
        mainHandler.postDelayed({ registerService() }, 150L)
    }

    /** Unregisters the service. Idempotent. */
    fun unregisterService() {
        registering = false
        val current = listener ?: return
        listener = null
        try {
            nsdManager.unregisterService(current)
        } catch (e: IllegalArgumentException) {
            Log.w(TAG, "unregisterService ignored: ${e.message}")
        }
        registration = null
    }
}
