package com.minifile.explorer.bridge

import android.content.Context
import android.os.Build
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import java.util.Locale
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt

/**
 * Pure-Kotlin (zero Jetpack Compose) representation of all 30 tokens in `DynamicPaletteTokensDto`
 * (`packages/platform/src/contracts.ts`, including P2 tokens `outline`, `outlineVariant`,
 * `errorContainer`, `onErrorContainer`).
 */
data class DynamicPaletteTokens(
    val bg: String,
    val surface: String,
    val surfaceDim: String,
    val surfaceBright: String,
    val surfaceLowest: String,
    val surfaceLow: String,
    val surfaceContainer: String,
    val surfaceHigh: String,
    val surfaceHighest: String,
    val surfaceVariant: String,
    val onSurface: String,
    val onSurfaceVariant: String,
    val outline: String,
    val outlineVariant: String,
    val primary: String,
    val onPrimary: String,
    val primaryContainer: String,
    val onPrimaryContainer: String,
    val secondary: String,
    val onSecondary: String,
    val secondaryContainer: String,
    val onSecondaryContainer: String,
    val tertiary: String,
    val onTertiary: String,
    val tertiaryContainer: String,
    val onTertiaryContainer: String,
    val error: String,
    val onError: String,
    val errorContainer: String,
    val onErrorContainer: String,
)

data class DynamicPaletteResponse(
    val supported: Boolean,
    val dark: DynamicPaletteTokens? = null,
    val light: DynamicPaletteTokens? = null,
)

/**
 * Resolves Android 12+ Material You dynamic palettes directly from `android.R.color.system_*`
 * resources without any Jetpack Compose dependency:
 * - API 34+: direct `system_*_dark` / `system_*_light` system tokens
 * - API 31–33: `system_accent{1,2,3}_*` & `system_neutral{1,2}_*` tonal palette lookups +
 *   perceptual CIE L* luminance tonal adjustment (`setLuminance`) matching Material 3
 * - Always applies [elevateDynamicDarkSurfaces] on dark palettes (preserving Charcoal lift)
 * - API < 31: returns `{ supported: false }` so Web UI falls back to Charcoal Dark / Light
 */
object DynamicPaletteResolver {

    // Google Material Charcoal Dark surface hierarchy (Tone 12-13 base #1E1F24 + progressive containers)
    val CharcoalDarkTokens = DynamicPaletteTokens(
        bg = "#1E1F24",
        surface = "#1E1F24",
        surfaceDim = "#16181D",
        surfaceBright = "#383B43",
        surfaceLowest = "#181A1F",
        surfaceLow = "#26282F",
        surfaceContainer = "#2B2E36",
        surfaceHigh = "#32353E",
        surfaceHighest = "#3B3E48",
        surfaceVariant = "#44464F",
        onSurface = "#E3E2E9",
        onSurfaceVariant = "#C5C6D0",
        outline = "#8E9099",
        outlineVariant = "#44464F",
        primary = "#B0C6FF",
        onPrimary = "#002D6F",
        primaryContainer = "#0A43A5",
        onPrimaryContainer = "#D9E2FF",
        secondary = "#C0C6DC",
        onSecondary = "#2A3042",
        secondaryContainer = "#404659",
        onSecondaryContainer = "#DCE2F9",
        tertiary = "#E0BBDD",
        onTertiary = "#412742",
        tertiaryContainer = "#593D59",
        onTertiaryContainer = "#FDD7FA",
        error = "#FFB4AB",
        onError = "#690005",
        errorContainer = "#93000A",
        onErrorContainer = "#FFDAD6",
    )

