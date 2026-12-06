package com.basstok.app

import android.graphics.Bitmap
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.basstok.app.api.AssetPlayback
import com.basstok.app.api.BasstokApi
import com.basstok.app.api.BasstokEndpoint
import com.basstok.app.model.Asset
import com.basstok.app.model.NewsLinkKind
import com.basstok.app.model.NewsMediaLink
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.net.HttpURLConnection
import java.net.URI

// Presentation links never confer Asset authority. Only the exact reader origin
// may resolve a relative destination; an absolute external target must be HTTPS.
internal fun newsWebDestination(origin: String, url: String): String? = runCatching {
    val base = URI(origin.trimEnd('/') + "/")
    val input = URI(url)
    require(!input.isOpaque && input.rawUserInfo == null && input.rawAuthority?.contains('@') != true)
    require(input.isAbsolute || !input.rawPath.isNullOrEmpty())
    val result = base.resolve(input).normalize()
    require(result.host != null && result.rawUserInfo == null && (result.port == -1 || result.port in 1..65535))
    val sameOrigin = result.scheme == base.scheme && result.rawAuthority == base.rawAuthority
    require(result.scheme == "https" || sameOrigin && base.scheme == "http")
    if (!input.isAbsolute) require(sameOrigin)
    result.toASCIIString()
}.getOrNull()

internal fun resolvedNewsLinks(origin: String, links: List<NewsMediaLink>,
    ownedAssetUrls: Set<String> = emptySet()): List<NewsMediaLink> =
    links.mapNotNull { link ->
        val resolved = newsWebDestination(origin, link.url) ?: return@mapNotNull null
        link.copy(url = resolved).takeUnless { resolved.substringBefore('#').substringBefore('?') in ownedAssetUrls }
    }.distinctBy { it.url.substringBefore('#') }

@Composable
internal fun NewsInlineMedia(client: BasstokApi, links: List<NewsMediaLink>, assetIds: List<String> = emptyList()) {
    val rows = remember(client, links, assetIds) {
        resolvedNewsLinks(client.baseUrl, links, assetIds.map { BasstokEndpoint.url(client.baseUrl, "/api/v1/assets/${BasstokEndpoint.pathSegment(it)}") }.toSet())
    }
    // Exactly one active inline item per reader, never persisted across authority/navigation.
    var selected by remember(client, rows) { mutableStateOf<String?>(null) }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        rows.forEach { link ->
            key(link.url) {
                val active = selected == link.url
                val uri = LocalUriHandler.current
                val title = link.label.ifBlank { link.url }
                Text(title, style = MaterialTheme.typography.bodyMedium)
                Row {
                    TextButton({ selected = if (active) null else link.url },
                        modifier = Modifier.weight(1f).testTag("news-media-${link.kind.name}")) {
                        Text(newsText(if (active) R.string.news_media_close else when (link.kind) {
                            NewsLinkKind.pdf -> R.string.news_media_pdf
                            NewsLinkKind.video -> R.string.news_media_video
                            NewsLinkKind.audio -> R.string.news_media_audio
                        }))
                    }
                    TextButton({ runCatching { uri.openUri(link.url) } }, Modifier.weight(1f)) { Text(newsText(R.string.news_media_open_link)) }
                }
                if (active) when (link.kind) {
                    NewsLinkKind.pdf -> ScopedPdfPreview(link.url) { downloadNewsPdf(link.url) }
                    else -> {
                        // No Basstok session, headers or cookies supplied to external playback.
                        val mediaType = if (link.kind == NewsLinkKind.video) "video/mp4" else "audio/mpeg"
                        NewsMediaPlayer(Asset(link.url, title, mediaType, 0, ""),
                            AssetPlayback(link.url, emptyMap(), null), pauseOnStop = true, showName = false)
                    }
                }
            }
        }
    }
}

@Composable
internal fun NewsOwnedPdf(client: BasstokApi, asset: Asset) {
    var open by remember(client, asset) { mutableStateOf(false) }
    Text(asset.name, style = MaterialTheme.typography.bodyMedium)
    TextButton({ open = !open }, modifier = Modifier.testTag("news-owned-pdf")) {
        Text(newsText(if (open) R.string.news_media_close else R.string.news_media_pdf))
    }
    if (open) key(client, asset) { ScopedPdfPreview(asset.id) { client.newsPdf(asset.id) } }
}

