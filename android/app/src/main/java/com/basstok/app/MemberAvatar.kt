package com.basstok.app




import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.material3.Button
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedButton
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.TextButton
import androidx.compose.material3.Tab
import androidx.compose.material3.SecondaryTabRow
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.foundation.clickable
import com.basstok.app.model.ContentSummary
import com.basstok.app.model.AuthoredComment
import com.basstok.app.model.Comment
import com.basstok.app.model.SystemLabel
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import com.basstok.app.model.Member
import com.basstok.app.model.CallMedia
import com.basstok.app.model.MemberConnectionStatus
import kotlinx.coroutines.CancellationException

internal fun avatarThumbnail(bytes: ByteArray, maximumPixels: Int = 160): Bitmap? {
    if (bytes.size > 4 * 1024 * 1024) return null
    val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
    if (options.outWidth !in 1..32768 || options.outHeight !in 1..32768 ||
        options.outWidth.toLong() * options.outHeight > 64 * 1024 * 1024) return null
    options.inJustDecodeBounds = false
    options.inSampleSize = 1
    while (maxOf(options.outWidth, options.outHeight) / options.inSampleSize > maximumPixels.coerceIn(160, 1024))
        options.inSampleSize *= 2
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
}

@Composable
internal fun MemberAvatar(name: String, memberId: String?, model: BasstokViewModel, size: Dp = 36.dp) {
    val epoch by model.sessionEpoch.collectAsState()
    val pixels = with(LocalDensity.current) { size.roundToPx().coerceIn(160, 1024) }
    var image by remember(epoch, memberId, pixels) { mutableStateOf<Bitmap?>(null) }
    LaunchedEffect(epoch, memberId, pixels) {
        image = memberId?.let { model.memberAvatar(it, pixels) }
    }
    NativeAvatar(name, image, size, if (image != null) "member-photo-$memberId" else "member-initial-$memberId")
}

