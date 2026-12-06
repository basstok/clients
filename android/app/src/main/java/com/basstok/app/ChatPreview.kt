package com.basstok.app

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Icon
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.basstok.app.api.ApiFailure
import com.basstok.app.model.Asset
import com.basstok.app.model.FiledChat
import com.basstok.app.model.MemberIdentity
import com.basstok.app.model.Message
import com.basstok.app.model.MessageLocation
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive


internal enum class ChatPreviewKind(val label: String) {
    Audio("Audio message"), Video("Video"), Photo("Photo"), Location("Shared location"), Attachment("Attachment");

    companion object {
        fun asset(mediaType: String) = when {
            mediaType.startsWith("audio/") -> Audio
            mediaType.startsWith("video/") -> Video
            mediaType.startsWith("image/") -> Photo
            else -> Attachment
        }
    }
}

internal data class ChatPreviewReference(val accountId: String, val chatId: String, val messageId: String, val assetId: String)
internal data class ChatPreview(val text: String, val kind: ChatPreviewKind? = null)

private fun Message.previewAttachmentId(): String? = assetIds.firstOrNull()?.takeIf {
    body.isBlank() && location == null && sms == null && sip == null && fax == null && email == null && outgoingEmail == null
}

internal fun FiledChat.previewReference(owner: MemberIdentity): ChatPreviewReference? {
    // The existing Android Asset API addresses the currently selected Account.
    // Never infer a remote Asset's custody from an unqualified reference.
    if (accountId != owner.accountId || chat.ownerAccountId != accountId || owner !in chat.participantIdentities ||
        chat.hasForeignMembers() || chat.importedHistory) return null
    val message = chat.latestMessage ?: return null
    return message.previewAttachmentId()?.let { ChatPreviewReference(accountId, chat.id, message.id, it) }
}

internal fun chatPreview(message: Message?, attachment: ChatPreviewKind? = null): ChatPreview {
    if (message == null) return ChatPreview(localized("No messages yet"))
    if (message.fax != null) return ChatPreview(localized("Fax"))
    message.sms?.let { return ChatPreview(it.text) }
    message.sip?.let { return ChatPreview(it.text) }
    if (message.body.isNotBlank()) return ChatPreview(message.body)
    val kind = when {
        message.location != null -> ChatPreviewKind.Location
        message.previewAttachmentId() != null -> attachment ?: ChatPreviewKind.Attachment
        else -> null
    }
    return if (kind == null) ChatPreview(message.body) else ChatPreview(localized(kind.label), kind)
}

// Only the currently visible immutable latest-Message references are retained.
// The caller supplies the ordinary owner/session-fenced Asset metadata read.
internal class ChatPreviewWindow {
    private val known = mutableStateMapOf<ChatPreviewReference, ChatPreviewKind>()
    fun kind(reference: ChatPreviewReference?): ChatPreviewKind? = reference?.let { known[it] }

    suspend fun resolve(visible: List<ChatPreviewReference>, read: suspend (String) -> Asset) {
        val wanted = visible.distinct().take(32)
        known.keys.toList().filterNot { it in wanted }.forEach { known.remove(it) }
        for (reference in wanted) {
            if (reference in known) continue
            val kind = try {
                val asset = read(reference.assetId)
                require(asset.id == reference.assetId)
                ChatPreviewKind.asset(asset.mediaType)
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (failure is ApiFailure && failure.status == 401) {
                    known.clear()
                    throw CancellationException()
                }
                ChatPreviewKind.Attachment // No type inference or stale metadata after a failed read.
            }
            currentCoroutineContext().ensureActive()
            known[reference] = kind
        }
    }
}

@Composable
internal fun ChatMessagePreview(preview: ChatPreview, maxLines: Int = 2) {
    val icon = when (preview.kind) {
        ChatPreviewKind.Audio -> painterResource(R.drawable.ms_graphic_eq)
        ChatPreviewKind.Video -> painterResource(R.drawable.ms_videocam)
        ChatPreviewKind.Photo -> painterResource(R.drawable.ms_image)
        ChatPreviewKind.Location -> painterResource(R.drawable.ms_location_on)
        ChatPreviewKind.Attachment -> painterResource(R.drawable.ms_attach_file)
        null -> null
    }
    if (icon == null) Text(preview.text, maxLines = maxLines, overflow = TextOverflow.Ellipsis)
    else Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
        Icon(icon, null, Modifier.size(16.dp))
        Text(preview.text, maxLines = maxLines, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
internal fun ReceivedMessageLocation(location: MessageLocation, allowed: () -> Boolean) {
    val uriHandler = LocalUriHandler.current
    var unavailable by remember(location) { mutableStateOf(false) }
    Column {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Icon(painterResource(R.drawable.ms_location_on), null, Modifier.size(18.dp))
            Text(localized("Shared location"))
        }
        Text("${location.latitude}, ${location.longitude}", style = MaterialTheme.typography.bodySmall)
        TextButton(onClick = {
            if (allowed()) try {
                uriHandler.openUri(location.mapUri())
                unavailable = false
            } catch (_: IllegalArgumentException) { unavailable = true }
              catch (_: SecurityException) { unavailable = true }
        }, modifier = Modifier.testTag("message-open-location"),
            colors = ButtonDefaults.textButtonColors(contentColor = LocalContentColor.current)) { Text(localized("Open in Maps")) }
        if (unavailable) Text(localized("Link unavailable"), style = MaterialTheme.typography.bodySmall)
    }
}
