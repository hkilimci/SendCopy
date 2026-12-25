package com.sendcopy.app

import android.app.Activity
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import androidx.core.view.WindowCompat
import com.sendcopy.session.Appearance

/*
 * Three greys and one blue. Blue means "you can act here", so nothing else is blue.
 * `primary` is for text and icons, and `primaryContainer` for filled buttons.
 */
private val Light = lightColorScheme(
    primary = Color(0xFF0066CC), onPrimary = Color.White, primaryContainer = Color(0xFF0066CC), onPrimaryContainer = Color.White,
    tertiary = Color(0xFF30A14E), error = Color(0xFFC9252D),
    background = Color(0xFFF2F2F7), onBackground = Color(0xFF1D1D1F), surface = Color(0xFFF2F2F7), onSurface = Color(0xFF1D1D1F),
    onSurfaceVariant = Color(0xFF66666B), outline = Color(0xFFB4B4BA), outlineVariant = Color(0xFFDEDEE3),
    surfaceContainerLowest = Color.White, surfaceContainerLow = Color.White, surfaceContainer = Color.White, surfaceContainerHigh = Color(0xFFE6E6EB),
    surfaceContainerHighest = Color(0xFFE6E6EB), inverseSurface = Color(0xFF1D1D1F), inverseOnSurface = Color.White,
)

private val Dark = darkColorScheme(
    primary = Color(0xFF4DA3FF), onPrimary = Color.Black, primaryContainer = Color(0xFF0A6FE0), onPrimaryContainer = Color.White,
    tertiary = Color(0xFF32D05A), error = Color(0xFFFF6961),
    background = Color.Black, onBackground = Color(0xFFF5F5F7), surface = Color.Black, onSurface = Color(0xFFF5F5F7),
    onSurfaceVariant = Color(0xFF9A9AA1), outline = Color(0xFF5A5A5F), outlineVariant = Color(0xFF333336),
    surfaceContainerLowest = Color(0xFF1C1C1E), surfaceContainerLow = Color(0xFF1C1C1E), surfaceContainer = Color(0xFF1C1C1E), surfaceContainerHigh = Color(0xFF2C2C2E),
    surfaceContainerHighest = Color(0xFF2C2C2E), inverseSurface = Color(0xFFF5F5F7), inverseOnSurface = Color(0xFF1D1D1F),
)

private fun style(size: Int, line: Int, weight: FontWeight, spacing: Double) =
    TextStyle(fontSize = size.sp, lineHeight = line.sp, fontWeight = weight, letterSpacing = spacing.em)

/** Few sizes with clear steps. Large text is set tighter. */
private val Type = Typography(
    displaySmall = style(44, 52, FontWeight.Light, 0.02),
    headlineLarge = style(34, 41, FontWeight.Bold, -0.02),
    headlineSmall = style(24, 31, FontWeight.SemiBold, -0.015),
    titleLarge = style(20, 26, FontWeight.SemiBold, -0.012),
    titleMedium = style(17, 23, FontWeight.SemiBold, -0.008),
    bodyLarge = style(17, 23, FontWeight.Normal, -0.008),
    bodyMedium = style(14, 19, FontWeight.Normal, 0.0),
    bodySmall = style(13, 18, FontWeight.Normal, 0.0),
    labelLarge = style(17, 23, FontWeight.SemiBold, -0.008),
    labelMedium = style(11, 14, FontWeight.Medium, 0.0),
    labelSmall = style(11, 14, FontWeight.SemiBold, 0.0),
)

private val Corners = Shapes(small = RoundedCornerShape(10.dp), medium = RoundedCornerShape(14.dp), large = RoundedCornerShape(20.dp), extraLarge = RoundedCornerShape(28.dp))

@Composable
fun SendCopyTheme(appearance: Appearance = Appearance.System, content: @Composable () -> Unit) {
    val isDark = when (appearance) {
        Appearance.System -> isSystemInDarkTheme()
        Appearance.Light -> false
        Appearance.Dark -> true
    }
    val view = LocalView.current
    val window = (view.context as? Activity)?.window
    // The bars of Android are transparent, so their icons must fit to our colors.
    if (window != null) SideEffect {
        WindowCompat.getInsetsController(window, view).apply {
            isAppearanceLightStatusBars = !isDark
            isAppearanceLightNavigationBars = !isDark
        }
    }
    MaterialTheme(if (isDark) Dark else Light, Corners, Type, content)
}