private suspend fun downloadNewsPdf(url: String): ByteArray = withContext(Dispatchers.IO) {
    val connection = URI(url).toURL().openConnection() as HttpURLConnection
    connection.instanceFollowRedirects = false
    connection.connectTimeout = 8_000
    connection.readTimeout = 8_000
    val cancellation = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.currentCoroutineContext()).launch(
        start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED
    ) {
        try { kotlinx.coroutines.awaitCancellation() } finally { connection.disconnect() }
    }
    try {
        require(connection.responseCode == 200)
        val maximum = 16 * 1024 * 1024
        require(connection.contentLengthLong <= maximum)
        connection.inputStream.use { input ->
            val output = java.io.ByteArrayOutputStream()
            val buffer = ByteArray(32 * 1024)
            while (true) {
                ensureActive()
                val size = input.read(buffer)
                if (size < 0) break
                require(output.size() <= maximum - size)
                output.write(buffer, 0, size)
            }
            output.toByteArray()
        }
    } finally { cancellation.cancel(); connection.disconnect() }
}

private data class PdfPage(val bitmap: Bitmap, val count: Int)

// Cache is a private, per-preview scratch file; never shared across readers or exported.
@Composable
internal fun ScopedPdfPreview(identity: String, download: suspend () -> ByteArray) {
    val context = LocalContext.current
    var bytes by remember(identity) { mutableStateOf<ByteArray?>(null) }
    var page by remember(identity) { mutableIntStateOf(0) }
    var failed by remember(identity) { mutableStateOf(false) }
    LaunchedEffect(identity) {
        try { bytes = download() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { failed = true }
    }
    val source = bytes
    val rendered by key(identity, source, page) { produceState<PdfPage?>(null, identity, source, page) {
        value = null
        if (source == null) return@produceState
        try {
            value = withContext(Dispatchers.IO) {
                val file = File.createTempFile("native-pdf-", ".pdf", context.cacheDir)
                try {
                    file.writeBytes(source)
                    val descriptor = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
                    // The open descriptor keeps the private bytes alive without a named cache entry.
                    file.delete()
                    val renderer = try { PdfRenderer(descriptor) } catch (failure: Exception) {
                        descriptor.close()
                        throw failure
                    }
                    renderer.use {
                        require(renderer.pageCount > 0 && page in 0 until renderer.pageCount)
                        renderer.openPage(page).use { document ->
                            require(document.width > 0 && document.height > 0)
                            val scale = minOf(1f, 1440f / maxOf(document.width, document.height))
                            val bitmap = Bitmap.createBitmap(maxOf(1, (document.width * scale).toInt()),
                                maxOf(1, (document.height * scale).toInt()), Bitmap.Config.ARGB_8888)
                            bitmap.eraseColor(android.graphics.Color.WHITE)
                            document.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                            PdfPage(bitmap, renderer.pageCount)
                        }
                    }
                } finally { file.delete() }
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { failed = true }
    } }
    when {
        failed -> Text(newsText(R.string.news_media_unavailable), color = MaterialTheme.colorScheme.error)
        rendered == null -> LinearProgressIndicator(Modifier.fillMaxWidth())
        else -> rendered?.let { current ->
            Image(current.bitmap.asImageBitmap(), newsText(R.string.news_media_pdf),
                Modifier.fillMaxWidth().aspectRatio((current.bitmap.width.toFloat() / current.bitmap.height).coerceIn(0.45f, 2.2f)))
            Row(horizontalArrangement = Arrangement.SpaceBetween, modifier = Modifier.fillMaxWidth()) {
                TextButton({ page-- }, enabled = page > 0) { Text(newsText(R.string.news_media_previous)) }
                Text("${page + 1} / ${current.count}", modifier = Modifier.padding(top = 12.dp))
                TextButton({ page++ }, enabled = page + 1 < current.count) { Text(newsText(R.string.news_media_next)) }
            }
        }
    }
}