@Composable
internal fun NativeAvatar(name: String, image: Bitmap?, size: Dp, tag: String) {
    Box(
        Modifier.size(size).clip(CircleShape)
            .background(MaterialTheme.colorScheme.secondaryContainer)
            .testTag(tag)
            .clearAndSetSemantics {},
        contentAlignment = Alignment.Center,
    ) {
        val photo = image
        if (photo != null) Image(
            photo.asImageBitmap(), contentDescription = null,
            modifier = Modifier.size(size),
            contentScale = ContentScale.Crop,
        ) else Text(name.take(1).uppercase(), style = MaterialTheme.typography.labelLargeEmphasized,
            color = MaterialTheme.colorScheme.onSecondaryContainer,
            fontSize = (size.value * 0.42f).sp)
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun MemberProfileButton(name: String, memberId: String?, model: BasstokViewModel) {
    val epoch by model.sessionEpoch.collectAsState()
    val state by model.state.collectAsState()
    var open by remember(epoch) { mutableStateOf(false) }
    var profile by remember(epoch, memberId) { mutableStateOf<Member?>(null) }
    var failed by remember { mutableStateOf(false) }
    var reload by remember { mutableIntStateOf(0) }
    var connectionLoaded by remember(epoch, memberId) { mutableStateOf(false) }
    var connectionFailed by remember(epoch, memberId) { mutableStateOf(false) }
    val canContact = state.signedIn &&
        memberId != null && memberId != state.memberId
    androidx.compose.material3.IconButton(onClick = { open = true }, enabled = memberId != null,
        modifier = Modifier.semantics { contentDescription = localized("View {0}’s profile", name) }) {
        MemberAvatar(name, memberId, model)
    }
    if (open) {
        LaunchedEffect(epoch, memberId, reload) {
            profile = null
            failed = false
            try { profile = memberId?.let { model.memberProfile(it) } }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { failed = true }
        }
        LaunchedEffect(epoch, memberId, canContact, reload) {
            connectionLoaded = false
            connectionFailed = false
            if (canContact) try {
                model.memberConnection(requireNotNull(memberId))
                connectionLoaded = true
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { connectionFailed = true }
        }
        AlertDialog(onDismissRequest = { open = false }, confirmButton = { TextButton(onClick = { open = false }) { Text(localized("Close")) } },
            text = {
                Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(20.dp)) {
                    val member = profile
                    if (member != null) {
                        MemberAvatar(member.displayName, member.id, model, 80.dp)
                        Text(member.displayName, style = MaterialTheme.typography.headlineLarge)
                        Text("@${member.handle}", style = MaterialTheme.typography.bodyMedium)
                        member.description?.let { Text(it, style = MaterialTheme.typography.bodyLarge) }
                        member.attribution?.let { Text(localized("Created via {0}", it), style = MaterialTheme.typography.bodySmall) }
                        if (canContact) {
                            Button(onClick = {
                                model.createChat(listOf(member.id), null) { open = false }
                            }, enabled = !state.busy, modifier = Modifier.fillMaxWidth().testTag("profile-message")) {
                                Icon(painterResource(R.drawable.ms_chat_bubble), null)
                                Text(localized("Message"), modifier = Modifier.padding(start = 8.dp))
                            }
                            val connected = connectionLoaded && state.memberConnections.any {
                                it.involves(requireNotNull(state.memberId), member.id) && it.status == MemberConnectionStatus.Accepted
                            }
                            if (connected) {
                                Text(localized("Connected"), style = MaterialTheme.typography.labelLarge,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                                FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterHorizontally),
                                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                    for (media in CallMedia.entries) OutlinedButton(onClick = {
                                        model.createChat(listOf(member.id), null) { chat ->
                                            open = false
                                            model.presentCall(AndroidCallLaunch.Start(chat.id, media))
                                        }
                                    }, enabled = !state.busy, modifier = Modifier.testTag("profile-call-${media.wire}")) {
                                        Icon(if (media == CallMedia.Video) painterResource(R.drawable.ms_videocam) else painterResource(R.drawable.ms_call), null)
                                        Text(if (media == CallMedia.Video) localized("Video") else localized("Audio"), modifier = Modifier.padding(start = 8.dp))
                                    }
                                }
                            } else if (connectionFailed) {
                                TextButton(onClick = { reload++ }) { Text(localized("Check connection again")) }
                            }
                        }
                        MemberActivity(member.id, model) { contentId, commentId ->
                            open = false
                            model.openContent(contentId, commentId)
                        }
                    } else if (failed) {
                        Text(localized("Profile unavailable. Check your access and try again."))
                        TextButton(onClick = { reload++ }) { Text(localized("Try again")) }
                    } else Text(localized("Loading profile…"))
                }
            })
    }
}

@Composable
internal fun CommentBody(comment: Comment, canModerate: Boolean) {
    Text(comment.body, modifier = Modifier.padding(top = 4.dp))
    if (canModerate && SystemLabel.NeedsReview in comment.systemLabels)
        Text(localized("Awaiting review"), style = MaterialTheme.typography.labelMedium,
            color = MaterialTheme.colorScheme.tertiary)
    if (canModerate && SystemLabel.Hidden in comment.systemLabels)
        Text(localized("Hidden"), style = MaterialTheme.typography.labelMedium,
            color = MaterialTheme.colorScheme.error)
}

@Composable
private fun MemberActivity(memberId: String, model: BasstokViewModel, open: (String, String?) -> Unit) {
    val epoch by model.sessionEpoch.collectAsState()
    val state by model.state.collectAsState()
    var canModerate by remember(epoch, state.memberId) { mutableStateOf(false) }
    LaunchedEffect(epoch, state.memberId) {
        canModerate = false
        try {
            val viewer = state.memberId?.let { model.memberProfile(it) }
            canModerate = viewer?.systemLabels?.any {
                it == SystemLabel.Moderator || it == SystemLabel.Manager
            } == true
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { canModerate = false }
    }
    var commentsSelected by remember(epoch, memberId) { mutableStateOf(false) }
    var offset by remember(epoch, memberId, commentsSelected) { mutableLongStateOf(0) }
    var nextOffset by remember(epoch, memberId, commentsSelected) { mutableStateOf<Long?>(null) }
    var posts by remember(epoch, memberId, commentsSelected) { mutableStateOf(emptyList<ContentSummary>()) }
    var comments by remember(epoch, memberId, commentsSelected) { mutableStateOf(emptyList<AuthoredComment>()) }
    var loading by remember(epoch, memberId, commentsSelected) { mutableStateOf(true) }
    var failed by remember(epoch, memberId, commentsSelected) { mutableStateOf(false) }
    var attempt by remember { mutableIntStateOf(0) }
    LaunchedEffect(epoch, memberId, commentsSelected, offset, attempt) {
        loading = true
        failed = false
        posts = emptyList()
        comments = emptyList()
        nextOffset = null
        try {
            if (commentsSelected) {
                val page = model.memberComments(memberId, offset)
                comments = page.items
                nextOffset = page.nextOffset
            } else {
                val page = model.memberPosts(memberId, offset)
                posts = page.items
                nextOffset = page.nextOffset
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { failed = true }
        finally { loading = false }
    }
    SecondaryTabRow(selectedTabIndex = if (commentsSelected) 1 else 0) {
        Tab(selected = !commentsSelected, onClick = { commentsSelected = false }, modifier = Modifier.testTag("profile-posts"), text = { Text(localized("Stories")) })
        Tab(selected = commentsSelected, onClick = { commentsSelected = true }, modifier = Modifier.testTag("profile-comments"), text = { Text(localized("Replies")) })
    }
    when {
        loading -> CircularProgressIndicator()
        failed -> {
            Text(localized("Profile unavailable. Check your access and try again."))
            TextButton(onClick = { attempt++ }, modifier = Modifier.testTag("profile-activity-retry")) { Text(localized("Try again")) }
        }
        else -> {
            posts.forEach { post -> ContentRow(post, state.labels, model, testTag = "profile-post-${post.id}") { open(post.id, null) } }
            comments.forEach { item ->
                Column(Modifier.fillMaxWidth().testTag("profile-comment-${item.contentId}-${item.comment.id}").clickable { open(item.contentId, item.comment.id) }.padding(vertical = 12.dp)) {
                    Text(item.contentTitle.ifEmpty { localized("Replies") }, style = MaterialTheme.typography.titleMedium)
                    MemberByline(item.comment.authorLabel, item.comment.author.memberId, relative(item.comment.createdAt), model,
                        attribution = item.comment.attribution)
                    CommentBody(item.comment, canModerate)
                }
            }
            if (posts.isEmpty() && comments.isEmpty() && nextOffset == null)
                Text(if (commentsSelected) localized("No replies yet") else localized("No stories yet"))
            nextOffset?.let { next ->
                TextButton(onClick = { offset = next; attempt++ }) { Text(localized("Next")) }
            }
        }
    }
}
