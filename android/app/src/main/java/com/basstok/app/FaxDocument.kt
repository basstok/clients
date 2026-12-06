package com.basstok.app



import android.app.Service
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.*
import com.basstok.app.model.FaxPageInput
import com.basstok.app.model.FaxResolution
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.math.ceil

internal object FaxDocument {
    const val maximumSourceBytes = 20 * 1024 * 1024
    internal const val marker = 0x46415831
    private val gate = Mutex()

    suspend fun prepare(context: Context, uri: Uri): List<FaxPageInput> = withContext(Dispatchers.IO) {
        check(gate.tryLock())
        val directory = File(context.cacheDir, "fax-preparation")
        try {
            check(directory.mkdirs() || directory.isDirectory)
            directory.listFiles()?.forEach { check(it.delete()) }
            val source = File(directory, "source.pdf")
            val rendered = File(directory, "pages")
            withTimeout(60_000) {
                context.contentResolver.openInputStream(uri).use { input ->
                    requireNotNull(input)
                    source.outputStream().use { output ->
                        val buffer = ByteArray(65536)
                        var total = 0
                        while (true) {
                            currentCoroutineContext().ensureActive()
                            val count = input.read(buffer)
                            if (count < 0) break
                            total += count
                            require(total <= maximumSourceBytes)
                            output.write(buffer, 0, count)
                        }
                        require(total > 0)
                    }
                }
                renderIsolated(context.applicationContext, source, rendered)
                require(rendered.length() in 1..(16 * 1024 * 1024 + 256).toLong())
                DataInputStream(rendered.inputStream().buffered()).use { input ->
                    require(input.readInt() == marker)
                    val count = input.readInt()
                    require(count in 1..20)
                    var total = 0
                    val pages = (0 until count).map {
                        currentCoroutineContext().ensureActive()
                        val height = input.readInt()
                        require(height in 1..5000)
                        total += height * 216
                        require(total <= 16 * 1024 * 1024)
                        val pixels = ByteArray(height * 216)
                        input.readFully(pixels)
                        FaxPageInput(1728, height, FaxResolution.fine, pixels)
                    }
                    require(input.readInt() == marker && input.read() == -1)
                    pages
                }
            }
        } finally {
            directory.listFiles()?.forEach { it.delete() }
            gate.unlock()
        }
    }

    private suspend fun renderIsolated(context: Context, source: File, output: File) = withContext(Dispatchers.Main) {
        var bound = false
        var connection: ServiceConnection? = null
        try {
            suspendCancellableCoroutine { continuation ->
                val reply = Messenger(Handler(Looper.getMainLooper()) { message ->
                    if (continuation.isActive) {
                        if (message.what == marker && message.arg1 != android.os.Process.myUid() && message.arg2 == 1) {
                            continuation.resume(Unit)
                        } else continuation.resumeWithException(IllegalArgumentException("PDF preparation failed"))
                    }
                    true
                })
                val owned = object : ServiceConnection {
                    override fun onServiceConnected(name: ComponentName, binder: IBinder) {
                        if (!continuation.isActive) return
                        try {
                            ParcelFileDescriptor.open(source, ParcelFileDescriptor.MODE_READ_ONLY).use { document ->
                                ParcelFileDescriptor.open(output, ParcelFileDescriptor.MODE_WRITE_ONLY or
                                    ParcelFileDescriptor.MODE_CREATE or ParcelFileDescriptor.MODE_TRUNCATE).use { pages ->
                                    val request = Message.obtain(null, marker)
                                    request.replyTo = reply
                                    request.data = Bundle().apply {
                                        putParcelable("document", document)
                                        putParcelable("pages", pages)
                                    }
                                    Messenger(binder).send(request)
                                }
                            }
                        } catch (failure: Exception) {
                            if (continuation.isActive) continuation.resumeWithException(failure)
                        }
                    }
                    override fun onServiceDisconnected(name: ComponentName) {
                        if (continuation.isActive) continuation.resumeWithException(IllegalStateException("PDF renderer stopped"))
                    }
                    override fun onNullBinding(name: ComponentName) = onServiceDisconnected(name)
                    override fun onBindingDied(name: ComponentName) = onServiceDisconnected(name)
                }
                connection = owned
                bound = context.bindService(Intent(context, FaxDocumentService::class.java), owned, Context.BIND_AUTO_CREATE)
                if (!bound) continuation.resumeWithException(IllegalStateException("PDF renderer unavailable"))
            }
        } finally {
            if (bound) connection?.let { context.unbindService(it) }
        }
    }
}