    val DefaultLightTokens = DynamicPaletteTokens(
        bg = "#FAF9FD",
        surface = "#FAF9FD",
        surfaceDim = "#DAD9DE",
        surfaceBright = "#FAF9FD",
        surfaceLowest = "#FFFFFF",
        surfaceLow = "#F4F3F7",
        surfaceContainer = "#EEEEF3",
        surfaceHigh = "#E8E7EC",
        surfaceHighest = "#E2E2E7",
        surfaceVariant = "#E1E2EC",
        onSurface = "#1A1B20",
        onSurfaceVariant = "#44464F",
        outline = "#757780",
        outlineVariant = "#C5C6D0",
        primary = "#2B5BBF",
        onPrimary = "#FFFFFF",
        primaryContainer = "#D9E2FF",
        onPrimaryContainer = "#001945",
        secondary = "#575E71",
        onSecondary = "#FFFFFF",
        secondaryContainer = "#DCE2F9",
        onSecondaryContainer = "#141B2C",
        tertiary = "#725572",
        onTertiary = "#FFFFFF",
        tertiaryContainer = "#FDD7FA",
        onTertiaryContainer = "#2A122C",
        error = "#BA1A1A",
        onError = "#FFFFFF",
        errorContainer = "#FFDAD6",
        onErrorContainer = "#410002",
    )

    /**
     * Lifts Material You dynamic dark surfaces one step up the tonal hierarchy so OLED-black
     * surfaces become elevated Charcoal-like tones matching MiniFile's v1.2.3 dark aesthetic.
     */
    fun elevateDynamicDarkSurfaces(rawDark: DynamicPaletteTokens): DynamicPaletteTokens =
        rawDark.copy(
            bg = rawDark.surfaceContainer,
            surface = rawDark.surfaceContainer,
            surfaceLowest = rawDark.surface,
            surfaceLow = rawDark.surfaceContainerHighSafe(),
            surfaceContainer = rawDark.surfaceHighest,
            surfaceHigh = rawDark.surfaceBright,
        )

    private fun DynamicPaletteTokens.surfaceContainerHighSafe(): String = surfaceHigh

    fun isSupported(): Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S

