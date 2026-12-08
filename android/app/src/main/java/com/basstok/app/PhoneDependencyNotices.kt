package com.basstok.app

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
internal fun PhoneDependencyNotices(close: () -> Unit) {
    val context = LocalContext.current
    val text by produceState("") {
        value = withContext(Dispatchers.IO) {
            listOf("phone-notices/NOTICE", "phone-notices/baresip-LICENSE", "phone-notices/re-LICENSE",
                "phone-notices/openssl-LICENSE", "phone-notices/material-symbols-LICENSE",
                "omemo-notices/Picomemo-LICENSE", "omemo-notices/HACL-LICENSE",
                "omemo-notices/OnGres-LICENSE", "omemo-notices/Conscrypt-NOTICE",
                "omemo-notices/Conscrypt-LICENSE", "omemo-notices/Conscrypt-Netty-LICENSE",
                "omemo-notices/Conscrypt-Harmony-LICENSE", "omemo-notices/BoringSSL-LICENSE").joinToString("\n\n") { name ->
                context.assets.open("$name.txt").bufferedReader().use { it.readText() }
            }
        }
    }
    AlertDialog(onDismissRequest = close, confirmButton = {
        TextButton(onClick = close) { Text(localized("Done")) }
    }, title = { Text(localized("Open-source notices")) }, text = {
        Column(Modifier.verticalScroll(rememberScrollState())) { Text(text) }
    })
}
