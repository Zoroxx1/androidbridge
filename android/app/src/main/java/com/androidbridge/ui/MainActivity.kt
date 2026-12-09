package com.androidbridge.ui

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Gravity
import android.view.WindowManager
import android.view.View
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Switch
import android.widget.TextView
import android.widget.Toast
import com.androidbridge.R
import com.androidbridge.features.FileTransferHandler
import com.androidbridge.service.BridgeAccessibilityService
import com.androidbridge.service.BridgeAgentService
import com.androidbridge.service.BridgeService
import com.androidbridge.service.ConnectionManager
import com.androidbridge.shared.BridgePrefs
import com.androidbridge.shared.Feature

/**
 * AndroidBridge main screen — dark Material layout built with the native View system.
 */
class MainActivity : Activity(), BridgeService.StatusListener {

    companion object {
        const val EXTRA_REQUEST_MIRROR = "com.androidbridge.EXTRA_REQUEST_MIRROR"

        @Volatile
        var isResumedActivity: Boolean = false

        private const val REQUEST_SMS = 101
        private const val REQUEST_CALLS = 102
        private const val REQUEST_FILES = 103
        private const val REQUEST_MIRROR = 104
        private const val REQUEST_SCREEN_CAPTURE = 105
        private const val REQUEST_PICK_FILE = 106
        private const val REQUEST_WEBCAM = 107
        private const val REQUEST_OVERLAY = 108
        private const val PREFS = "bridge_ui"
        private const val KEY_BATTERY_PROMPTED = "battery_prompted"
        private const val KEY_ALL_FILES_PROMPTED = "all_files_prompted"
        private const val KEY_OVERLAY_PROMPTED = "overlay_prompted"

        private const val COLOR_BG = 0xFF121212.toInt()
        private const val COLOR_CARD = 0xFF1E1E1E.toInt()
        private const val COLOR_ACCENT = 0xFF00897B.toInt()
        private const val COLOR_TEAL_BTN = 0xFF00695C.toInt()
        private const val COLOR_RED_BTN = 0xFFB71C1C.toInt()
        private const val COLOR_GREY_BTN = 0xFF424242.toInt()
        private const val COLOR_SECONDARY = 0xFFAAAAAA.toInt()
        private const val COLOR_HEADER_GREY = 0xFF757575.toInt()
        private const val COLOR_DIVIDER = 0xFF2C2C2C.toInt()
        private const val COLOR_GREEN = 0xFF4CAF50.toInt()
        private const val COLOR_ORANGE = 0xFFFF9800.toInt()
    }

    private lateinit var statusChip: TextView
    private lateinit var lastActivityText: TextView
    private lateinit var notifBanner: LinearLayout
    private lateinit var pairingCard: LinearLayout
    private lateinit var pairingCodeText: TextView
    private lateinit var refreshCodeButton: Button
    private lateinit var sendFilesCard: LinearLayout
    private lateinit var disconnectCard: LinearLayout
    private lateinit var restartCard: LinearLayout
    private lateinit var featureList: LinearLayout
    private lateinit var quickActionsSwitch: Switch
    private lateinit var batteryStatusView: TextView

    private val switches = mutableMapOf<Feature, Switch>()
    private val statusLabels = mutableMapOf<Feature, TextView>()
    private var awaitingAccessibilityForMirror = false

    private val connectionStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            val isConnected = intent?.getBooleanExtra("connected", false) ?: false
            runOnUiThread {
                refreshPairingCard()
                val detail = BridgeService.instance?.statusText()
                    ?: if (isConnected) "Connected" else "Searching..."
                render(isConnected, detail)
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        @Suppress("DEPRECATION")
        window.statusBarColor = COLOR_BG
        @Suppress("DEPRECATION")
        window.navigationBarColor = COLOR_BG
        actionBar?.hide()

        setContentView(buildContentView())

        buildFeatureRows()
        bindActions()
        maybeAskForAllFilesAccess()
        handleIncomingIntent(intent)
    }

