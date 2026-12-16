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
import android.util.Log
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.FrameLayout
import android.widget.ImageView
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
        private const val TAG = "AndroidBridge/ui"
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
        private const val REQUEST_NOTIFICATIONS_PERM = 109
        private const val PREFS = "bridge_ui"
        private const val KEY_BATTERY_PROMPTED = "battery_prompted"
        private const val KEY_ALL_FILES_PROMPTED = "all_files_prompted"
        private const val KEY_OVERLAY_PROMPTED = "overlay_prompted"
        private const val KEY_NOTIFICATION_LISTENER_PROMPTED = "notification_listener_prompted"
        private const val KEY_OEM_BACKGROUND_SURVIVAL_PROMPTED = "oem_background_survival_prompted"

        private const val COLOR_BG = BridgeTokens.Colors.CANVAS
        private const val COLOR_ACCENT = BridgeTokens.Colors.BRAND_TEAL
        private const val COLOR_TEAL_BTN = BridgeTokens.Colors.BRAND_TEAL_DEEP
        private const val COLOR_RED_BTN = BridgeTokens.Colors.CORAL_CARD
        private const val COLOR_GREY_BTN = BridgeTokens.Colors.SURFACE_2
    }

    private lateinit var statusDotView: View
    private lateinit var statusChip: TextView
    private lateinit var bridgeLineView: View
    private lateinit var bridgeStatusLabel: TextView
    private lateinit var macBadgeView: FrameLayout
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
    private val featureCards = mutableMapOf<Feature, LinearLayout>()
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
        maybeAskForPostNotifications()
        maybeAskForNotificationListener()
        maybeAskForAllFilesAccess()
        maybeAskForOverlayPermission()
        maybeAskForOemBackgroundSurvival()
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
            Log.w(TAG, "unregisterReceiver connectionStateReceiver failed")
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

    private fun dp(value: Int): Int = BridgeTokens.dp(this, value)

    private fun roundedBg(color: Int, radiusDp: Int = 12): GradientDrawable =
        BridgeTokens.surface(this, fillColor = color, radiusDp = radiusDp, strokeColor = Color.TRANSPARENT, strokeDp = 0)

    private fun makeIconBadge(
        drawableRes: Int,
        bgColor: Int,
        iconTint: Int = Color.WHITE,
        boxDp: Int = 36,
        iconDp: Int = 20,
        radiusDp: Int = 10,
        strokeColor: Int = Color.TRANSPARENT,
    ): FrameLayout {
        val box = FrameLayout(this).apply {
            background = BridgeTokens.surface(
                this@MainActivity,
                fillColor = bgColor,
                radiusDp = radiusDp,
                strokeColor = strokeColor,
                strokeDp = if (strokeColor != Color.TRANSPARENT) 1 else 0,
            )
            layoutParams = LinearLayout.LayoutParams(dp(boxDp), dp(boxDp))
        }
        val icon = ImageView(this).apply {
            setImageResource(drawableRes)
            setColorFilter(iconTint)
            scaleType = ImageView.ScaleType.FIT_CENTER
            val p = dp((boxDp - iconDp) / 2)
            setPadding(p, p, p, p)
        }
        box.addView(icon, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
        return box
    }

    private fun styleStatusBadge(view: TextView, ok: Boolean, text: String) {
        view.text = text
        view.textSize = 11f
        view.setTypeface(Typeface.DEFAULT_BOLD)
        if (ok) {
            view.setTextColor(BridgeTokens.Colors.EMERALD_TEXT)
            view.background = BridgeTokens.pill(this, BridgeTokens.Colors.EMERALD_SOFT, 0x3366DF97.toInt())
        } else {
            view.setTextColor(BridgeTokens.Colors.AMBER_TEXT)
            view.background = BridgeTokens.pill(this, BridgeTokens.Colors.AMBER_SOFT, 0x33FFB74D.toInt())
        }
        view.setPadding(dp(9), dp(3), dp(9), dp(3))
    }

    private fun buildContentView(): View {
        val scroll = ScrollView(this).apply {
            setBackgroundColor(COLOR_BG)
            isFillViewport = true
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(COLOR_BG)
            setPadding(dp(16), dp(20), dp(16), dp(36))
        }

        // HERO STATUS & BRIDGE DIAGRAM CARD
        val statusCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = BridgeTokens.surface(this@MainActivity, BridgeTokens.Colors.SURFACE_1, radiusDp = 22)
            setPadding(dp(16), dp(16), dp(16), dp(14))
        }

        val heroTopRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val titleCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginEnd = dp(8)
            }
        }
        val titleView = TextView(this).apply {
            text = "AndroidBridge"
            textSize = 22f
            setTextColor(BridgeTokens.Colors.TEXT_PRIMARY)
            setTypeface(Typeface.DEFAULT_BOLD)
        }
        val subtitleView = TextView(this).apply {
            text = "CONTINUITY COMPANION"
            textSize = 10.5f
            letterSpacing = 0.12f
            setTextColor(BridgeTokens.Colors.BRAND_TEAL)
            setTypeface(Typeface.DEFAULT_BOLD)
        }
        titleCol.addView(titleView)
        titleCol.addView(subtitleView)
        heroTopRow.addView(titleCol)

        val pillContainer = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = BridgeTokens.pill(this@MainActivity, BridgeTokens.Colors.SURFACE_3, BridgeTokens.Colors.HAIRLINE)
            setPadding(dp(11), dp(6), dp(12), dp(6))
        }
        statusDotView = View(this).apply {
            background = BridgeTokens.pill(this@MainActivity, BridgeTokens.Colors.TEXT_TERTIARY)
            layoutParams = LinearLayout.LayoutParams(dp(7), dp(7)).apply {
                marginEnd = dp(6)
            }
        }
        statusChip = TextView(this).apply {
            text = "Searching…"
            textSize = 12f
            setTextColor(BridgeTokens.Colors.TEXT_PRIMARY)
            setTypeface(Typeface.DEFAULT_BOLD)
        }
        pillContainer.addView(statusDotView)
        pillContainer.addView(statusChip)
        heroTopRow.addView(pillContainer)
        statusCard.addView(heroTopRow)

        // Visual Phone <-> Mac Link Visualizer
        val bridgeBox = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = BridgeTokens.surface(this@MainActivity, BridgeTokens.Colors.SURFACE_2, radiusDp = 16)
            setPadding(dp(14), dp(12), dp(14), dp(12))
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(14)
            }
        }

        val phoneCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
        }
        val phoneBadge = makeIconBadge(
            drawableRes = R.drawable.ic_ab_bridge,
            bgColor = BridgeTokens.Colors.BRAND_TEAL_TINT,
            iconTint = BridgeTokens.Colors.BRAND_TEAL,
            boxDp = 40,
            iconDp = 21,
            radiusDp = 12,
            strokeColor = 0x5500897B.toInt(),
        )
        val phoneLbl = TextView(this).apply {
            text = "Galaxy"
            textSize = 10.5f
            setTextColor(BridgeTokens.Colors.TEXT_SECONDARY)
            setTypeface(Typeface.DEFAULT_BOLD)
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                topMargin = dp(4)
            }
        }
        phoneCol.addView(phoneBadge)
        phoneCol.addView(phoneLbl)

        val linkCenterCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(10)
                marginEnd = dp(10)
            }
        }
        bridgeStatusLabel = TextView(this).apply {
            text = "Looking on Wi-Fi"
            textSize = 10.5f
            setTextColor(BridgeTokens.Colors.TEXT_SECONDARY)
            setTypeface(Typeface.DEFAULT_BOLD)
            gravity = Gravity.CENTER
        }
        bridgeLineView = View(this).apply {
            background = BridgeTokens.pill(this@MainActivity, BridgeTokens.Colors.SURFACE_3)
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(3)).apply {
                topMargin = dp(5)
            }
        }
        linkCenterCol.addView(bridgeStatusLabel)
        linkCenterCol.addView(bridgeLineView)

        val macCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
        }
        macBadgeView = makeIconBadge(
            drawableRes = R.drawable.ic_ab_desktop,
            bgColor = BridgeTokens.Colors.SURFACE_3,
            iconTint = BridgeTokens.Colors.TEXT_SECONDARY,
            boxDp = 40,
            iconDp = 21,
            radiusDp = 12,
            strokeColor = BridgeTokens.Colors.HAIRLINE,
        )
        val macLbl = TextView(this).apply {
            text = "Mac"
            textSize = 10.5f
            setTextColor(BridgeTokens.Colors.TEXT_SECONDARY)
            setTypeface(Typeface.DEFAULT_BOLD)
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                topMargin = dp(4)
            }
        }
        macCol.addView(macBadgeView)
        macCol.addView(macLbl)

        bridgeBox.addView(phoneCol)
        bridgeBox.addView(linkCenterCol)
        bridgeBox.addView(macCol)
        statusCard.addView(bridgeBox)

        lastActivityText = TextView(this).apply {
            text = "Waiting for Mac on local network…"
            textSize = 12f
            setTextColor(BridgeTokens.Colors.TEXT_SECONDARY)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(11)
            }
        }
        statusCard.addView(lastActivityText)
        root.addView(statusCard)

        // PERSISTENT NOTIFICATION ACCESS WARNING BANNER
        notifBanner = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = BridgeTokens.rippleSurface(
                this@MainActivity,
                fillColor = BridgeTokens.Colors.WARNING_BANNER,
                radiusDp = 14,
                strokeColor = 0x55FFB74D.toInt(),
            )
            setPadding(dp(14), dp(12), dp(14), dp(12))
            minimumHeight = dp(52)
            visibility = View.GONE
            isClickable = true
            isFocusable = true
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(12)
            }
            val warnIcon = ImageView(this@MainActivity).apply {
                setImageResource(R.drawable.ic_ab_warning)
                setColorFilter(BridgeTokens.Colors.AMBER_TEXT)
                layoutParams = LinearLayout.LayoutParams(dp(18), dp(18)).apply {
                    marginEnd = dp(10)
                }
            }
            val bannerText = TextView(this@MainActivity).apply {
                text = "Notification Access needed — tap to enable alert sync"
                textSize = 13f
                setTextColor(BridgeTokens.Colors.AMBER_TEXT)
                setTypeface(Typeface.DEFAULT_BOLD)
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            }
            val chevron = ImageView(this@MainActivity).apply {
                setImageResource(R.drawable.ic_ab_chevron)
                setColorFilter(BridgeTokens.Colors.AMBER_TEXT)
                layoutParams = LinearLayout.LayoutParams(dp(18), dp(18))
            }
            addView(warnIcon)
            addView(bannerText)
            addView(chevron)
            setOnClickListener { openNotificationAccessDialog() }
        }
        root.addView(notifBanner)

        // PAIRING CARD
        pairingCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            background = BridgeTokens.surface(
                this@MainActivity,
                fillColor = BridgeTokens.Colors.SURFACE_1,
                radiusDp = 20,
                strokeColor = 0x4400897B.toInt(),
            )
            setPadding(dp(20), dp(18), dp(20), dp(18))
            visibility = View.GONE
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(14)
            }

            val pairTitle = TextView(this@MainActivity).apply {
                text = "Pair with Your Mac"
                textSize = 16f
                setTextColor(BridgeTokens.Colors.TEXT_PRIMARY)
                setTypeface(Typeface.DEFAULT_BOLD)
                gravity = Gravity.CENTER
            }
            val pairSubtitle = TextView(this@MainActivity).apply {
                text = "Enter this code in AndroidBridge on macOS"
                textSize = 12f
                setTextColor(BridgeTokens.Colors.TEXT_SECONDARY)
                gravity = Gravity.CENTER
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    topMargin = dp(4)
                }
            }
            addView(pairTitle)
            addView(pairSubtitle)

            pairingCodeText = TextView(this@MainActivity).apply {
                textSize = 38f
                setTextColor(BridgeTokens.Colors.TEXT_PRIMARY)
                typeface = Typeface.MONOSPACE
                setTypeface(Typeface.MONOSPACE, Typeface.BOLD)
                gravity = Gravity.CENTER
                letterSpacing = 0.28f
                background = BridgeTokens.surface(
                    this@MainActivity,
                    fillColor = BridgeTokens.Colors.SURFACE_2,
                    radiusDp = 14,
                    strokeColor = 0x4400897B.toInt(),
                )
                setPadding(dp(16), dp(14), dp(16), dp(14))
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    topMargin = dp(14)
                    bottomMargin = dp(14)
                }
            }
            addView(pairingCodeText)

            refreshCodeButton = Button(this@MainActivity).apply {
                text = "Refresh Pairing Code"
                isAllCaps = false
                setTextColor(BridgeTokens.Colors.BRAND_TEAL)
                textSize = 14f
                setTypeface(Typeface.DEFAULT_BOLD)
                background = BridgeTokens.rippleSurface(
                    this@MainActivity,
                    fillColor = BridgeTokens.Colors.BRAND_TEAL_TINT,
                    radiusDp = 12,
                    strokeColor = BridgeTokens.Colors.BRAND_TEAL,
                )
                minimumHeight = dp(48)
                setPadding(dp(24), dp(10), dp(24), dp(10))
            }
            addView(refreshCodeButton)
        }
        root.addView(pairingCard)

        // PRIMARY HERO CTA + COMPACT CONTROL DUO (Asymmetric Bento Rhythm)
        sendFilesCard = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            val grad = GradientDrawable(
                GradientDrawable.Orientation.TL_BR,
                intArrayOf(0xFF00897B.toInt(), 0xFF005B4F.toInt()),
            ).apply {
                cornerRadius = dp(18).toFloat()
                setStroke(dp(1), 0x33FFFFFF.toInt())
            }
            val mask = BridgeTokens.surface(this@MainActivity, Color.WHITE, radiusDp = 18, strokeColor = Color.TRANSPARENT, strokeDp = 0)
            background = android.graphics.drawable.RippleDrawable(ColorStateList.valueOf(BridgeTokens.Colors.RIPPLE), grad, mask)
            minimumHeight = dp(68)
            setPadding(dp(16), dp(14), dp(16), dp(14))
            isClickable = true
            isFocusable = true
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(14)
            }

            val badge = makeIconBadge(
                drawableRes = R.drawable.ic_ab_send,
                bgColor = 0x2EFFFFFF.toInt(),
                iconTint = Color.WHITE,
                boxDp = 42,
                iconDp = 22,
                radiusDp = 13,
            )
            val textCol = LinearLayout(this@MainActivity).apply {
                orientation = LinearLayout.VERTICAL
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                    marginStart = dp(14)
                    marginEnd = dp(8)
                }
            }
            val title = TextView(this@MainActivity).apply {
                text = "Send Files to Mac"
                textSize = 15.5f
                setTextColor(Color.WHITE)
                setTypeface(Typeface.DEFAULT_BOLD)
            }
            val sub = TextView(this@MainActivity).apply {
                text = "Photos, videos & folders over encrypted Wi-Fi"
                textSize = 12f
                setTextColor(0xCCFFFFFF.toInt())
            }
            textCol.addView(title)
            textCol.addView(sub)

            val chevron = ImageView(this@MainActivity).apply {
                setImageResource(R.drawable.ic_ab_chevron)
                setColorFilter(Color.WHITE)
                layoutParams = LinearLayout.LayoutParams(dp(20), dp(20))
            }
            addView(badge)
            addView(textCol)
            addView(chevron)
        }
        root.addView(sendFilesCard)

        val actionsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(10)
            }
        }

        restartCard = makeActionCard(
            drawableRes = R.drawable.ic_ab_restart,
            label = "Restart Bridge",
            cardFill = BridgeTokens.Colors.SURFACE_1,
            badgeFill = 0x1AFFFFFF.toInt(),
            strokeColor = BridgeTokens.Colors.HAIRLINE,
        )
        disconnectCard = makeActionCard(
            drawableRes = R.drawable.ic_ab_power,
            label = "Disconnect",
            cardFill = BridgeTokens.Colors.CORAL_CARD,
            badgeFill = 0x2EFF5252.toInt(),
            strokeColor = 0x44FF5252.toInt(),
        ).apply {
            visibility = View.GONE
        }

        actionsRow.addView(restartCard, actionCardParams(marginEndDp = 5))
        actionsRow.addView(disconnectCard, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply { marginStart = dp(5) })
        root.addView(actionsRow)

        // FEATURES HEADER
        val featuresHeader = TextView(this).apply {
            text = "BRIDGE CAPABILITIES"
            textSize = 11f
            setTextColor(BridgeTokens.Colors.TEXT_TERTIARY)
            setTypeface(Typeface.DEFAULT_BOLD)
            letterSpacing = 0.14f
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(22)
                bottomMargin = dp(10)
                marginStart = dp(6)
            }
        }
        root.addView(featuresHeader)

        featureList = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
        }
        root.addView(featureList)

        // SETTINGS & RELIABILITY HEADER
        val settingsHeader = TextView(this).apply {
            text = "PREFERENCES & RELIABILITY"
            textSize = 11f
            setTextColor(BridgeTokens.Colors.TEXT_TERTIARY)
            setTypeface(Typeface.DEFAULT_BOLD)
            letterSpacing = 0.14f
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(20)
                bottomMargin = dp(8)
                marginStart = dp(8)
            }
        }
        root.addView(settingsHeader)

        val settingsGroupCard = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = BridgeTokens.surface(this@MainActivity, BridgeTokens.Colors.SURFACE_1, radiusDp = 18)
        }

        // NOTIFICATION QUICK ACTIONS TOGGLE
        val settingsRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = dp(58)
            setPadding(dp(16), dp(12), dp(16), dp(12))
        }

        val quickIcon = makeIconBadge(
            drawableRes = R.drawable.ic_ab_notifications,
            bgColor = 0x268E24AA.toInt(),
            iconTint = 0xFFCE93D8.toInt(),
        )
        val quickLabelCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(14)
                marginEnd = dp(8)
            }
        }
        val quickLabel = TextView(this).apply {
            text = "Notification quick actions"
            textSize = 15f
            setTextColor(BridgeTokens.Colors.TEXT_PRIMARY)
            setTypeface(Typeface.DEFAULT_BOLD)
        }
        val quickHint = TextView(this).apply {
            text = "Show Reconnect & Send File in shade"
            textSize = 12f
            setTextColor(BridgeTokens.Colors.TEXT_SECONDARY)
        }
        quickLabelCol.addView(quickLabel)
        quickLabelCol.addView(quickHint)

        quickActionsSwitch = Switch(this).apply {
            minimumHeight = dp(48)
            thumbTintList = BridgeTokens.switchThumbTint()
            trackTintList = BridgeTokens.switchTrackTint()
            isChecked = BridgePrefs.showQuickActionsInNotification(this@MainActivity)
        }
        settingsRow.addView(quickIcon)
        settingsRow.addView(quickLabelCol)
        settingsRow.addView(quickActionsSwitch)
        settingsGroupCard.addView(settingsRow)

        val settingsDivider = View(this).apply {
            setBackgroundColor(BridgeTokens.Colors.DIVIDER)
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, dp(1)).apply {
                marginStart = dp(66)
            }
        }
        settingsGroupCard.addView(settingsDivider)

        // BACKGROUND SURVIVAL ROW (F4: explicit row instead of silent launch dialog)
        val batteryCard = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = BridgeTokens.rippleSurface(
                this@MainActivity,
                fillColor = Color.TRANSPARENT,
                radiusDp = 18,
                strokeColor = Color.TRANSPARENT,
                strokeDp = 0,
            )
            setPadding(dp(16), dp(14), dp(16), dp(14))
            isClickable = true
            isFocusable = true
            setOnClickListener { promptBatteryOptimizationSettings() }
        }
        val batteryBadge = makeIconBadge(
            drawableRes = R.drawable.ic_ab_battery,
            bgColor = BridgeTokens.Colors.BRAND_TEAL_TINT,
            iconTint = BridgeTokens.Colors.BRAND_TEAL,
        )
        val batteryCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(14)
                marginEnd = dp(8)
            }
        }
        val batteryTitle = TextView(this).apply {
            text = "Background connection (Battery)"
            textSize = 15f
            setTextColor(BridgeTokens.Colors.TEXT_PRIMARY)
            setTypeface(Typeface.DEFAULT_BOLD)
        }
        val batteryHint = TextView(this).apply {
            text = "Keep Wi-Fi bridge alive · App info → Battery → Unrestricted"
            textSize = 12f
            setTextColor(BridgeTokens.Colors.TEXT_SECONDARY)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(2)
            }
        }
        batteryStatusView = TextView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(6)
            }
        }
        batteryCol.addView(batteryTitle)
        batteryCol.addView(batteryHint)
        batteryCol.addView(batteryStatusView)

        val batteryChevron = ImageView(this).apply {
            setImageResource(R.drawable.ic_ab_chevron)
            setColorFilter(BridgeTokens.Colors.TEXT_TERTIARY)
            layoutParams = LinearLayout.LayoutParams(dp(18), dp(18))
        }
        batteryCard.addView(batteryBadge)
        batteryCard.addView(batteryCol)
        batteryCard.addView(batteryChevron)
        settingsGroupCard.addView(batteryCard)
        root.addView(settingsGroupCard)

        scroll.addView(root)
        return scroll
    }

    private fun actionCardParams(marginEndDp: Int): LinearLayout.LayoutParams =
        LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
            marginEnd = dp(marginEndDp)
        }

    private fun makeActionCard(
        drawableRes: Int,
        label: String,
        cardFill: Int,
        badgeFill: Int,
        strokeColor: Int,
    ): LinearLayout =
        LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = BridgeTokens.rippleSurface(
                this@MainActivity,
                fillColor = cardFill,
                radiusDp = 16,
                strokeColor = strokeColor,
            )
            minimumHeight = dp(56)
            setPadding(dp(12), dp(10), dp(12), dp(10))
            isClickable = true
            isFocusable = true

            val iconBadge = makeIconBadge(
                drawableRes = drawableRes,
                bgColor = badgeFill,
                iconTint = Color.WHITE,
                boxDp = 32,
                iconDp = 18,
                radiusDp = 10,
            )
            val labelView = TextView(this@MainActivity).apply {
                text = label
                textSize = 13.5f
                setTextColor(BridgeTokens.Colors.TEXT_PRIMARY)
                setTypeface(Typeface.DEFAULT_BOLD)
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    marginStart = dp(10)
                }
            }
            addView(iconBadge)
            addView(labelView)
        }

    // ------------------------------------------------------------- actions

    private fun bindActions() {
        sendFilesCard.setOnClickListener { pickFiles() }

        disconnectCard.setOnClickListener {
            BridgeService.instance?.unpair()
            BridgeService.stop(this)
            Toast.makeText(this, R.string.disconnect, Toast.LENGTH_SHORT).show()
            // Wireless Debugging (adb-tls-connect) auto-turns-off on Android 11+ when
            // Wi-Fi disconnects — OS security rule, not something AndroidBridge can override.
            // `adb tcpip 5555` (via initial USB) persists until reboot.
            Toast.makeText(
                this,
                "Wireless Debugging may turn off on disconnect. Re-enable in Developer Options → Wireless Debugging if needed.",
                Toast.LENGTH_LONG
            ).show()
            refreshStatus()
            refreshPairingCard()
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
            statusChip.text = "Connected"
            statusChip.setTextColor(Color.WHITE)
            statusDotView.background = BridgeTokens.pill(this, 0xFF69F0AE.toInt())
            (statusChip.parent as? LinearLayout)?.background = BridgeTokens.pill(
                this,
                BridgeTokens.Colors.BRAND_TEAL,
                0x33FFFFFF.toInt(),
            )
            bridgeStatusLabel.text = "● TLS 1.3 Live"
            bridgeStatusLabel.setTextColor(BridgeTokens.Colors.EMERALD_TEXT)
            bridgeLineView.background = BridgeTokens.pill(this, BridgeTokens.Colors.BRAND_TEAL)
            macBadgeView.background = BridgeTokens.surface(this, BridgeTokens.Colors.BRAND_TEAL_TINT, radiusDp = 12, strokeColor = 0x5500897B.toInt())
            (macBadgeView.getChildAt(0) as? ImageView)?.setColorFilter(BridgeTokens.Colors.BRAND_TEAL)
            disconnectCard.visibility = View.VISIBLE
        } else {
            statusChip.text = "Searching…"
            statusChip.setTextColor(BridgeTokens.Colors.TEXT_PRIMARY)
            statusDotView.background = BridgeTokens.pill(this, BridgeTokens.Colors.TEXT_TERTIARY)
            (statusChip.parent as? LinearLayout)?.background = BridgeTokens.pill(
                this,
                BridgeTokens.Colors.SURFACE_3,
                BridgeTokens.Colors.HAIRLINE,
            )
            bridgeStatusLabel.text = "Looking on Wi-Fi"
            bridgeStatusLabel.setTextColor(BridgeTokens.Colors.TEXT_SECONDARY)
            bridgeLineView.background = BridgeTokens.pill(this, BridgeTokens.Colors.SURFACE_3)
            macBadgeView.background = BridgeTokens.surface(this, BridgeTokens.Colors.SURFACE_3, radiusDp = 12)
            (macBadgeView.getChildAt(0) as? ImageView)?.setColorFilter(BridgeTokens.Colors.TEXT_SECONDARY)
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

    private fun featureDrawable(feature: Feature): Int = when (feature) {
        Feature.SMS -> R.drawable.ic_ab_sms
        Feature.CALLS -> R.drawable.ic_ab_calls
        Feature.NOTIFICATIONS -> R.drawable.ic_ab_notifications
        Feature.CLIPBOARD -> R.drawable.ic_ab_clipboard
        Feature.FILES -> R.drawable.ic_ab_files
        Feature.SCREEN_MIRROR -> R.drawable.ic_ab_mirror
        Feature.WEBCAM -> R.drawable.ic_ab_webcam
    }

    private fun featureColors(feature: Feature): Pair<Int, Int> = when (feature) {
        Feature.SMS -> 0x261E88E5.toInt() to 0xFF64B5F6.toInt()
        Feature.CALLS -> 0x262E9E5B.toInt() to 0xFF66DF97.toInt()
        Feature.NOTIFICATIONS -> 0x268E24AA.toInt() to 0xFFCE93D8.toInt()
        Feature.CLIPBOARD -> 0x2600ACC1.toInt() to 0xFF4DD0E1.toInt()
        Feature.FILES -> 0x2600897B.toInt() to 0xFF4DB6AC.toInt()
        Feature.SCREEN_MIRROR -> 0x263949AB.toInt() to 0xFF9FA8DA.toInt()
        Feature.WEBCAM -> 0x26E68A00.toInt() to 0xFFFFB74D.toInt()
    }

    private fun updateFeatureCardAppearance(feature: Feature, enabled: Boolean) {
        val card = featureCards[feature] ?: return
        val (_, tint) = featureColors(feature)
        if (enabled) {
            val glowBorder = (tint and 0x00FFFFFF) or 0x55000000
            card.background = BridgeTokens.surface(
                this,
                fillColor = 0xFF162026.toInt(),
                radiusDp = 18,
                strokeColor = glowBorder,
            )
        } else {
            card.background = BridgeTokens.surface(
                this,
                fillColor = BridgeTokens.Colors.SURFACE_1,
                radiusDp = 18,
            )
        }
    }

    private fun makeFeatureTile(feature: Feature, fullWidth: Boolean): LinearLayout {
        val (badgeBg, badgeTint) = featureColors(feature)
        val enabled = BridgePrefs.featureEnabled(this, feature)
        val card = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            minimumHeight = dp(if (fullWidth) 88 else 120)
            setPadding(dp(14), dp(14), dp(14), dp(14))
        }

        val topRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val iconView = makeIconBadge(
            drawableRes = featureDrawable(feature),
            bgColor = badgeBg,
            iconTint = badgeTint,
            boxDp = 38,
            iconDp = 20,
            radiusDp = 11,
        )
        val spacer = View(this).apply {
            layoutParams = LinearLayout.LayoutParams(0, 0, 1f)
        }
        val toggle = Switch(this).apply {
            minimumHeight = dp(40)
            thumbTintList = BridgeTokens.switchThumbTint()
            trackTintList = BridgeTokens.switchTrackTint()
            setOnCheckedChangeListener(null)
            isChecked = enabled
        }
        topRow.addView(iconView)
        topRow.addView(spacer)
        topRow.addView(toggle)
        card.addView(topRow)

        val titleView = TextView(this).apply {
            text = feature.label
            textSize = 14.5f
            setTextColor(BridgeTokens.Colors.TEXT_PRIMARY)
            setTypeface(Typeface.DEFAULT_BOLD)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(if (fullWidth) 8 else 12)
            }
        }
        card.addView(titleView)

        val permView = TextView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(6)
            }
        }
        card.addView(permView)

        applyPermissionStatus(feature, permView)
        permView.setOnClickListener {
            if (!hasFeaturePermission(feature)) {
                enableFeature(feature, permView, toggle)
            }
        }
        toggle.setOnCheckedChangeListener { _, isChecked ->
            updateFeatureCardAppearance(feature, isChecked)
            if (isChecked) enableFeature(feature, permView, toggle)
            else disableFeature(feature, permView)
        }

        switches[feature] = toggle
        statusLabels[feature] = permView
        featureCards[feature] = card
        updateFeatureCardAppearance(feature, enabled)
        return card
    }

    private fun buildFeatureRows() {
        featureList.removeAllViews()
        switches.clear()
        statusLabels.clear()
        featureCards.clear()

        val entries = Feature.entries
        var i = 0
        while (i < entries.size) {
            if (i + 1 < entries.size) {
                val left = entries[i]
                val right = entries[i + 1]
                val pairRow = LinearLayout(this).apply {
                    orientation = LinearLayout.HORIZONTAL
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    ).apply {
                        bottomMargin = dp(10)
                    }
                }
                val leftCard = makeFeatureTile(left, fullWidth = false)
                val rightCard = makeFeatureTile(right, fullWidth = false)
                pairRow.addView(leftCard, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f).apply { marginEnd = dp(5) })
                pairRow.addView(rightCard, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1f).apply { marginStart = dp(5) })
                featureList.addView(pairRow)
                i += 2
            } else {
                val solo = entries[i]
                val soloCard = makeFeatureTile(solo, fullWidth = true).apply {
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    )
                }
                featureList.addView(soloCard)
                i += 1
            }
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
            val label = if (feature == Feature.WEBCAM) "Camera granted" else "Granted"
            styleStatusBadge(statusView, ok = true, text = label)
        } else {
            styleStatusBadge(statusView, ok = false, text = "Tap to enable")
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
        if (requestCode == REQUEST_NOTIFICATIONS_PERM) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                BridgeService.instance?.refreshNotification()
            }
            return
        }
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

            val enabled = BridgePrefs.featureEnabled(this, feature)
            toggle.setOnCheckedChangeListener(null)
            toggle.isChecked = enabled
            toggle.setOnCheckedChangeListener { _, isChecked ->
                updateFeatureCardAppearance(feature, isChecked)
                if (isChecked) enableFeature(feature, statusView, toggle)
                else disableFeature(feature, statusView)
            }
            updateFeatureCardAppearance(feature, enabled)
            applyPermissionStatus(feature, statusView)
        }
    }

    private fun refreshBatteryRow() {
        val power = getSystemService(POWER_SERVICE) as? android.os.PowerManager ?: return
        val unrestricted = Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
            power.isIgnoringBatteryOptimizations(packageName)
        if (unrestricted) {
            styleStatusBadge(batteryStatusView, ok = true, text = "Unrestricted")
        } else {
            styleStatusBadge(batteryStatusView, ok = false, text = "Optimized · Tap to fix")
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

    private fun maybeAskForPostNotifications() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) return
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQUEST_NOTIFICATIONS_PERM)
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

    private fun maybeAskForNotificationListener() {
        if (notificationsAccessGranted()) return
        val prefs = getSharedPreferences(PREFS, MODE_PRIVATE)
        if (prefs.getBoolean(KEY_NOTIFICATION_LISTENER_PROMPTED, false)) return
        prefs.edit().putBoolean(KEY_NOTIFICATION_LISTENER_PROMPTED, true).apply()

        AlertDialog.Builder(this)
            .setTitle("Notification Access")
            .setMessage("AndroidBridge needs Notification Access to mirror phone alerts/notifications to your Mac. Grant it in Android Settings.")
            .setPositiveButton(R.string.grant) { _, _ ->
                startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
            }
            .setNegativeButton(R.string.cancel, null)
            .show()
    }

    private fun maybeAskForOemBackgroundSurvival() {
        val manufacturer = android.os.Build.MANUFACTURER.lowercase()
        val brand = android.os.Build.BRAND.lowercase()
        val isOem = manufacturer.contains("realme") ||
            manufacturer.contains("xiaomi") ||
            manufacturer.contains("oppo") ||
            manufacturer.contains("vivo") ||
            brand.contains("coloros") ||
            brand.contains("funtouch") ||
            brand.contains("miui") ||
            brand.contains("hyperos")
        if (!isOem) return
        val prefs = getSharedPreferences(PREFS, MODE_PRIVATE)
        if (prefs.getBoolean(KEY_OEM_BACKGROUND_SURVIVAL_PROMPTED, false)) return
        prefs.edit().putBoolean(KEY_OEM_BACKGROUND_SURVIVAL_PROMPTED, true).apply()

        AlertDialog.Builder(this)
            .setTitle("Keep AndroidBridge Running in Background")
            .setMessage("On $brand devices, Android may kill AndroidBridge's background service to save battery. Please go to Settings → Battery → App Launch / Background Activity and set AndroidBridge to 'Allow background activity' or 'Auto-launch' so alerts, clipboard sync, and calls keep working.")
            .setPositiveButton(R.string.grant) { _, _ ->
                try {
                    startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS))
                } catch (_: Throwable) {
                    startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                }
            }
            .setNegativeButton(R.string.cancel, null)
            .show()
    }
}
