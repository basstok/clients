package com.basstok.app.model

import java.time.Instant

internal data class PhonePushReference(val accountId: String, val memberId: String, val callId: String, val expiresAt: Instant) {
    fun current(now: Instant): Boolean = expiresAt.isAfter(now) && expiresAt <= now.plusSeconds(45)
    fun matches(binding: PushBinding) = binding.purpose == PushPurpose.phone_call &&
        binding.accountId == accountId && binding.memberId == memberId

    companion object {
        fun parse(data: Map<String, String>): PhonePushReference? = runCatching {
            require(data.keys == setOf("type", "account_id", "member_id", "call_id", "expires_at"))
            require(data["type"] == "phone_call")
            val account = data.getValue("account_id")
            val member = data.getValue("member_id")
            val call = data.getValue("call_id")
            val expires = data.getValue("expires_at")
            require(pushIdentity(account) && pushIdentity(member) && call.matches(Regex("[0-9a-f]{64}")))
            require(expires.length in 20..30 && expires.endsWith("Z"))
            PhonePushReference(account, member, call, Instant.parse(expires))
        }.getOrNull()
    }
}

internal suspend fun authorizedPhonePush(
    reference: PhonePushReference, binding: PushBinding, current: () -> Boolean, now: () -> Instant,
    account: suspend () -> String, member: suspend () -> String,
    registrations: suspend () -> Page<PushRegistrationMetadata>, read: suspend (String) -> PhoneCall,
): PhoneCall? {
    if (!reference.matches(binding) || !reference.current(now()) || !current()) return null
    if (account() != reference.accountId || !current()) return null
    if (member() != reference.memberId || !current()) return null
    val registered = registrations()
    if (!current() || !reference.current(now()) || registered.items.size > 16 || registered.nextOffset != null) return null
    val exact = registered.items.singleOrNull { it.id == binding.registrationId } ?: return null
    if (exact.platform != "Android" || exact.purpose != PushPurpose.phone_call) return null
    val call = read(reference.callId)
    if (!current() || !reference.current(now())) return null
    return call.takeIf { it.id == reference.callId && it.direction == PhoneCallDirection.incoming &&
        it.status == PhoneCallStatus.ringing && runCatching { Instant.parse(it.expiresAt).isAfter(now()) }.getOrDefault(false) }
}
