package com.basstok.app

import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.credentials.CreatePublicKeyCredentialRequest
import androidx.credentials.CreatePublicKeyCredentialResponse
import androidx.credentials.CredentialManager
import androidx.credentials.GetCredentialRequest
import androidx.credentials.GetPublicKeyCredentialOption
import androidx.credentials.PublicKeyCredential
import androidx.credentials.exceptions.CreateCredentialCancellationException
import androidx.credentials.exceptions.GetCredentialCancellationException
import androidx.credentials.exceptions.NoCredentialException
import androidx.credentials.exceptions.CreateCredentialException
import androidx.credentials.exceptions.GetCredentialException
import org.json.JSONArray
import org.json.JSONObject
import java.util.Base64
import java.security.MessageDigest
import java.util.Locale

internal enum class PasskeyAction(val route: String) {
    Add("passkeys"), SignIn("sign-in"), Recover("recovery")
}

@Suppress("DEPRECATION")
internal fun installedPasskeySigningSha256(context: Context): String {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
        throw IllegalStateException(localized("Passkeys require Android 9 or later. You can still browse this community."))
    }
    val installed = context.packageManager.getPackageInfo(context.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
    val signer = checkNotNull(installed.signingInfo?.apkContentsSigners?.singleOrNull()) {
        localized("This community does not support Android passkeys.")
    }
    return MessageDigest.getInstance("SHA-256").digest(signer.toByteArray())
        .joinToString("") { "%02X".format(Locale.ROOT, it) }
}

private fun JSONObject.passkeyString(name: String): String {
    val value = get(name)
    require(value is String) { localized("Invalid passkey response.") }
    return value
}

internal fun passkeyBytes(value: String): String {
    require(value.isNotEmpty() && value.length <= 65536 && value.matches(Regex("[A-Za-z0-9_-]+")))
    val decoded = Base64.getUrlDecoder().decode(value)
    require(Base64.getUrlEncoder().withoutPadding().encodeToString(decoded) == value)
    return value
}

internal fun passkeyRequest(options: JSONObject, registering: Boolean, communityHostname: String): String {
    require(managedAuthenticationOrigin("https://$communityHostname") != null) { localized("Invalid community address.") }
    val challenge = passkeyBytes(options.passkeyString("challenge"))
    require(options.passkeyString("rp_id") == "basstok.com") { localized("This community does not support Android passkeys.") }
    return if (registering) JSONObject()
        .put("challenge", challenge)
        .put("rp", JSONObject().put("id", "basstok.com").put("name", "Basstok"))
        .put("user", JSONObject().put("id", passkeyBytes(options.passkeyString("user_handle")))
            .put("name", "${options.passkeyString("handle").takeIf { it.isNotBlank() }
                ?: options.passkeyString("display_name").also { require(it.isNotBlank()) }}@$communityHostname")
            .put("displayName", options.passkeyString("display_name")))
        .put("pubKeyCredParams", JSONArray().put(JSONObject().put("type", "public-key").put("alg", -7)))
        .put("authenticatorSelection", JSONObject().put("residentKey", "required")
            .put("requireResidentKey", true).put("userVerification", "required"))
        .put("attestation", "none").put("timeout", 120000).toString()
    else JSONObject().put("challenge", challenge).put("rpId", "basstok.com")
        .put("userVerification", "required").put("timeout", 120000).toString()
}

internal fun passkeyResponse(encoded: String, registering: Boolean): JSONObject {
    require(encoded.length <= 65536)
    val credential = JSONObject(encoded)
    require(credential.passkeyString("type") == "public-key")
    val identity = passkeyBytes(credential.passkeyString("rawId"))
    require(credential.passkeyString("id") == identity)
    val response = credential.getJSONObject("response")
    val result = JSONObject().put("credential_id", identity)
        .put("client_data_json", passkeyBytes(response.passkeyString("clientDataJSON")))
    if (registering) result.put("attestation_object", passkeyBytes(response.passkeyString("attestationObject")))
    else result.put("authenticator_data", passkeyBytes(response.passkeyString("authenticatorData")))
        .put("signature", passkeyBytes(response.passkeyString("signature")))
        .put("user_handle", passkeyBytes(response.passkeyString("userHandle")))
    return result
}


internal suspend fun nativePasskey(context: Context, options: JSONObject, registering: Boolean, communityHostname: String): JSONObject {
    check(Build.VERSION.SDK_INT >= 28) { localized("Passkeys require Android 9 or later. You can still browse this community.") }
    val request = passkeyRequest(options, registering, communityHostname)
    try {
        val manager = CredentialManager.create(context)
        val response = if (registering) {
            val result = manager.createCredential(context, CreatePublicKeyCredentialRequest(request))
            check(result is CreatePublicKeyCredentialResponse)
            result.registrationResponseJson
        } else {
            val result = manager.getCredential(context, GetCredentialRequest(listOf(GetPublicKeyCredentialOption(request))))
            val credential = result.credential
            check(credential is PublicKeyCredential)
            credential.authenticationResponseJson
        }
        return passkeyResponse(response, registering)
    } catch (_: CreateCredentialCancellationException) {
        throw IllegalStateException(localized("Passkey creation cancelled. You can try again."))
    } catch (_: GetCredentialCancellationException) {
        throw IllegalStateException(localized("Passkey sign-in cancelled. You can try again."))
    } catch (_: NoCredentialException) {
        throw IllegalStateException(localized("No passkey is available. Choose another device, join, or recover your account."))
    } catch (_: CreateCredentialException) {
        throw IllegalStateException(localized("Couldn’t create a passkey. Check your credential provider and try again."))
    } catch (_: GetCredentialException) {
        throw IllegalStateException(localized("Couldn’t use your passkey. Check your credential provider and try again."))
    }
}