class FaxDocumentService : Service() {
    private var used = false
    private val handler = Handler(Looper.getMainLooper())
    private fun terminate() {
        if (android.os.Process.myUid() != applicationInfo.uid) android.os.Process.killProcess(android.os.Process.myPid())
    }
    private val endpoint = Messenger(Handler(Looper.getMainLooper()) { request ->
        if (used || request.what != FaxDocument.marker || android.os.Process.myUid() == applicationInfo.uid) {
            terminate()
        } else {
            used = true
            val reply = request.replyTo
            @Suppress("DEPRECATION")
            val document = request.data.getParcelable<ParcelFileDescriptor>("document")
            @Suppress("DEPRECATION")
            val pages = request.data.getParcelable<ParcelFileDescriptor>("pages")
            handler.postDelayed({ terminate() }, 60_000)
            Thread({
                var success = false
                try {
                    requireNotNull(document)
                    requireNotNull(pages)
                    require(document.statSize in 1..FaxDocument.maximumSourceBytes.toLong())
                    ParcelFileDescriptor.AutoCloseOutputStream(pages).use { stream ->
                        DataOutputStream(stream).use { output ->
                            PdfRenderer(document).use { renderer ->
                                require(renderer.pageCount in 1..20)
                                output.writeInt(FaxDocument.marker)
                                output.writeInt(renderer.pageCount)
                                var total = 0
                                for (index in 0 until renderer.pageCount) {
                                    renderer.openPage(index).use { page ->
                                        require(page.width in 1..14_400 && page.height in 1..14_400)
                                        val height = ceil(1728.0 * page.height / page.width * 77 / 80.4).toInt()
                                        require(height in 1..5000)
                                        total += height * 216
                                        require(total <= 16 * 1024 * 1024)
                                        val bitmap = Bitmap.createBitmap(1728, height, Bitmap.Config.ARGB_8888)
                                        try {
                                            bitmap.eraseColor(Color.WHITE)
                                            val transform = Matrix().apply { setScale(1728f / page.width, height.toFloat() / page.height) }
                                            page.render(bitmap, null, transform, PdfRenderer.Page.RENDER_MODE_FOR_PRINT)
                                            output.writeInt(height)
                                            val row = IntArray(1728)
                                            val packed = ByteArray(216)
                                            for (rowIndex in 0 until height) {
                                                bitmap.getPixels(row, 0, 1728, 0, rowIndex, 1728, 1)
                                                packed.fill(0)
                                                row.forEachIndexed { column, color ->
                                                    val gray = (Color.red(color) * 299 + Color.green(color) * 587 + Color.blue(color) * 114) / 1000
                                                    if (gray < 128) packed[column / 8] = (packed[column / 8].toInt() or (128 shr (column % 8))).toByte()
                                                }
                                                output.write(packed)
                                            }
                                        } finally { bitmap.recycle() }
                                    }
                                }
                                output.writeInt(FaxDocument.marker)
                            }
                        }
                    }
                    success = true
                } catch (_: Exception) {
                    success = false
                } finally {
                    runCatching { document?.close() }
                    runCatching { pages?.close() }
                    runCatching { reply?.send(Message.obtain(null, FaxDocument.marker, android.os.Process.myUid(), if (success) 1 else 0)) }
                }
            }, "fax-document").start()
        }
        true
    })
    override fun onBind(intent: Intent): IBinder = endpoint.binder
    override fun onUnbind(intent: Intent): Boolean { terminate(); return false }
    override fun onDestroy() { terminate(); super.onDestroy() }
}
