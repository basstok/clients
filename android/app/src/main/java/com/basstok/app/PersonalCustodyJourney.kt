package com.basstok.app

import com.basstok.app.api.*
import com.basstok.app.model.*
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

internal data class CustodyScope(val owner: MemberIdentity, val origin: String, val fence: PresentationAuthorityFence)

internal class CustodyEmailSignIn(
    val scope: CustodyScope,
    val outlet: CustodyAccount,
    val sourceSession: OriginSession,
    val destinationAccount: String,
    val previousSession: OriginSession?,
    val connectionGeneration: Long,
    val email: PendingEmailSignIn,
) {
    val result = CompletableDeferred<CustodyAccount>()

    fun appliesTo(link: EmailSignInLink, current: CustodyScope?): Boolean =
        scope == current && email.origin == link.origin

    fun accepts(link: EmailSignInLink, current: CustodyScope?, now: Long = System.nanoTime()): Boolean =
        result.isActive && appliesTo(link, current) && email.accepts(link, scope.fence.sessionGeneration, now)
}

internal class CustodyAccount(
    val owner: MemberIdentity,
    val name: String,
    val api: BasstokApi,
    private val current: suspend () -> Boolean,
) {
    val origin: String get() = api.baseUrl

    suspend fun isCurrent(): Boolean = current()

    suspend fun requireCurrent() {
        currentCoroutineContext().ensureActive()
        if (!current()) throw CancellationException()
        currentCoroutineContext().ensureActive()
    }

    suspend fun verify() {
        requireCurrent()
        val account = try { api.custodyContextAccount() } catch (_: CustodyOriginChanged) { throw CustodySessionChanged() }
        val principal = api.sessionState()
        if (account != owner.accountId || !principal.admitted || principal.memberId != owner.memberId)
            throw CustodySessionChanged()
        requireCurrent()
    }
}

internal class CustodySessionChanged :
    IllegalStateException(localized("Sign in to both Accounts and review the copy again."))

internal sealed interface CustodyCopy {
    data class Conversation(val id: String) : CustodyCopy
    data class Contribution(val archive: SavedContribution) : CustodyCopy
    data class Unconfirmed(val id: String) : CustodyCopy
    data object Missing : CustodyCopy
}

// A review belongs to two separately active HTTPS sessions and one selected source.
internal class CustodyReview(val outlet: CustodyAccount, val destination: CustodyAccount, val source: CustodySource) {
    init {
        require(outlet.owner.accountId != destination.owner.accountId && outlet.origin != destination.origin)
    }

    suspend fun confirm(): CustodyCopy {
        verifySessions()
        val grant = outlet.api.authorizeCustody(source, destination.owner)
        verifySessions()
        return try {
            val result = when (source) {
                is CustodySource.Conversation ->
                    CustodyCopy.Conversation(destination.api.redeemConversation(grant, destination.owner))
                is CustodySource.Contribution ->
                    checkedArchive(destination.api.redeemContribution(grant, destination.owner))
            }
            requireCurrent()
            result
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            if (failure is ApiFailure && failure.status in listOf(400, 401, 403, 404, 409)) throw failure
            inspect(grant.resultId)
        }
    }

    suspend fun inspect(id: String): CustodyCopy {
        try {
            verifySessions()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            requireCurrent()
            if (failure is CustodySessionChanged || failure is ApiFailure && failure.status == 401) throw failure
            return CustodyCopy.Unconfirmed(id)
        }
        return try {
            val result = when (source) {
                is CustodySource.Conversation -> {
                    val chat = destination.api.chat(id, destination.owner.accountId)
                    require(chat.id == id && chat.importedHistory && chat.participantIdentities == listOf(destination.owner))
                    CustodyCopy.Conversation(chat.id)
                }
                is CustodySource.Contribution ->
                    checkedArchive(destination.api.readSavedContribution(id, destination.owner))
            }
            requireCurrent()
            result
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            requireCurrent()
            if (failure is CustodySessionChanged || failure is ApiFailure && failure.status == 401) throw failure
            if (failure is ApiFailure && failure.status == 404) CustodyCopy.Missing else CustodyCopy.Unconfirmed(id)
        }
    }

    private fun checkedArchive(archive: SavedContribution): CustodyCopy.Contribution {
        val selected = source as CustodySource.Contribution
        require(archive.authority == outlet.owner && archive.owner == destination.owner &&
            archive.storyId == selected.storyId && archive.replyId == selected.replyId &&
            archive.title == selected.title.takeIf { selected.replyId == null } &&
            custodyBodyDigest(archive.body) == selected.bodyDigest)
        return CustodyCopy.Contribution(archive)
    }

    suspend fun requireCurrent() {
        outlet.requireCurrent()
        destination.requireCurrent()
    }

    private suspend fun verifySessions() {
        outlet.verify()
        destination.verify()
        requireCurrent()
    }
}
