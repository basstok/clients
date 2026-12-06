package com.basstok.app

import android.app.Application
import android.app.LocaleManager
import android.content.res.Resources
import android.os.Build
import java.util.Locale

open class BasstokApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        AppLocalization.bind(this)
    }
}


internal object AppLocalization {
    @Volatile private var application: Application? = null

    fun bind(app: Application) {
        application = app
    }

    val language: String
        get() = application?.resources?.configuration?.locales?.get(0)?.language
            ?.takeIf(String::isNotBlank) ?: Locale.getDefault().language

    val presentationLocale: Locale
        get() {
            val regional = application?.let { app ->
                val systemLocales = if (Build.VERSION.SDK_INT >= 33)
                    app.getSystemService(LocaleManager::class.java)?.systemLocales else null
                (systemLocales ?: Resources.getSystem().configuration.locales)[0]
            } ?: Locale.getDefault()
            return presentationLocale(language, regional)
        }

    internal fun presentationLocale(language: String, regional: Locale): Locale {
        if (language.isEmpty() || regional.language == language) return regional
        return Locale.Builder().setLocale(regional).setLanguage(language).setScript("").build()
    }
}
