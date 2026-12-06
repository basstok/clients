package com.basstok.app

import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialExpressiveTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.expressiveLightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.platform.LocalContext

// Use the user's Android scheme
// where available, and the released Material Expressive light / Material dark
// schemes otherwise. The native theme owns typography, shapes and motion.
internal fun basstokColorScheme(darkTheme: Boolean): ColorScheme =
    if (darkTheme) darkColorScheme() else expressiveLightColorScheme()

@Composable
internal fun BasstokTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    dynamicColor: Boolean = true,
    content: @Composable () -> Unit,
) {
    val context = LocalContext.current
    val scheme = if (dynamicColor && Build.VERSION.SDK_INT >= 31) {
        if (darkTheme) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
    } else basstokColorScheme(darkTheme)
    MaterialExpressiveTheme(colorScheme = scheme, content = content)
}
