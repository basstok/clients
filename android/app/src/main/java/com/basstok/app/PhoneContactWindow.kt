package com.basstok.app

import android.graphics.Bitmap
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.painter.Painter
import androidx.compose.ui.unit.dp
import com.basstok.app.api.ApiFailure
import com.basstok.app.api.BasstokApi
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

internal data class PhoneContactDisplay(val label: PhoneContactLabel, val assetId: String? = null, val photo: Bitmap? = null)

// Only visible exact telephone endpoints are requested. A small retained
// working set survives same-owner incomplete/temporary refreshes and return.
// The enclosing Phone controller is replaced on owner or authority change.
internal class PhoneContactWindow(private val memberReadLease: Mutex) {
    private val known = mutableStateMapOf<String, PhoneContactDisplay>()
    private data class Attempt(val stamp: Any, var pages: Int = 0, var finished: Boolean = false)
    private val attempts = mutableMapOf<String, Attempt>()
    private val continuations = mutableMapOf<String, PhoneContactContinuation>()
    private var retained = emptyList<String>()
    private var denied: Any? = null

    fun display(number: String?): PhoneContactDisplay? = number?.let { known[it] }
    fun clear() { known.clear(); attempts.clear(); continuations.clear(); retained = emptyList(); denied = null }

    suspend fun resolve(model: BasstokViewModel, owner: MemberIdentity, numbers: List<String>, stamp: Any) {
        if (denied == stamp) return
        val fence = model.presentationAuthorityFence()
        suspend fun requireCurrent() {
            currentCoroutineContext().ensureActive()
            if (model.communicationOwner() != owner || model.presentationAuthorityFence() != fence) throw CancellationException()
        }
        // One actual bounded request per lease; do not hold it across the
        // whole contact scan or thumbnail decoding while history waits.
        suspend fun <T> read(operation: suspend BasstokApi.() -> T): T = memberReadLease.withLock {
            requireCurrent()
            model.communication(owner, operation)
        }
        requireCurrent()
        val wanted = numbers.filter(::validPhoneNumber).distinct().take(24)
        retained = (wanted + retained).distinct().take(32)
        known.keys.toList().filterNot(retained::contains).forEach(known::remove)
        attempts.keys.retainAll(retained.toSet())
        continuations.keys.retainAll(retained.toSet())
        fun closeAccess() { clear(); denied = stamp }
        for (number in wanted) {
            val attempt = attempts[number]?.takeIf { it.stamp == stamp }
                ?: Attempt(stamp).also { attempts[number] = it }
            if (attempt.finished) continue
            try {
                var completed: PhoneContactSelection.Complete? = null
                while (attempt.pages < PhoneContactSelectionPages) {
                    val prior = continuations[number]
                    val page = read {
                        attempt.pages++
                        exactPhoneContactPage(owner, number, prior?.cursor)
                    }
                    requireCurrent()
                    when (val selected = advancePhoneContact(prior, page)) {
                        is PhoneContactSelection.Incomplete -> continuations[number] = selected.continuation
                        is PhoneContactSelection.Complete -> {
                            continuations.remove(number)
                            completed = selected
                            break
                        }
                    }
                }
                // A bounded unfinished activation preserves its exact cursor
                // and candidate, not a settled negative result. A same-owner
                // return resumes it; a cancelled page retains prior progress.
                if (completed == null) { attempt.finished = true; continue }
                val label = completed.label
                if (label == null) {
                    known.remove(number)
                } else if (label.savedContactId == null) {
                    known[number] = PhoneContactDisplay(label)
                } else {
                    val old = known[number]?.takeIf { it.label.savedContactId == label.savedContactId }
                    val point = try {
                        read { exactPhoneContactPoint(label) }
                    } catch (cancelled: CancellationException) { throw cancelled }
                    catch (failure: Exception) {
                        if (failure is ApiFailure && failure.status == 401) { closeAccess(); return }
                        requireCurrent()
                        if (failure is ApiFailure && failure.status in setOf(403, 404) || failure is IllegalArgumentException ||
                            failure is org.json.JSONException || failure is IllegalStateException)
                            known.remove(number)
                        else known[number] = old?.copy(label = label) ?: PhoneContactDisplay(label)
                        attempt.finished = true
                        continue
                    }
                    requireCurrent()
                    if (point == null) {
                        known.remove(number)
                    } else {
                        val assetId = point.photoAssetId
                        if (assetId == null) known[number] = PhoneContactDisplay(label)
                        else if (old?.assetId == assetId && old.photo != null) known[number] = old.copy(label = label)
                        else {
                            // Do not retain a different record's or removed photo while a new image loads.
                            known[number] = PhoneContactDisplay(label, assetId)
                            val image = try {
                                val photo = read { savedPrivateContactPhoto(requireNotNull(label.savedContactId), assetId) }
                                photo?.let { withContext(Dispatchers.Default) { avatarThumbnail(it, 160) } }
                            } catch (cancelled: CancellationException) { throw cancelled }
                            catch (failure: Exception) {
                                if (failure is ApiFailure && failure.status == 401) { closeAccess(); return }
                                null
                            }
                            requireCurrent()
                            known[number] = PhoneContactDisplay(label, assetId, image)
                        }
                    }
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                if (failure is ApiFailure && failure.status in setOf(401, 403, 404)) { closeAccess(); return }
                requireCurrent()
                if (failure is ApiFailure && failure.status == 409) continuations.remove(number)
                if (failure is IllegalArgumentException || failure is org.json.JSONException || failure is IllegalStateException) {
                    known.remove(number)
                    continuations.remove(number)
                }
                // Ordinary transient failures preserve the previous exact same-owner label.
            }
            requireCurrent()
            attempt.finished = true
        }
    }
}

@Composable
internal fun PhoneActivityIdentity(icon: Painter, contact: PhoneContactDisplay?, tag: String, container: Color, foreground: Color) {
    Box(Modifier.size(44.dp), contentAlignment = Alignment.Center) {
        if (contact == null) Surface(Modifier.size(40.dp), shape = MaterialTheme.shapes.medium,
            color = container, contentColor = foreground) {
            Box(contentAlignment = Alignment.Center) { Icon(icon, null) }
        } else {
            NativeAvatar(contact.label.name, contact.photo, 40.dp,
                "phone-contact-${if (contact.photo != null) "photo" else "initial"}-$tag")
            Surface(Modifier.align(Alignment.BottomEnd).size(21.dp), shape = CircleShape,
                color = container, contentColor = foreground) {
                Box(contentAlignment = Alignment.Center) { Icon(icon, null, Modifier.size(14.dp)) }
            }
        }
    }
}