    fun resolve(context: Context): DynamicPaletteResponse {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            return DynamicPaletteResponse(supported = false)
        }
        return runCatching {
            val (rawDark, light) = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                resolveApi34(context)
            } else {
                resolveApi31To33(context)
            }
            DynamicPaletteResponse(
                supported = true,
                dark = elevateDynamicDarkSurfaces(rawDark),
                light = light,
            )
        }.getOrElse {
            DynamicPaletteResponse(supported = false)
        }
    }

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private fun resolveApi34(context: Context): Pair<DynamicPaletteTokens, DynamicPaletteTokens> {
        fun hex(resId: Int): String = argbToHex(ContextCompat.getColor(context, resId))

        val dark = DynamicPaletteTokens(
            bg = hex(android.R.color.system_background_dark),
            surface = hex(android.R.color.system_surface_dark),
            surfaceDim = hex(android.R.color.system_surface_dim_dark),
            surfaceBright = hex(android.R.color.system_surface_bright_dark),
            surfaceLowest = hex(android.R.color.system_surface_container_lowest_dark),
            surfaceLow = hex(android.R.color.system_surface_container_low_dark),
            surfaceContainer = hex(android.R.color.system_surface_container_dark),
            surfaceHigh = hex(android.R.color.system_surface_container_high_dark),
            surfaceHighest = hex(android.R.color.system_surface_container_highest_dark),
            surfaceVariant = hex(android.R.color.system_surface_variant_dark),
            onSurface = hex(android.R.color.system_on_surface_dark),
            onSurfaceVariant = hex(android.R.color.system_on_surface_variant_dark),
            outline = hex(android.R.color.system_outline_dark),
            outlineVariant = hex(android.R.color.system_outline_variant_dark),
            primary = hex(android.R.color.system_primary_dark),
            onPrimary = hex(android.R.color.system_on_primary_dark),
            primaryContainer = hex(android.R.color.system_primary_container_dark),
            onPrimaryContainer = hex(android.R.color.system_on_primary_container_dark),
            secondary = hex(android.R.color.system_secondary_dark),
            onSecondary = hex(android.R.color.system_on_secondary_dark),
            secondaryContainer = hex(android.R.color.system_secondary_container_dark),
            onSecondaryContainer = hex(android.R.color.system_on_secondary_container_dark),
            tertiary = hex(android.R.color.system_tertiary_dark),
            onTertiary = hex(android.R.color.system_on_tertiary_dark),
            tertiaryContainer = hex(android.R.color.system_tertiary_container_dark),
            onTertiaryContainer = hex(android.R.color.system_on_tertiary_container_dark),
            error = hex(android.R.color.system_error_dark),
            onError = hex(android.R.color.system_on_error_dark),
            errorContainer = hex(android.R.color.system_error_container_dark),
            onErrorContainer = hex(android.R.color.system_on_error_container_dark),
        )

        val light = DynamicPaletteTokens(
            bg = hex(android.R.color.system_background_light),
            surface = hex(android.R.color.system_surface_light),
            surfaceDim = hex(android.R.color.system_surface_dim_light),
            surfaceBright = hex(android.R.color.system_surface_bright_light),
            surfaceLowest = hex(android.R.color.system_surface_container_lowest_light),
            surfaceLow = hex(android.R.color.system_surface_container_low_light),
            surfaceContainer = hex(android.R.color.system_surface_container_light),
            surfaceHigh = hex(android.R.color.system_surface_container_high_light),
            surfaceHighest = hex(android.R.color.system_surface_container_highest_light),
            surfaceVariant = hex(android.R.color.system_surface_variant_light),
            onSurface = hex(android.R.color.system_on_surface_light),
            onSurfaceVariant = hex(android.R.color.system_on_surface_variant_light),
            outline = hex(android.R.color.system_outline_light),
            outlineVariant = hex(android.R.color.system_outline_variant_light),
            primary = hex(android.R.color.system_primary_light),
            onPrimary = hex(android.R.color.system_on_primary_light),
            primaryContainer = hex(android.R.color.system_primary_container_light),
            onPrimaryContainer = hex(android.R.color.system_on_primary_container_light),
            secondary = hex(android.R.color.system_secondary_light),
            onSecondary = hex(android.R.color.system_on_secondary_light),
            secondaryContainer = hex(android.R.color.system_secondary_container_light),
            onSecondaryContainer = hex(android.R.color.system_on_secondary_container_light),
            tertiary = hex(android.R.color.system_tertiary_light),
            onTertiary = hex(android.R.color.system_on_tertiary_light),
            tertiaryContainer = hex(android.R.color.system_tertiary_container_light),
            onTertiaryContainer = hex(android.R.color.system_on_tertiary_container_light),
            error = hex(android.R.color.system_error_light),
            onError = hex(android.R.color.system_on_error_light),
            errorContainer = hex(android.R.color.system_error_container_light),
            onErrorContainer = hex(android.R.color.system_on_error_container_light),
        )

        return dark to light
    }

    @RequiresApi(Build.VERSION_CODES.S)
    private fun resolveApi31To33(context: Context): Pair<DynamicPaletteTokens, DynamicPaletteTokens> {
        fun color(resId: Int): Int = ContextCompat.getColor(context, resId)
        fun hex(resId: Int): String = argbToHex(color(resId))

        // Neutral1 seed for Material3 tonal luminance adjustments (tone 4, 6, 12, 17, 22, 24, 87, 92, 94, 96, 98)
        val neutralSeed = color(android.R.color.system_neutral1_500)
        fun neutralTone(tone: Float): String = argbToHex(setLuminance(neutralSeed, tone))

        val dark = DynamicPaletteTokens(
            bg = neutralTone(6f),
            surface = neutralTone(6f),
            surfaceDim = neutralTone(6f),
            surfaceBright = neutralTone(24f),
            surfaceLowest = neutralTone(4f),
            surfaceLow = hex(android.R.color.system_neutral1_900),
            surfaceContainer = neutralTone(12f),
            surfaceHigh = neutralTone(17f),
            surfaceHighest = neutralTone(22f),
            surfaceVariant = hex(android.R.color.system_neutral2_700),
            onSurface = hex(android.R.color.system_neutral1_100),
            onSurfaceVariant = hex(android.R.color.system_neutral2_200),
            outline = hex(android.R.color.system_neutral2_400),
            outlineVariant = hex(android.R.color.system_neutral2_700),
            primary = hex(android.R.color.system_accent1_200),
            onPrimary = hex(android.R.color.system_accent1_800),
            primaryContainer = hex(android.R.color.system_accent1_700),
            onPrimaryContainer = hex(android.R.color.system_accent1_100),
            secondary = hex(android.R.color.system_accent2_200),
            onSecondary = hex(android.R.color.system_accent2_800),
            secondaryContainer = hex(android.R.color.system_accent2_700),
            onSecondaryContainer = hex(android.R.color.system_accent2_100),
            tertiary = hex(android.R.color.system_accent3_200),
            onTertiary = hex(android.R.color.system_accent3_800),
            tertiaryContainer = hex(android.R.color.system_accent3_700),
            onTertiaryContainer = hex(android.R.color.system_accent3_100),
            error = CharcoalDarkTokens.error,
            onError = CharcoalDarkTokens.onError,
            errorContainer = CharcoalDarkTokens.errorContainer,
            onErrorContainer = CharcoalDarkTokens.onErrorContainer,
        )

        val light = DynamicPaletteTokens(
            bg = neutralTone(98f),
            surface = neutralTone(98f),
            surfaceDim = neutralTone(87f),
            surfaceBright = neutralTone(98f),
            surfaceLowest = hex(android.R.color.system_neutral1_0),
            surfaceLow = neutralTone(96f),
            surfaceContainer = neutralTone(94f),
            surfaceHigh = neutralTone(92f),
            surfaceHighest = hex(android.R.color.system_neutral1_100),
            surfaceVariant = hex(android.R.color.system_neutral2_100),
            onSurface = hex(android.R.color.system_neutral1_900),
            onSurfaceVariant = hex(android.R.color.system_neutral2_700),
            outline = hex(android.R.color.system_neutral2_500),
            outlineVariant = hex(android.R.color.system_neutral2_200),
            primary = hex(android.R.color.system_accent1_600),
            onPrimary = hex(android.R.color.system_accent1_0),
            primaryContainer = hex(android.R.color.system_accent1_100),
            onPrimaryContainer = hex(android.R.color.system_accent1_900),
            secondary = hex(android.R.color.system_accent2_600),
            onSecondary = hex(android.R.color.system_accent2_0),
            secondaryContainer = hex(android.R.color.system_accent2_100),
            onSecondaryContainer = hex(android.R.color.system_accent2_900),
            tertiary = hex(android.R.color.system_accent3_600),
            onTertiary = hex(android.R.color.system_accent3_0),
            tertiaryContainer = hex(android.R.color.system_accent3_100),
            onTertiaryContainer = hex(android.R.color.system_accent3_900),
            error = DefaultLightTokens.error,
            onError = DefaultLightTokens.onError,
            errorContainer = DefaultLightTokens.errorContainer,
            onErrorContainer = DefaultLightTokens.onErrorContainer,
        )

        return dark to light
    }

    /**
     * Pure-JVM tonal luminance adjustment matching Material 3's API 31-33 `ColorResourceHelper`
     * (`setLuminance`): shifts [argb] to target CIE L* tone `0..100` while preserving hue & chroma.
     */
    fun setLuminance(argb: Int, targetTone: Float): Int {
        val t = targetTone.coerceIn(0f, 100f)
        if (t <= 0.01f) return 0xFF000000.toInt()
        if (t >= 99.99f) return 0xFFFFFFFF.toInt()

        val r = ((argb ushr 16) and 0xFF) / 255.0
        val g = ((argb ushr 8) and 0xFF) / 255.0
        val b = (argb and 0xFF) / 255.0

        val maxC = max(r, max(g, b))
        val minC = min(r, min(g, b))
        val delta = maxC - minC

        val hue = when {
            delta < 1e-6 -> 0.0
            maxC == r -> 60.0 * (((g - b) / delta) % 6.0)
            maxC == g -> 60.0 * (((b - r) / delta) + 2.0)
            else -> 60.0 * (((r - g) / delta) + 4.0)
        }.let { if (it < 0.0) it + 360.0 else it }

        val lOrig = (maxC + minC) / 2.0
        val sat = if (delta < 1e-6) 0.0 else delta / (1.0 - abs(2.0 * lOrig - 1.0))

        // Target relative luminance from CIE L* tone: Y = ((L* + 16)/116)^3 (or L*/903.3 below 8)
        val targetY = if (t <= 8f) {
            t / 903.2962962962963
        } else {
            ((t + 16.0) / 116.0).pow(3.0)
        }

        // Binary search HSL lightness to match target CIE Y while preserving hue & saturation
        var lo = 0.0
        var hi = 1.0
        var bestRgb = hslToRgb(hue, sat, targetY.pow(1.0 / 2.2))
        repeat(16) {
            val mid = (lo + hi) * 0.5
            val rgb = hslToRgb(hue, sat, mid)
            val y = linearLuminance(rgb[0], rgb[1], rgb[2])
            bestRgb = rgb
            if (y < targetY) lo = mid else hi = mid
        }
        val ri = (bestRgb[0] * 255.0).roundToInt().coerceIn(0, 255)
        val gi = (bestRgb[1] * 255.0).roundToInt().coerceIn(0, 255)
        val bi = (bestRgb[2] * 255.0).roundToInt().coerceIn(0, 255)
        return (0xFF shl 24) or (ri shl 16) or (gi shl 8) or bi
    }

    fun relativeLuminance(hexColor: String): Double {
        val clean = hexColor.removePrefix("#")
        require(clean.length == 6) { "Expected 6-digit hex color, got $hexColor" }
        val r = clean.substring(0, 2).toInt(16) / 255.0
        val g = clean.substring(2, 4).toInt(16) / 255.0
        val b = clean.substring(4, 6).toInt(16) / 255.0
        return linearLuminance(r, g, b)
    }

    fun argbToHex(argb: Int): String =
        String.format(Locale.US, "#%06X", argb and 0xFFFFFF)

    private fun linearLuminance(r: Double, g: Double, b: Double): Double {
        fun ch(c: Double): Double = if (c <= 0.03928) c / 12.92 else ((c + 0.055) / 1.055).pow(2.4)
        return 0.2126 * ch(r) + 0.7152 * ch(g) + 0.0722 * ch(b)
    }

    private fun hslToRgb(h: Double, s: Double, l: Double): DoubleArray {
        val c = (1.0 - abs(2.0 * l - 1.0)) * s
        val x = c * (1.0 - abs(((h / 60.0) % 2.0) - 1.0))
        val m = l - c / 2.0
        val (r1, g1, b1) = when {
            h < 60.0 -> Triple(c, x, 0.0)
            h < 120.0 -> Triple(x, c, 0.0)
            h < 180.0 -> Triple(0.0, c, x)
            h < 240.0 -> Triple(0.0, x, c)
            h < 300.0 -> Triple(x, 0.0, c)
            else -> Triple(c, 0.0, x)
        }
        return doubleArrayOf(
            (r1 + m).coerceIn(0.0, 1.0),
            (g1 + m).coerceIn(0.0, 1.0),
            (b1 + m).coerceIn(0.0, 1.0),
        )
    }
}
