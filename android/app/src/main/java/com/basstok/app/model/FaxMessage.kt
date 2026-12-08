package com.basstok.app.model

import org.json.JSONObject
import org.json.JSONArray
import java.util.Base64


data class MessageFax(val from: String, val to: String, val direction: String, val status: String, val pages: Int) {
    init {
        require(from.isNotBlank() && to.isNotBlank())
        require(from.toByteArray(Charsets.UTF_8).size <= 512 && to.toByteArray(Charsets.UTF_8).size <= 512)
        require(direction in setOf("incoming", "outgoing"))
        require(status in setOf("received", "unconfirmed", "delivered", "failed"))
        require((direction == "incoming") == (status == "received"))
        require(pages in 1..20)
    }

    fun json() = JSONObject().put("from", from).put("to", to).put("direction", direction)
        .put("status", status).put("pages", pages)
}

internal fun messageFax(value: JSONObject): MessageFax {
    val pages = value.get("pages")
    require(pages is Int)
    return MessageFax(value.strictString("from"), value.strictString("to"),
        value.strictString("direction"), value.strictString("status"), pages)
}

enum class FaxResolution { standard, fine }

class FaxPageInput(val width: Int, val height: Int, val resolution: FaxResolution, pixels: ByteArray) {
    init {
        require(width in setOf(1728, 2048, 2432) && height in 1..5000)
        require(pixels.size == (width / 8) * height)
    }
    private val pixels = pixels.copyOf()
    val byteCount: Int get() = pixels.size

    internal fun black(column: Int, row: Int): Boolean {
        require(column in 0 until width && row in 0 until height)
        return pixels[row * (width / 8) + column / 8].toInt() and (128 shr (column % 8)) != 0
    }

    fun json() = JSONObject().put("width", width).put("height", height)
        .put("resolution", resolution.name).put("pixels_base64", Base64.getEncoder().encodeToString(pixels))
}

class FaxSendInput(val connectionId: String?, val recipient: String, pages: List<FaxPageInput>,
                   val assignedNumber: String? = null) {
    init {
        require(connectionId == null || connectionId.length == 64 && connectionId.all { it in '0'..'9' || it in 'a'..'f' })
        require(if (connectionId == null) validCallingNumber(recipient) else validSipRecipient(recipient))
        require(assignedNumber == null || connectionId == null && validCallingNumber(assignedNumber))
        require(pages.size in 1..20)
        require(pages.sumOf { it.byteCount } <= 16 * 1024 * 1024)
    }
    val pages = pages.toList()

    fun json() = JSONObject().put("connection_id", connectionId).put("recipient", recipient)
        .put("assigned_number", assignedNumber)
        .put("pages", JSONArray().apply { pages.forEach { put(it.json()) } })

    companion object {
        const val maximumBodyBytes = 44_804_784
    }
}
