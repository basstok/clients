package com.basstok.app.secure

import android.net.ssl.SSLSockets
import android.os.Build
import android.util.Xml
import com.basstok.app.api.XmppAccountEndpoint
import com.ongres.scram.client.ScramClient
import com.ongres.scram.client.ChannelBindingPolicy
import com.ongres.scram.common.StringPreparation
import java.io.FilterInputStream
import java.io.InputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.security.KeyStore
import java.util.Base64
import java.util.concurrent.TimeUnit
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.TrustManager
import javax.net.ssl.TrustManagerFactory
import org.conscrypt.Conscrypt
import org.xmlpull.v1.XmlPullParser

private const val streams = "http://etherx.jabber.org/streams"
private const val sasl = "urn:ietf:params:xml:ns:xmpp-sasl"
private const val bind = "urn:ietf:params:xml:ns:xmpp-bind"
private const val bindings = "urn:xmpp:sasl-cb:0"
internal const val XmppClient = "jabber:client"
private const val maximumStreamRead = 192 * 1024
private const val maximumElements = 320
private const val maximumDepth = 10
private const val scramMechanism = "SCRAM-SHA-256-PLUS"
private const val exporterLabel = "EXPORTER-Channel-Binding"

internal fun xmppBase64(value: ByteArray): String = Base64.getEncoder().encodeToString(value)
internal fun xmppBytes(value: String, min: Int, max: Int): ByteArray {
    require(value.length <= (max + 2) / 3 * 4)
    return Base64.getDecoder().decode(value).also {
        require(it.size in min..max && xmppBase64(it) == value)
    }
}

internal fun xmppXml(value: String): String = buildString {
    value.forEach { append(when (it) {
        '&' -> "&amp;"
        '<' -> "&lt;"
        '>' -> "&gt;"
        '\'' -> "&apos;"
        '"' -> "&quot;"
        else -> it
    }) }
}

internal class XmppProtocolFailure : Exception("Private messaging connection failed")

internal fun xmppRequire(condition: Boolean) {
    if (!condition) throw XmppProtocolFailure()
}

internal class XmppElement(val name: String, val namespace: String, private val attributes: Map<String, String>,
                           val children: List<XmppElement>, val text: String) {
    fun attribute(name: String) = attributes[name]
    fun isName(namespace: String, name: String) = this.namespace == namespace && this.name == name
    fun all(namespace: String, name: String) = children.filter { it.isName(namespace, name) }
    fun one(namespace: String, name: String) = all(namespace, name).singleOrNull() ?: throw XmppProtocolFailure()
}

/** One direct TLS channel and one ordered exchange at a time. */
internal class XmppStream private constructor(private val socket: SSLSocket) : AutoCloseable {
    private val input = LimitedInput(socket.inputStream)
    private lateinit var parser: XmlPullParser
    private var nodes = 0
    private var serial = 0
    lateinit var boundAddress: String
        private set

    fun requestId() = "basstok-${++serial}"

    fun send(xml: String) {
        val bytes = xml.encodeToByteArray()
        xmppRequire(bytes.size in 1..maximumStreamRead)
        socket.outputStream.write(bytes)
        socket.outputStream.flush()
    }

    fun next(): XmppElement {
        input.renew()
        nodes = 0
        requireStart()
        xmppRequire(parser.depth == 2)
        return readElement()
    }

    private fun readElement(): XmppElement {
        xmppRequire(++nodes <= maximumElements && parser.depth <= maximumDepth && parser.attributeCount <= 12)
        val depth = parser.depth
        val name = parser.name
        val namespace = parser.namespace
        val attributes = buildMap {
            for (index in 0 until parser.attributeCount) {
                val value = parser.getAttributeValue(index)
                val attribute = parser.getAttributeName(index)
                val space = parser.getAttributeNamespace(index)
                xmppRequire(value.length <= 1024 && (space.isEmpty() ||
                    (space == "http://www.w3.org/XML/1998/namespace" && attribute == "lang")))
                if (space.isEmpty()) put(attribute, value)
            }
        }
        val children = mutableListOf<XmppElement>()
        val content = StringBuilder()
        while (true) when (val token = parser.nextToken()) {
            XmlPullParser.START_TAG -> children += readElement()
            XmlPullParser.END_TAG -> {
                xmppRequire(parser.depth == depth)
                return XmppElement(name, namespace, attributes, children, content.toString())
            }
            XmlPullParser.TEXT, XmlPullParser.CDSECT, XmlPullParser.IGNORABLE_WHITESPACE -> content.append(parser.text)
            else -> appendEntity(token, content)
        }
    }

