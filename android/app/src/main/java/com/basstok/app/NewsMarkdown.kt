package com.basstok.app

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.sp
import com.basstok.app.model.Asset

// A deliberately limited native presentation of ordinary article prose, not a
// CommonMark parser or media classifier. Unsupported syntax remains readable
// text. Only explicitly validated inline HTTP(S) destinations become links.
private val heading = Regex("""^ {0,3}(#{1,6})[ \t]+(.+)$""")
private val listItem = Regex("""^([ \t]{0,8})(?:[-+*]|(\d{1,9})[.)])[ \t]+(.*)$""")
private val inlineToken = Regex(
    """(?<!\\)(?:(?<!!)(!?)\[([^\[\]\r\n]{1,512})\]\((?:<([^<>\r\n]{1,4096})>|([^\s()<>]{1,4096}))(?:[ \t]+(?:"[^"\r\n]{0,512}"|'[^'\r\n]{0,512}'))?[ \t]*\)|`([^`\r\n]{1,4096})`|\*\*([^*\r\n]{1,4096})\*\*|__([^_\r\n]{1,4096})__|\*([^*\r\n]{1,4096})\*|(?<!\w)_([^_\r\n]{1,4096})_(?!\w))"""
)

private class MarkdownFence {
    private var marker: Char? = null
    private var length = 0
    val inside: Boolean get() = marker != null

    fun consume(line: String): Boolean {
        val trimmed = line.trimStart(' ')
        if (line.length - trimmed.length > 3) return false
        val current = trimmed.firstOrNull()?.takeIf { it == '`' || it == '~' } ?: return false
        val count = trimmed.takeWhile { it == current }.length
        if (count < 3) return false
        if (marker == null && (current != '`' || '`' !in trimmed.drop(count))) {
            marker = current
            length = count
            return true
        }
        if (marker == current && count >= length && trimmed.drop(count).isBlank()) {
            marker = null
            return true
        }
        return false
    }
}

// Only unindented, standalone
// paragraphs with the exact canonical root Asset route can select an attachment. The URL is never handed to an image loader.
private val rootImage = Regex("""^!\[((?:\\[^\r\n]|[^\\\[\]\r\n]){0,512})\]\(/asset\?id=([A-Za-z0-9_-]{1,256})\)[ \t]*$""")
private val rawHtmlStart = Regex("""^ {0,3}<(pre|script|style|textarea)(?:\s|>|$)""", RegexOption.IGNORE_CASE)
private val escapedAlt = Regex("""\\([\\\[\]!])""")

internal sealed interface NewsBodyBlock {
    data class Prose(val text: String) : NewsBodyBlock
    data class Image(val id: String, val alt: String) : NewsBodyBlock
}

internal data class NewsRootImageLayout(val attachments: List<String>, val blocks: List<NewsBodyBlock>)

// The canonical Story root is bounded to 32 Asset references. A mixed or
// not-currently-proven selection keeps the ordinary attachment order.
internal const val MaximumNewsRootGalleryAssets = 32
internal fun Asset.isNewsGalleryPhoto(id: String) =
    this.id == id && mediaType.startsWith("image/") && size in 1L..(4L * 1024 * 1024)

internal fun newsRootGalleryLead(layout: NewsRootImageLayout, assetIds: List<String>): String? {
    if (assetIds.size > MaximumNewsRootGalleryAssets || layout.attachments.size < 2) return null
    return assetIds.firstOrNull()?.takeIf { first ->
        layout.blocks.any { it is NewsBodyBlock.Image && it.id == first }
    }
}

internal fun newsRootPhotoGallery(layout: NewsRootImageLayout, assetIds: List<String>, assets: Map<String, Asset?>): List<Asset> {
    val lead = newsRootGalleryLead(layout, assetIds) ?: return emptyList()
    if (assets[lead]?.isNewsGalleryPhoto(lead) != true) return emptyList()
    return layout.attachments.map { id -> assets[id]?.takeIf { it.isNewsGalleryPhoto(id) } ?: return emptyList() }
}

