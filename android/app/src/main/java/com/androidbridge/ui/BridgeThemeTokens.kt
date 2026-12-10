package com.androidbridge.ui

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable

/**
 * Shared design tokens aligning AndroidBridge on Android with the macOS companion palette:
 * deep obsidian-slate dark surfaces, crisp 1dp hairline boundaries, desaturated semantic status
 * pills, and 4dp/8dp spacing rhythm.
 */
object BridgeTokens {
    object Colors {
        // Layered dark surfaces (dark-mode elevation without heavy shadows)
        const val CANVAS = 0xFF0D1114.toInt()
        const val SURFACE_1 = 0xFF151B20.toInt()
        const val SURFACE_2 = 0xFF1D252C.toInt()
        const val SURFACE_3 = 0xFF253039.toInt()

        // Borders & Dividers
        const val HAIRLINE = 0x1AFFFFFF.toInt()       // 10% white
        const val DIVIDER = 0x14FFFFFF.toInt()        // 8% white
        const val RIPPLE = 0x26FFFFFF.toInt()         // 15% white

        // Brand & Feature Accents (matching macOS ABDesignTokens)
        const val BRAND_TEAL = 0xFF00897B.toInt()
        const val BRAND_TEAL_DEEP = 0xFF00695C.toInt()
        const val BRAND_TEAL_TINT = 0x2600897B.toInt()
        const val COBALT = 0xFF1E88E5.toInt()
        const val PLUM = 0xFF8E24AA.toInt()
        const val CYAN = 0xFF00ACC1.toInt()
        const val INDIGO = 0xFF3949AB.toInt()
        const val EMERALD = 0xFF2E9E5B.toInt()
        const val EMERALD_SOFT = 0x242E9E5B.toInt()
        const val EMERALD_TEXT = 0xFF66DF97.toInt()
        const val AMBER = 0xFFE68A00.toInt()
        const val AMBER_SOFT = 0x24FF9800.toInt()
        const val AMBER_TEXT = 0xFFFFB74D.toInt()
        const val CORAL = 0xFFC62828.toInt()
        const val CORAL_CARD = 0xFF3A181A.toInt()
        const val WARNING_BANNER = 0xFF2A1D12.toInt()

        // Text hierarchy
        const val TEXT_PRIMARY = 0xFFF2F5F7.toInt()
        const val TEXT_SECONDARY = 0xFF9AA7B2.toInt()
        const val TEXT_TERTIARY = 0xFF6E7C87.toInt()
    }

    fun dp(ctx: Context, value: Int): Int =
        (value * ctx.resources.displayMetrics.density).toInt()

    fun surface(
        ctx: Context,
        fillColor: Int = Colors.SURFACE_1,
        radiusDp: Int = 16,
        strokeColor: Int = Colors.HAIRLINE,
        strokeDp: Int = 1,
    ): GradientDrawable = GradientDrawable().apply {
        setColor(fillColor)
        cornerRadius = dp(ctx, radiusDp).toFloat()
        if (strokeColor != Color.TRANSPARENT && strokeDp > 0) {
            setStroke(dp(ctx, strokeDp), strokeColor)
        }
    }

    fun rippleSurface(
        ctx: Context,
        fillColor: Int = Colors.SURFACE_1,
        radiusDp: Int = 16,
        strokeColor: Int = Colors.HAIRLINE,
        strokeDp: Int = 1,
        rippleColor: Int = Colors.RIPPLE,
    ): Drawable {
        val content = surface(ctx, fillColor, radiusDp, strokeColor, strokeDp)
        val mask = surface(ctx, Color.WHITE, radiusDp, Color.TRANSPARENT, 0)
        return RippleDrawable(ColorStateList.valueOf(rippleColor), content, mask)
    }

    fun pill(
        ctx: Context,
        fillColor: Int,
        strokeColor: Int = Color.TRANSPARENT,
    ): GradientDrawable = GradientDrawable().apply {
        setColor(fillColor)
        cornerRadius = dp(ctx, 999).toFloat()
        if (strokeColor != Color.TRANSPARENT) {
            setStroke(dp(ctx, 1), strokeColor)
        }
    }

    fun switchThumbTint(): ColorStateList = ColorStateList(
        arrayOf(
            intArrayOf(android.R.attr.state_checked),
            intArrayOf(),
        ),
        intArrayOf(
            Colors.BRAND_TEAL,
            0xFFB0BAC2.toInt(),
        ),
    )

    fun switchTrackTint(): ColorStateList = ColorStateList(
        arrayOf(
            intArrayOf(android.R.attr.state_checked),
            intArrayOf(),
        ),
        intArrayOf(
            0x6600897B.toInt(),
            0x33FFFFFF.toInt(),
        ),
    )
}