    private fun appendEntity(token: Int, content: StringBuilder) {
        xmppRequire(token == XmlPullParser.ENTITY_REF && parser.text != null &&
            (parser.name in setOf("amp", "lt", "gt", "apos", "quot") || parser.name.startsWith("#")))
        content.append(parser.text)
    }

    private fun requireStart() {
        while (true) when (parser.nextToken()) {
            XmlPullParser.START_TAG -> return
            XmlPullParser.TEXT, XmlPullParser.IGNORABLE_WHITESPACE -> xmppRequire(parser.isWhitespace)
            else -> throw XmppProtocolFailure()
        }
    }

    private fun restart(host: String): XmppElement {
        send("<stream:stream xmlns='$XmppClient' xmlns:stream='$streams' to='$host' version='1.0'>")
        input.renew()
        parser = Xml.newPullParser().apply {
            setFeature(XmlPullParser.FEATURE_PROCESS_NAMESPACES, true)
            setFeature(XmlPullParser.FEATURE_PROCESS_DOCDECL, false)
            // A new logical stream follows SASL. No bytes from that next stream
            // exist until our stream header is sent.
            setInput(input, Charsets.UTF_8.name())
        }
        requireStart()
        xmppRequire(parser.depth == 1 && parser.name == "stream" && parser.namespace == streams &&
            parser.getAttributeValue(null, "from") == host)
        return next().also { xmppRequire(it.isName(streams, "features")) }
    }

    private fun signIn(endpoint: XmppAccountEndpoint, password: CharArray) {
        val features = restart(endpoint.host)
        xmppRequire(features.one(sasl, "mechanisms").all(sasl, "mechanism").any { it.text == scramMechanism } &&
            features.one(bindings, "sasl-channel-binding").all(bindings, "channel-binding")
                .any { it.attribute("type") == "tls-exporter" })
        val exporter = (if (Build.VERSION.SDK_INT >= 31)
            SSLSockets.exportKeyingMaterial(socket, exporterLabel, byteArrayOf(), 32)
        else Conscrypt.exportKeyingMaterial(socket, exporterLabel, byteArrayOf(), 32))
            ?: throw XmppProtocolFailure()
        xmppRequire(exporter.size == 32)
        try {
            val scram = ScramClient.builder().advertisedMechanisms(listOf(scramMechanism))
                .username(endpoint.jid.substringBefore('@')).password(password)
                .stringPreparation(StringPreparation.NO_PREPARATION)
                .channelBindingPolicy(ChannelBindingPolicy.REQUIRE)
                .channelBinding("tls-exporter", exporter).build()
            val first = xmppBase64(scram.clientFirstMessage().toString().encodeToByteArray())
            send("<auth xmlns='$sasl' mechanism='$scramMechanism'>$first</auth>")
            val challenge = next()
            xmppRequire(challenge.isName(sasl, "challenge") && challenge.children.isEmpty())
            val serverFirst = scram.serverFirstMessage(xmppBytes(challenge.text, 1, 512).decodeToString())
            xmppRequire(serverFirst.iterationCount in 4096..100_000)
            val proof = xmppBase64(scram.clientFinalMessage().toString().encodeToByteArray())
            send("<response xmlns='$sasl'>$proof</response>")
            val success = next()
            xmppRequire(success.isName(sasl, "success") && success.children.isEmpty())
            scram.serverFinalMessage(xmppBytes(success.text, 1, 128).decodeToString())
        } finally {
            exporter.fill(0)
        }
        restart(endpoint.host).one(bind, "bind")
        val id = requestId()
        send("<iq type='set' id='$id'><bind xmlns='$bind'/></iq>")
        val bound = next()
        xmppRequire(bound.isName(XmppClient, "iq") && bound.attribute("type") == "result" &&
            bound.attribute("id") == id && bound.attribute("from") == endpoint.host)
        val full = bound.one(bind, "bind").one(bind, "jid").text
        xmppRequire(full.substringBefore('/') == endpoint.jid && full.substringAfter('/', "").isNotBlank())
        boundAddress = full
    }