    override fun onNewIntent(intent: Intent?) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingIntent(intent)
    }

    override fun onStart() {
        super.onStart()
        BridgeService.instance?.let { it.statusListener = this }
        if (BridgeService.instance == null) {
            BridgeService.start(this)
        }
        BridgeAgentService.start(this)
        refreshStatus()
        refreshPairingCard()
        if (intent?.getStringExtra("action") == "send_file") {
            intent.removeExtra("action")
            pickFiles()
        }
    }

    override fun onResume() {
        super.onResume()
        isResumedActivity = true
        val filter = IntentFilter(ConnectionManager.ACTION_CONNECTION_STATE_CHANGED)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(connectionStateReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            registerReceiver(connectionStateReceiver, filter)
        }
        BridgeService.instance?.let {
            it.statusListener = this
            it.wakeFromIdle()
        }
        if (BridgeService.instance == null) {
            BridgeService.start(this)
        }
        refreshStatus()
        refreshPairingCard()
        if (notificationsAccessGranted() &&
            !BridgePrefs.hasExplicitFeature(this, Feature.NOTIFICATIONS)
        ) {
            BridgePrefs.setFeatureEnabled(this, Feature.NOTIFICATIONS, true)
            com.androidbridge.features.NotificationHandler.ensureBoundAndSync(this, initialSync = true)
        }
        refreshNotificationBanner()
        refreshBatteryRow()
        refreshRows()
        if (awaitingAccessibilityForMirror &&
            BridgePrefs.featureEnabled(this, Feature.SCREEN_MIRROR) &&
            BridgeService.instance?.isScreenMirrorRunning() != true
        ) {
            awaitingAccessibilityForMirror = false
            promptScreenCapture()
        }
    }

    override fun onPause() {
        isResumedActivity = false
        try {
            unregisterReceiver(connectionStateReceiver)
        } catch (_: Throwable) {
        }
        super.onPause()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            BridgeService.instance?.syncClipboardIfNeeded()
        }
    }

    override fun onStop() {
        BridgeService.instance?.let {
            if (it.statusListener === this) it.statusListener = null
        }
        super.onStop()
    }

    // ------------------------------------------------------------- UI layout

    private fun dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

    private fun roundedBg(color: Int, radiusDp: Int = 12): GradientDrawable =
        GradientDrawable().apply {
            setColor(color)
            cornerRadius = dp(radiusDp).toFloat()
        }

    private fun outlinedBg(strokeColor: Int, radiusDp: Int = 12): GradientDrawable =
        GradientDrawable().apply {
            setColor(Color.TRANSPARENT)
            setStroke(dp(2), strokeColor)
            cornerRadius = dp(radiusDp).toFloat()
        }

    private fun buildContentView(): View {
        val scroll = ScrollView(this).apply {
            setBackgroundColor(COLOR_BG)
            isFillViewport = true
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(COLOR_BG)
            setPadding(dp(16), dp(20), dp(16), dp(32))
        }

        // STATUS CARD (#1E1E1E, rounded 16dp, 16dp padding)
        val statusCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = roundedBg(COLOR_CARD, 16)
            elevation = dp(4).toFloat()
            setPadding(dp(16), dp(16), dp(16), dp(16))
        }

        val titleView = TextView(this).apply {
            text = "AndroidBridge"
            textSize = 22f
            setTextColor(Color.WHITE)
            setTypeface(Typeface.DEFAULT_BOLD)
        }
        statusCard.addView(titleView)

        statusChip = TextView(this).apply {
            text = "● Searching..."
            textSize = 13f
            setTextColor(Color.WHITE)
            setTypeface(Typeface.DEFAULT_BOLD)
            background = roundedBg(0xFF555555.toInt(), 12)
            setPadding(dp(12), dp(6), dp(12), dp(6))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(10)
            }
        }
        statusCard.addView(statusChip)

        lastActivityText = TextView(this).apply {
            text = "Waiting for connection..."
            textSize = 12f
            setTextColor(COLOR_SECONDARY)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(8)
            }
        }
        statusCard.addView(lastActivityText)
        root.addView(statusCard)

        // PERSISTENT NOTIFICATION ACCESS WARNING BANNER
        notifBanner = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = roundedBg(0xFF3E2723.toInt(), 12)
            setPadding(dp(14), dp(12), dp(14), dp(12))
            minimumHeight = dp(48)
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(12)
            }
            val bannerText = TextView(this@MainActivity).apply {
                text = "⚠ Notification Access not granted — tap to enable"
                textSize = 13f
                setTextColor(COLOR_ORANGE)
                setTypeface(Typeface.DEFAULT_BOLD)
            }
            addView(bannerText)
            setOnClickListener { openNotificationAccessDialog() }
        }
        root.addView(notifBanner)

        // PAIRING CARD (#1E1E1E, 16dp rounded, 48sp teal monospace 0.3em spacing, teal outline button)
        pairingCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = roundedBg(COLOR_CARD, 16)
            elevation = dp(4).toFloat()
            setPadding(dp(20), dp(20), dp(20), dp(20))
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(16)
            }

            val pairTitle = TextView(this@MainActivity).apply {
                text = "Pair with Mac"
                textSize = 16f
                setTextColor(Color.WHITE)
                setTypeface(Typeface.DEFAULT_BOLD)
                gravity = Gravity.CENTER
            }
            addView(pairTitle)

            pairingCodeText = TextView(this@MainActivity).apply {
                textSize = 48f
                setTextColor(COLOR_ACCENT)
                typeface = Typeface.MONOSPACE
                setTypeface(Typeface.MONOSPACE, Typeface.BOLD)
                gravity = Gravity.CENTER
                letterSpacing = 0.3f
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    topMargin = dp(10)
                    bottomMargin = dp(14)
                }
            }
            addView(pairingCodeText)

            refreshCodeButton = Button(this@MainActivity).apply {
                text = "Refresh Code"
                isAllCaps = false
                setTextColor(COLOR_ACCENT)
                textSize = 14f
                setTypeface(Typeface.DEFAULT_BOLD)
                background = outlinedBg(COLOR_ACCENT, 12)
                minimumHeight = dp(48)
                setPadding(dp(24), dp(12), dp(24), dp(12))
            }
            addView(refreshCodeButton)
        }
        root.addView(pairingCard)

        // PRIMARY ACTIONS ROW (3 equal-weight cards, min 80dp tall)
        val actionsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(16)
            }
        }

        sendFilesCard = makeActionCard("📁", "Send Files", COLOR_TEAL_BTN)
        disconnectCard = makeActionCard("🔌", "Disconnect", COLOR_RED_BTN).apply {
            visibility = View.GONE
        }
        restartCard = makeActionCard("🔄", "Restart", COLOR_GREY_BTN)

        actionsRow.addView(sendFilesCard, actionCardParams(marginEndDp = 8))
        actionsRow.addView(disconnectCard, actionCardParams(marginEndDp = 8))
        actionsRow.addView(restartCard, actionCardParams(marginEndDp = 0))
        root.addView(actionsRow)

        // FEATURES HEADER (11sp uppercase grey #757575, 16dp left margin)
        val featuresHeader = TextView(this).apply {
            text = "FEATURES"
            textSize = 11f
            setTextColor(COLOR_HEADER_GREY)
            setTypeface(Typeface.DEFAULT_BOLD)
            letterSpacing = 0.14f
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(22)
                bottomMargin = dp(8)
                marginStart = dp(16)
            }
        }
        root.addView(featuresHeader)

        featureList = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = roundedBg(COLOR_CARD, 12)
        }
        root.addView(featureList)

        // NOTIFICATION QUICK ACTIONS TOGGLE (CHANGE 8)
        val settingsCard = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = roundedBg(COLOR_CARD, 12)
            minimumHeight = dp(56)
            setPadding(dp(16), dp(12), dp(16), dp(12))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(14)
            }
        }

        val quickLabel = TextView(this).apply {
            text = "Show quick actions in notification"
            textSize = 14f
            setTextColor(Color.WHITE)
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }

        quickActionsSwitch = Switch(this).apply {
            minimumHeight = dp(48)
            thumbTintList = ColorStateList.valueOf(COLOR_ACCENT)
            isChecked = BridgePrefs.showQuickActionsInNotification(this@MainActivity)
        }
        settingsCard.addView(quickLabel)
        settingsCard.addView(quickActionsSwitch)
        root.addView(settingsCard)

        // BACKGROUND SURVIVAL ROW (F4: explicit row instead of silent launch dialog)
        val batteryCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = roundedBg(COLOR_CARD, 12)
            setPadding(dp(16), dp(12), dp(16), dp(12))
            isClickable = true
            isFocusable = true
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(10)
            }
            setOnClickListener { promptBatteryOptimizationSettings() }
        }
        val batteryTitle = TextView(this).apply {
            text = "Background connection (Battery)"
            textSize = 14f
            setTextColor(Color.WHITE)
            setTypeface(Typeface.DEFAULT_BOLD)
        }
        val batteryHint = TextView(this).apply {
            text = "Allow background Wi-Fi reconnects without opening the app. Samsung: App info → Battery → Unrestricted."
            textSize = 11f
            setTextColor(COLOR_SECONDARY)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(3)
            }
        }
        batteryStatusView = TextView(this).apply {
            textSize = 12f
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(5)
            }
        }
        batteryCard.addView(batteryTitle)
        batteryCard.addView(batteryHint)
        batteryCard.addView(batteryStatusView)
        root.addView(batteryCard)

        scroll.addView(root)
        return scroll
    }

    private fun actionCardParams(marginEndDp: Int): LinearLayout.LayoutParams =
        LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
            marginEnd = dp(marginEndDp)
        }

    private fun makeActionCard(icon: String, label: String, color: Int): LinearLayout =
        LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            background = roundedBg(color, 12)
            elevation = dp(3).toFloat()
            minimumHeight = dp(80)
            setPadding(dp(12), dp(12), dp(12), dp(12))
            isClickable = true
            isFocusable = true

            val iconView = TextView(this@MainActivity).apply {
                text = icon
                textSize = 24f
                gravity = Gravity.CENTER
                setTextColor(Color.WHITE)
            }
            val labelView = TextView(this@MainActivity).apply {
                text = label
                textSize = 12f
                setTextColor(Color.WHITE)
                setTypeface(Typeface.DEFAULT_BOLD)
                gravity = Gravity.CENTER
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    topMargin = dp(6)
                }
            }
            addView(iconView)
            addView(labelView)
        }

    // ------------------------------------------------------------- actions

    private fun bindActions() {
        sendFilesCard.setOnClickListener { pickFiles() }

        disconnectCard.setOnClickListener {
            BridgeService.stop(this)
            Toast.makeText(this, R.string.disconnect, Toast.LENGTH_SHORT).show()
            refreshStatus()
        }

        restartCard.setOnClickListener {
            BridgeService.stop(this)
            Handler(Looper.getMainLooper()).postDelayed({
                BridgeService.start(this)
                refreshStatus()
                refreshPairingCard()
            }, 350L)
            Toast.makeText(this, "Restarting AndroidBridge...", Toast.LENGTH_SHORT).show()
        }

        refreshCodeButton.setOnClickListener {
            val code = BridgeService.newPairingCode(this)
            pairingCodeText.text = code
            Toast.makeText(this, R.string.code_regenerated, Toast.LENGTH_SHORT).show()
        }

        quickActionsSwitch.setOnCheckedChangeListener { _, isChecked ->
            BridgePrefs.setShowQuickActionsInNotification(this, isChecked)
            BridgeService.instance?.refreshNotification()
        }
    }

    private fun refreshPairingCard() {
        val isConnected = BridgeService.instance?.isConnected() == true
        if (BridgePrefs.hasPaired(this) && isConnected) {
            pairingCard.visibility = View.GONE
            return
        }
        pairingCard.visibility = View.VISIBLE
        val code = BridgePrefs.currentPairingCode(this)
        pairingCodeText.text = if (code.isNotEmpty()) {
            code
        } else {
            BridgeService.newPairingCode(this)
        }
    }

    private fun refreshNotificationBanner() {
        notifBanner.visibility = if (!notificationsAccessGranted()) View.VISIBLE else View.GONE
    }

    private fun pickFiles() {
        startActivityForResult(FileTransferHandler.createMultiFilePickerIntent(), REQUEST_PICK_FILE)
    }

    private fun streamUri(intent: Intent): Uri? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(Intent.EXTRA_STREAM)
        }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        if (intent.getStringExtra("action") == "send_file") {
            intent.removeExtra("action")
            pickFiles()
            return
        }
        if (intent.getBooleanExtra(EXTRA_REQUEST_MIRROR, false)) {
            intent.removeExtra(EXTRA_REQUEST_MIRROR)
            promptScreenCapture()
            return
        }
        handleShareIntent(intent)
    }

    private fun handleShareIntent(intent: Intent?) {
        if (intent == null) return

        if (intent.action == Intent.ACTION_VIEW) {
            val url = intent.data?.toString() ?: ""
            if (url.startsWith("http://") || url.startsWith("https://")) {
                val title = intent.getStringExtra(Intent.EXTRA_SUBJECT)
                    ?: intent.getStringExtra(Intent.EXTRA_TITLE)
                    ?: ""
                BridgeService.instance?.sendHandoff(url, title)
                Toast.makeText(this, "Sent page to Mac", Toast.LENGTH_SHORT).show()
                return
            }
        }

        if (intent.action == Intent.ACTION_SEND && intent.type == "text/plain") {
            val text = intent.getStringExtra(Intent.EXTRA_TEXT) ?: ""
            val urlMatch = Regex("https?://\\S+").find(text)?.value
            if (urlMatch != null) {
                val title = intent.getStringExtra(Intent.EXTRA_SUBJECT) ?: ""
                BridgeService.instance?.sendHandoff(urlMatch, title)
                Toast.makeText(this, "Sent link to Mac", Toast.LENGTH_SHORT).show()
                return
            }
        }

        val uris: List<Uri> = when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(streamUri(intent))
            Intent.ACTION_SEND_MULTIPLE -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
                }
            }
            Intent.ACTION_VIEW -> listOfNotNull(intent.data)
            else -> emptyList()
        }
        if (uris.isEmpty()) return

        // Fast path: if Mac agent is connected, pop the instant lazy DragReadyChip with all
        // selected files (1, 10, 100+ — even scrolled off-screen) and return right back to the app.
        if (BridgeAgentService.instance?.offerSharedUrisToMac(uris) == true) {
            val msg = if (uris.size == 1) "Ready on Mac: 1 item" else "Ready on Mac: ${uris.size} items"
            Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
            finish()
            return
        }

        val service = BridgeService.instance
        if (service == null) {
            BridgeService.start(this)
            Toast.makeText(this, R.string.starting_bridge, Toast.LENGTH_SHORT).show()
        } else {
            service.sendFiles(uris)
            val msg = if (uris.size == 1) "Sending file to Mac..." else "Sending ${uris.size} files to Mac..."
            Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
        }
    }

    // ------------------------------------------------------------- status UI

    override fun onStatusChanged(connected: Boolean, detail: String) {
        runOnUiThread {
            refreshPairingCard()
            render(connected, detail)
        }
    }

    private fun refreshStatus() {
        val service = BridgeService.instance
        render(service?.isConnected() == true, service?.statusText() ?: "Searching...")
    }

    private fun render(connected: Boolean, detail: String) {
        if (BridgeService.instance?.isWebcamRunning() == true) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
        if (connected) {
            statusChip.text = "● Connected"
            statusChip.background = roundedBg(COLOR_ACCENT, 12)
            disconnectCard.visibility = View.VISIBLE
        } else {
            statusChip.text = "● Searching..."
            statusChip.background = roundedBg(0xFF555555.toInt(), 12)
            disconnectCard.visibility = View.GONE
        }

        val activity = BridgeService.instance?.formattedLastActivity() ?: ""
        lastActivityText.text = when {
            activity.isNotEmpty() -> activity
            connected -> detail
            else -> BridgePrefs.lastLinkDescription(this)
                .takeIf { it.isNotEmpty() }
                ?.let { "Last link: $it" }
                ?: "Waiting for Mac on local network..."
        }
    }

    // ------------------------------------------------------- feature toggles

    private fun featureIcon(feature: Feature): String = when (feature) {
        Feature.SMS -> "💬"
        Feature.CALLS -> "📞"
        Feature.NOTIFICATIONS -> "🔔"
        Feature.CLIPBOARD -> "📋"
        Feature.FILES -> "📁"
        Feature.SCREEN_MIRROR -> "📱"
        Feature.WEBCAM -> "📷"
    }

    private fun buildFeatureRows() {
        featureList.removeAllViews()
        switches.clear()
        statusLabels.clear()

        val entries = Feature.entries
        entries.forEachIndexed { index, feature ->
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                minimumHeight = dp(56)
                setPadding(dp(16), dp(12), dp(16), dp(12))
            }

            val iconView = TextView(this).apply {
                text = featureIcon(feature)
                textSize = 20f
                layoutParams = LinearLayout.LayoutParams(dp(34), LinearLayout.LayoutParams.WRAP_CONTENT)
            }

            val textCol = LinearLayout(this).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            }

            val titleView = TextView(this).apply {
                text = feature.label
                textSize = 15f
                setTextColor(Color.WHITE)
                setTypeface(Typeface.DEFAULT_BOLD)
            }

            val permView = TextView(this).apply {
                textSize = 12f
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    topMargin = dp(2)
                }
            }

            textCol.addView(titleView)
            textCol.addView(permView)

            val toggle = Switch(this).apply {
                minimumHeight = dp(48)
                thumbTintList = ColorStateList.valueOf(COLOR_ACCENT)
                setOnCheckedChangeListener(null)
                isChecked = BridgePrefs.featureEnabled(this@MainActivity, feature)
            }

            applyPermissionStatus(feature, permView)

            permView.setOnClickListener {
                if (!hasFeaturePermission(feature)) {
                    enableFeature(feature, permView, toggle)
                }
            }

            toggle.setOnCheckedChangeListener { _, isChecked ->
                if (isChecked) enableFeature(feature, permView, toggle)
                else disableFeature(feature, permView)
            }

            row.addView(iconView)
            row.addView(textCol)
            row.addView(toggle)
            featureList.addView(row)

            if (index < entries.size - 1) {
                val divider = View(this).apply {
                    setBackgroundColor(COLOR_DIVIDER)
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        dp(1),
                    )
                }
                featureList.addView(divider)
            }

            switches[feature] = toggle
            statusLabels[feature] = permView
        }
    }

    private fun isAccessibilityEnabled(): Boolean {
        if (BridgeAccessibilityService.isAvailable()) return true
        val enabledServices = Settings.Secure.getString(
            contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
        ) ?: return false
        return enabledServices.contains(packageName)
    }

    private fun hasFeaturePermission(feature: Feature): Boolean = when (feature) {
        Feature.NOTIFICATIONS -> notificationsAccessGranted()
        Feature.CLIPBOARD, Feature.SCREEN_MIRROR -> isAccessibilityEnabled()
        Feature.CALLS -> {
            val required = permissionsFor(feature).filter { it != Manifest.permission.BLUETOOTH_CONNECT }
            required.all { checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
        }
        else -> {
            val perms = permissionsFor(feature)
            perms.all { checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }
        }
    }

    private fun applyPermissionStatus(feature: Feature, statusView: TextView) {
        if (hasFeaturePermission(feature)) {
            statusView.text = if (feature == Feature.WEBCAM) "✓ camera granted" else "✓ granted"
            statusView.setTextColor(COLOR_GREEN)
        } else {
            statusView.text = "⚠ tap to grant"
            statusView.setTextColor(COLOR_ORANGE)
        }
    }

    private fun disableFeature(feature: Feature, statusView: TextView) {
        BridgePrefs.setFeatureEnabled(this, feature, false)
        applyPermissionStatus(feature, statusView)
        if (feature == Feature.SCREEN_MIRROR) {
            BridgeService.instance?.stopScreenMirror()
        } else if (feature == Feature.WEBCAM) {
            BridgeService.instance?.stopWebcam()
        }
        BridgeService.instance?.applyFeatureState()
    }

    private fun openNotificationAccessDialog() {
        AlertDialog.Builder(this)
            .setTitle(getString(R.string.explain_title, Feature.NOTIFICATIONS.label))
            .setMessage("AndroidBridge needs Notification Access in Android Settings to mirror your phone notifications to your Mac.")
            .setPositiveButton(R.string.grant) { _, _ ->
                BridgePrefs.setFeatureEnabled(this, Feature.NOTIFICATIONS, true)
                startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
            }
            .setNegativeButton(R.string.cancel) { _, _ -> refreshRows() }
            .setOnCancelListener { refreshRows() }
            .show()
    }

    private fun enableFeature(
        feature: Feature,
        statusView: TextView,
        toggle: Switch,
    ) {
        if (feature == Feature.NOTIFICATIONS) {
            if (!notificationsAccessGranted()) {
                openNotificationAccessDialog()
            } else {
                commitFeature(feature, statusView)
                com.androidbridge.features.NotificationHandler.ensureBoundAndSync(this, initialSync = true)
            }
            return
        }

        if (feature == Feature.CLIPBOARD) {
            commitFeature(feature, statusView)
            if (!isAccessibilityEnabled()) {
                AlertDialog.Builder(this)
                    .setTitle("Accessibility Required")
                    .setMessage("Clipboard sync from phone requires Accessibility permission")
                    .setPositiveButton("Open Settings") { _, _ ->
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                    }
                    .setNegativeButton(R.string.cancel, null)
                    .show()
            }
            return
        }

        val permissions = permissionsFor(feature)
        if (permissions.isEmpty()) {
            commitFeature(feature, statusView)
            if (feature == Feature.SCREEN_MIRROR) ensureAccessibilityThenCapture()
            return
        }

        val missing = permissions.filter {
            checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
        }

        val requiredMissing = if (feature == Feature.CALLS) {
            missing.filter { it != Manifest.permission.BLUETOOTH_CONNECT }
        } else {
            missing
        }

        if (requiredMissing.isEmpty()) {
            commitFeature(feature, statusView)
            if (feature == Feature.SCREEN_MIRROR) ensureAccessibilityThenCapture()
            if (feature == Feature.WEBCAM) ensureOverlayThenStartWebcam()
            if (feature == Feature.CALLS && missing.contains(Manifest.permission.BLUETOOTH_CONNECT)) {
                requestPermissions(missing.toTypedArray(), requestCodeFor(feature))
            }
            return
        }

        showExplanation(feature) {
            requestPermissions(missing.toTypedArray(), requestCodeFor(feature))
        }
    }

    private fun showExplanation(feature: Feature, onGrant: () -> Unit) {
        val resId = identifierFor(feature.explanation)
        val msg = if (resId != 0) {
            getString(resId)
        } else {
            "AndroidBridge needs Camera and Microphone permissions to use your phone as a Mac webcam."
        }
        AlertDialog.Builder(this)
            .setTitle(getString(R.string.explain_title, feature.label))
            .setMessage(msg)
            .setPositiveButton(R.string.grant) { _, _ -> onGrant() }
            .setNegativeButton(R.string.cancel) { _, _ -> refreshRows() }
            .setOnCancelListener { refreshRows() }
            .show()
    }

    private fun commitFeature(feature: Feature, statusView: TextView) {
        BridgePrefs.setFeatureEnabled(this, feature, true)
        applyPermissionStatus(feature, statusView)
        BridgeService.instance?.applyFeatureState()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        val feature = featureFor(requestCode) ?: return
        val allGranted = if (feature == Feature.CALLS) {
            // BLUETOOTH_CONNECT is optional (only needed for BT SCO VoIP routing).
            hasFeaturePermission(Feature.CALLS)
        } else {
            grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        }

        if (allGranted) {
            val statusView = statusLabels[feature] ?: return
            commitFeature(feature, statusView)
            if (feature == Feature.SCREEN_MIRROR) ensureAccessibilityThenCapture()
            if (feature == Feature.WEBCAM) ensureOverlayThenStartWebcam()
        } else {
            Toast.makeText(
                this,
                getString(R.string.permission_denied, feature.label),
                Toast.LENGTH_LONG,
            ).show()
            refreshRows()
        }
    }

    private fun ensureAccessibilityThenCapture() {
        if (!isAccessibilityEnabled()) {
            AlertDialog.Builder(this)
                .setTitle(getString(R.string.explain_title, Feature.SCREEN_MIRROR.label))
                .setMessage(R.string.explain_accessibility)
                .setPositiveButton(R.string.grant) { _, _ ->
                    awaitingAccessibilityForMirror = true
                    startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                }
                .setNegativeButton(R.string.cancel) { _, _ -> promptScreenCapture() }
                .show()
        } else {
            promptScreenCapture()
        }
    }

    private fun ensureOverlayThenStartWebcam() {
        if (!Settings.canDrawOverlays(this)) {
            AlertDialog.Builder(this)
                .setTitle("Floating Camera Preview")
                .setMessage("Allow Draw Over Other Apps so AndroidBridge can show a small camera preview while streaming to your Mac.")
                .setPositiveButton(R.string.grant) { _, _ ->
                    startActivityForResult(
                        Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")),
                        REQUEST_OVERLAY,
                    )
                }
                .setNegativeButton("Skip") { _, _ ->
                    BridgeService.instance?.startWebcam()
                }
                .show()
        } else {
            BridgeService.instance?.startWebcam()
        }
    }

    private fun promptScreenCapture() {
        val manager = getSystemService(MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        startActivityForResult(manager.createScreenCaptureIntent(), REQUEST_SCREEN_CAPTURE)
    }

    @Deprecated("Platform callback; see the Activity Result note on this class.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            REQUEST_SCREEN_CAPTURE ->
                if (resultCode == RESULT_OK && data != null) {
                    val service = BridgeService.instance
                    if (service == null) {
                        BridgeService.start(this)
                        Toast.makeText(this, R.string.starting_bridge, Toast.LENGTH_SHORT).show()
                    } else {
                        service.startScreenMirror(resultCode, data)
                    }
                }

            REQUEST_OVERLAY -> {
                BridgeService.instance?.startWebcam()
            }

            REQUEST_PICK_FILE ->
                if (resultCode == RESULT_OK && data != null) {
                    val uris = mutableListOf<Uri>()
                    val clip = data.clipData
                    if (clip != null && clip.itemCount > 0) {
                        for (i in 0 until clip.itemCount) {
                            clip.getItemAt(i)?.uri?.let { uris.add(it) }
                        }
                    } else {
                        data.data?.let { uris.add(it) }
                    }
                    if (uris.isNotEmpty()) {
                        BridgeService.instance?.sendFiles(uris)
                        val msg = if (uris.size == 1) "Sending 1 file..." else "Sending ${uris.size} files..."
                        Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
                    }
                }
        }
    }

    // ------------------------------------------------------------ permissions

    private fun permissionsFor(feature: Feature): Array<String> = when (feature) {
        Feature.SMS -> arrayOf(
            Manifest.permission.READ_SMS,
            Manifest.permission.RECEIVE_SMS,
            Manifest.permission.SEND_SMS,
        )

        Feature.CALLS -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            arrayOf(
                Manifest.permission.READ_CALL_LOG,
                Manifest.permission.ANSWER_PHONE_CALLS,
                Manifest.permission.CALL_PHONE,
                Manifest.permission.READ_PHONE_STATE,
                Manifest.permission.READ_CONTACTS,
                Manifest.permission.RECORD_AUDIO,
                Manifest.permission.BLUETOOTH_CONNECT,
            )
        } else {
            arrayOf(
                Manifest.permission.READ_CALL_LOG,
                Manifest.permission.ANSWER_PHONE_CALLS,
                Manifest.permission.CALL_PHONE,
                Manifest.permission.READ_PHONE_STATE,
                Manifest.permission.READ_CONTACTS,
                Manifest.permission.RECORD_AUDIO,
            )
        }

        Feature.NOTIFICATIONS -> emptyArray()

        Feature.CLIPBOARD -> emptyArray()

        Feature.FILES -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            emptyArray()
        } else {
            arrayOf(
                Manifest.permission.READ_EXTERNAL_STORAGE,
                Manifest.permission.WRITE_EXTERNAL_STORAGE,
            )
        }

        Feature.SCREEN_MIRROR -> emptyArray()

        Feature.WEBCAM -> arrayOf(
            Manifest.permission.CAMERA,
            Manifest.permission.RECORD_AUDIO,
        )
    }

    private fun requestCodeFor(feature: Feature): Int = when (feature) {
        Feature.SMS -> REQUEST_SMS
        Feature.CALLS -> REQUEST_CALLS
        Feature.FILES -> REQUEST_FILES
        Feature.WEBCAM -> REQUEST_WEBCAM
        else -> REQUEST_MIRROR
    }

    private fun featureFor(requestCode: Int): Feature? = when (requestCode) {
        REQUEST_SMS -> Feature.SMS
        REQUEST_CALLS -> Feature.CALLS
        REQUEST_FILES -> Feature.FILES
        REQUEST_MIRROR -> Feature.SCREEN_MIRROR
        REQUEST_WEBCAM -> Feature.WEBCAM
        else -> null
    }

    private fun identifierFor(name: String): Int =
        resources.getIdentifier(name, "string", packageName)

    private fun notificationsAccessGranted(): Boolean {
        val flat = Settings.Secure.getString(
            contentResolver,
            "enabled_notification_listeners",
        ) ?: return false
        return flat.contains(packageName)
    }

    private fun refreshRows() {
        for (feature in Feature.entries) {
            val toggle = switches[feature] ?: continue
            val statusView = statusLabels[feature] ?: continue

            toggle.setOnCheckedChangeListener(null)
            toggle.isChecked = BridgePrefs.featureEnabled(this, feature)
            toggle.setOnCheckedChangeListener { _, isChecked ->
                if (isChecked) enableFeature(feature, statusView, toggle)
                else disableFeature(feature, statusView)
            }
            applyPermissionStatus(feature, statusView)
        }
    }

    private fun refreshBatteryRow() {
        val power = getSystemService(POWER_SERVICE) as? android.os.PowerManager ?: return
        val unrestricted = Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
            power.isIgnoringBatteryOptimizations(packageName)
        if (unrestricted) {
            batteryStatusView.text = "✓ Unrestricted (recommended)"
            batteryStatusView.setTextColor(COLOR_GREEN)
        } else {
            batteryStatusView.text = "⚠ Optimized — tap to allow Unrestricted"
            batteryStatusView.setTextColor(COLOR_ORANGE)
        }
    }

    private fun promptBatteryOptimizationSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val power = getSystemService(POWER_SERVICE) as? android.os.PowerManager ?: return
        if (power.isIgnoringBatteryOptimizations(packageName)) {
            Toast.makeText(this, "Background battery is already Unrestricted", Toast.LENGTH_SHORT).show()
            return
        }

        AlertDialog.Builder(this)
            .setTitle(R.string.battery_title)
            .setMessage(R.string.battery_message)
            .setPositiveButton(R.string.grant) { _, _ ->
                try {
                    startActivity(
                        Intent(
                            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                            Uri.parse("package:$packageName"),
                        ),
                    )
                } catch (_: Throwable) {
                    startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                }
            }
            .setNegativeButton(R.string.cancel, null)
            .show()
    }

    private fun maybeAskForAllFilesAccess() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        if (Environment.isExternalStorageManager()) return
        val prefs = getSharedPreferences(PREFS, MODE_PRIVATE)
        if (prefs.getBoolean(KEY_ALL_FILES_PROMPTED, false)) return
        prefs.edit().putBoolean(KEY_ALL_FILES_PROMPTED, true).apply()

        AlertDialog.Builder(this)
            .setTitle("All Files Access")
            .setMessage("Grant All Files Access so AndroidBridge can browse phone folders and drag & drop files directly to your Mac.")
            .setPositiveButton(R.string.grant) { _, _ ->
                try {
                    startActivity(
                        Intent(
                            Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                            Uri.parse("package:$packageName"),
                        ),
                    )
                } catch (_: Throwable) {
                    startActivity(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
                }
            }
            .setNegativeButton(R.string.cancel, null)
            .show()
    }

    private fun maybeAskForOverlayPermission() {
        if (Settings.canDrawOverlays(this)) return
        val prefs = getSharedPreferences(PREFS, MODE_PRIVATE)
        if (prefs.getBoolean(KEY_OVERLAY_PROMPTED, false)) return
        prefs.edit().putBoolean(KEY_OVERLAY_PROMPTED, true).apply()

        AlertDialog.Builder(this)
            .setTitle("Display Over Other Apps")
            .setMessage("Allow Display Over Other Apps so AndroidBridge can show a floating 'Drop here for Mac' pill when you drag files in My Files or Gallery.")
            .setPositiveButton(R.string.grant) { _, _ ->
                startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                        Uri.parse("package:$packageName"),
                    ),
                )
            }
            .setNegativeButton(R.string.cancel, null)
            .show()
    }
}