internal fun newsRootImageLayout(body: String, assetIds: List<String>): NewsRootImageLayout {
    val owned = assetIds.toSet()
    val placed = mutableSetOf<String>()
    val blocks = mutableListOf<NewsBodyBlock>()
    val lines = body.lines()
    val fence = MarkdownFence()
    var literalEnd: String? = null
    var start = 0
    fun prose(end: Int) {
        val text = lines.subList(start, end).joinToString("\n").trim('\n')
        if (text.isNotBlank()) blocks.add(NewsBodyBlock.Prose(text))
    }
    for ((index, line) in lines.withIndex()) {
        val end = literalEnd
        if (end != null) {
            if (line.contains(end, ignoreCase = true)) literalEnd = null
            continue
        }
        if (fence.consume(line) || fence.inside) continue
        val htmlEnd = when {
            line.trimStart().startsWith("<!--") -> "-->"
            else -> rawHtmlStart.find(line)?.groupValues?.get(1)?.let { "</$it>" }
        }
        if (htmlEnd != null) {
            if (!line.contains(htmlEnd, ignoreCase = true)) literalEnd = htmlEnd
            continue
        }
        if ((index > 0 && lines[index - 1].isNotBlank()) ||
            (index + 1 < lines.size && lines[index + 1].isNotBlank())) continue
        val match = rootImage.matchEntire(line) ?: continue
        val id = match.groupValues[2].takeIf(owned::contains) ?: continue
        prose(index)
        if (placed.add(id)) blocks.add(NewsBodyBlock.Image(id, escapedAlt.replace(match.groupValues[1]) { it.groupValues[1] }))
        start = index + 1
    }
    if (start == 0) return NewsRootImageLayout(assetIds.distinct(), listOfNotNull(body.takeIf(String::isNotBlank)?.let { NewsBodyBlock.Prose(it) }))
    prose(lines.size)
    return NewsRootImageLayout(assetIds.distinct().filterNot(placed::contains), blocks)
}

internal fun newsMarkdownText(body: String, origin: String, linkStyles: TextLinkStyles): AnnotatedString =
    buildAnnotatedString {
        fun AnnotatedString.Builder.prose(text: String, depth: Int = 0) {
            if (depth >= 2) { append(text); return }
            var position = 0
            for (match in inlineToken.findAll(text)) {
                append(text.substring(position, match.range.first))
                val groups = match.groupValues
                when {
                    groups[2].isNotEmpty() -> {
                        val label = groups[2]
                        val destination = if (groups[1] == "!") null else newsWebDestination(origin, groups[3].ifEmpty { groups[4] })
                        if (destination == null) append(label)
                        else withLink(LinkAnnotation.Url(destination, linkStyles)) { append(label) }
                    }
                    groups[5].isNotEmpty() -> withStyle(SpanStyle(fontFamily = FontFamily.Monospace)) { append(groups[5]) }
                    groups[6].isNotEmpty() || groups[7].isNotEmpty() ->
                        withStyle(SpanStyle(fontWeight = FontWeight.Bold)) { prose(groups[6].ifEmpty { groups[7] }, depth + 1) }
                    else -> withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { prose(groups[8].ifEmpty { groups[9] }, depth + 1) }
                }
                position = match.range.last + 1
            }
            append(text.substring(position))
        }

        val fence = MarkdownFence()
        var previousLine = false
        body.lineSequence().forEach { line ->
            if (fence.consume(line)) return@forEach
            if (previousLine) append("\n")
            previousLine = true
            if (fence.inside || line.startsWith("    ") || line.startsWith('\t')) {
                withStyle(SpanStyle(fontFamily = FontFamily.Monospace)) { append(line) }
                return@forEach
            }
            val title = heading.matchEntire(line)
            val item = listItem.matchEntire(line)
            when {
                title != null -> withStyle(SpanStyle(fontWeight = FontWeight.Bold,
                    fontSize = (if (title.groupValues[1].length <= 2) 22 else 18).sp)) {
                    val text = title.groupValues[2].trimEnd()
                    val withoutClosing = text.trimEnd('#')
                    prose(if (withoutClosing.length < text.length && withoutClosing.lastOrNull()?.isWhitespace() == true)
                        withoutClosing.trimEnd() else text)
                }
                item != null -> {
                    append("  ".repeat((item.groupValues[1].length / 2).coerceAtMost(4)))
                    append(item.groupValues[2].takeIf { it.isNotEmpty() }?.let { "$it. " } ?: "• ")
                    prose(item.groupValues[3])
                }
                else -> prose(line)
            }
        }
    }

internal fun newsPreviewText(body: String, origin: String): String =
    newsMarkdownText(body, origin, TextLinkStyles()).text.trim()

@Composable
internal fun NewsMarkdown(body: String, origin: String, modifier: Modifier = Modifier) {
    val primary = MaterialTheme.colorScheme.primary
    val text = remember(body, origin, primary) {
        newsMarkdownText(body, origin, TextLinkStyles(
            style = SpanStyle(color = primary, textDecoration = TextDecoration.Underline)))
    }
    Text(text, modifier = modifier, style = MaterialTheme.typography.bodyLarge)
}