    override fun close() { socket.close() }

    companion object {
        // Keep Conscrypt local to this connection while Android selects the
        // application's trust anchors and domain policy.
        private val legacyProvider by lazy {
            Conscrypt.newProviderBuilder().provideTrustManager(false).build()
        }

        fun supported() = Build.VERSION.SDK_INT >= 31 || Conscrypt.isAvailable()

        fun socketFactory(trust: Array<TrustManager>? = null): SSLSocketFactory {
            if (Build.VERSION.SDK_INT >= 31 && trust == null) return SSLSocketFactory.getDefault() as SSLSocketFactory
            val context = if (Build.VERSION.SDK_INT >= 31) SSLContext.getInstance("TLS")
                else SSLContext.getInstance("TLSv1.3", legacyProvider)
            val managers = trust ?: TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
                .apply { init(null as KeyStore?) }.trustManagers
            context.init(null, managers, null)
            return context.socketFactory
        }

        fun connect(endpoint: XmppAccountEndpoint, password: CharArray,
                    factory: SSLSocketFactory? = null, address: InetSocketAddress? = null,
                    tlsReady: () -> Unit = {}): XmppStream {
            val tcp = Socket()
            var tls: SSLSocket? = null
            try {
                xmppRequire(supported() && endpoint.jid.substringAfter('@', "") == endpoint.host)
                tcp.connect(address ?: InetSocketAddress(endpoint.host, endpoint.port), 8_000)
                val sockets = factory ?: socketFactory()
                val socket = sockets.createSocket(tcp, endpoint.host, endpoint.port, true) as SSLSocket
                tls = socket
                socket.soTimeout = 12_000
                socket.enabledProtocols = arrayOf("TLSv1.3")
                socket.sslParameters = socket.sslParameters.apply {
                    endpointIdentificationAlgorithm = "HTTPS"
                    serverNames = listOf(SNIHostName(endpoint.host))
                }
                socket.startHandshake()
                xmppRequire(socket.session.protocol == "TLSv1.3")
                if (Build.VERSION.SDK_INT < 31) {
                    // The platform trust manager and the bundled socket can
                    // have different SSLParameters implementations. Check the
                    // authenticated peer name before any XMPP bytes are sent.
                    xmppRequire(Conscrypt.isConscrypt(socket) &&
                        HttpsURLConnection.getDefaultHostnameVerifier().verify(endpoint.host, socket.session))
                }
                tlsReady()
                return XmppStream(socket).also { it.signIn(endpoint, password) }
            } catch (_: Exception) {
                runCatching { tls?.close() }
                runCatching { tcp.close() }
                // Provider and parser errors may contain parts of the wire.
                throw XmppProtocolFailure()
            } finally {
                password.fill('\u0000')
            }
        }
    }
}

private class LimitedInput(source: InputStream) : FilterInputStream(source) {
    private var remaining = maximumStreamRead
    private var deadline = 0L
    fun renew() {
        remaining = maximumStreamRead
        deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(12)
    }
    override fun read(): Int {
        xmppRequire(remaining-- > 0 && deadline - System.nanoTime() > 0)
        return `in`.read()
    }
    override fun read(buffer: ByteArray, offset: Int, len: Int): Int {
        if (len == 0) return 0
        xmppRequire(remaining > 0 && deadline - System.nanoTime() > 0)
        val count = `in`.read(buffer, offset, minOf(len, remaining))
        if (count > 0) remaining -= count
        return count
    }
}
