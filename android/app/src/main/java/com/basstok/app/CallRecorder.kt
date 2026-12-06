package com.basstok.app

import android.content.Context
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.opengl.GLES20
import com.basstok.app.model.CallMedia
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.suspendCancellableCoroutine
import org.webrtc.EglBase
import org.webrtc.GlRectDrawer
import org.webrtc.VideoFrame
import org.webrtc.VideoFrameDrawer
import org.webrtc.VideoSink
import org.webrtc.audio.JavaAudioDeviceModule

/** One cleanup owner until a fully started recorder reaches its controller. */
internal class CallRecorderStartOwnership(
    private val cleanup: () -> Unit,
) {
    private enum class State { Starting, Controller, Cleaned }

    private val state = AtomicReference(State.Starting)

    fun isStarting(): Boolean = state.get() == State.Starting

    fun transferToController(): Boolean =
        state.compareAndSet(State.Starting, State.Controller)

    fun cleanupBeforeAdmission(): Boolean {
        if (!state.compareAndSet(State.Starting, State.Cleaned)) return false
        runCatching(cleanup)
        return true
    }

    /** Called only by CancellableContinuation when delivery never reached its caller. */
    fun cleanupCancelledDelivery(): Boolean {
        if (!state.compareAndSet(State.Controller, State.Cleaned)) return false
        runCatching(cleanup)
        return true
    }
}

/**
 * Endpoint-local fixed-format recording. WebRTC frames and microphone PCM are
 * encoded on one bounded worker into H.264/AAC MP4 (or AAC-LC M4A).
 */
internal class CallRecorder private constructor(
    private val filesDirectory: File,
    private val media: CallMedia,
    private val sharedContext: EglBase.Context,
    private val file: File,
    private val executor: ExecutorService,
) : VideoSink {
    private enum class Track { Audio, Video }
    private data class PendingSample(
        val track: Track,
        val bytes: ByteArray,
        val presentationTimeUs: Long,
        val flags: Int,
    )

    private data class StartResources(
        val file: File,
        val executor: ExecutorService,
    )

    companion object {
        suspend fun start(
            context: Context,
            media: CallMedia,
            sharedContext: EglBase.Context,
        ): CallRecorder = suspendCancellableCoroutine { continuation ->
            val filesDirectory = context.filesDir
            val recorder = try {
                val resources = createStartResources(filesDirectory, media)
                try {
                    CallRecorder(
                        filesDirectory = filesDirectory,
                        media = media,
                        sharedContext = sharedContext,
                        file = resources.file,
                        executor = resources.executor,
                    )
                } catch (failure: Throwable) {
                    resources.executor.shutdownNow()
                    discardQuarantinedCallRecording(filesDirectory, resources.file)
                    throw failure
                }
            } catch (failure: Throwable) {
                if (continuation.isActive) continuation.resumeWithException(failure)
                return@suspendCancellableCoroutine
            }
            continuation.invokeOnCancellation {
                recorder.startOwnership.cleanupBeforeAdmission()
            }
            if (continuation.isActive) recorder.startBeforeAdmission(continuation)
        }

        private fun createStartResources(
            filesDirectory: File,
            media: CallMedia,
        ): StartResources {
            val directory = pendingCallRecordingDirectory(filesDirectory).also {
                check(it.isDirectory || it.mkdirs()) {
                    localized("The pending recording directory is unavailable.")
                }
            }
            val file = File.createTempFile(
                "basstok-call-",
                if (media == CallMedia.Video) ".mp4" else ".m4a",
                directory,
            )
            return try {
                StartResources(
                    file = file,
                    executor = Executors.newSingleThreadExecutor { runnable ->
                        Thread(runnable, "BasstokCallRecorder").apply {
                            isDaemon = true
                        }
                    },
                )
            } catch (failure: Throwable) {
                discardQuarantinedCallRecording(filesDirectory, file)
                throw failure
            }
        }
    }

    private val accepting = AtomicBoolean(false)
    private val queuedVideoFrames = AtomicInteger(0)
    private val mediaReleased = AtomicBoolean(false)
    private val terminalCleanupScheduled = AtomicBoolean(false)
    private val startOwnership = CallRecorderStartOwnership(
        cleanup = ::scheduleFailedStartCleanup,
    )
    private var egl: EglBase? = null
    private var frameDrawer: VideoFrameDrawer? = null
    private var glDrawer: GlRectDrawer? = null
    private var audioEncoder: MediaCodec? = null
    private var videoEncoder: MediaCodec? = null
    private var videoInputSurface: android.view.Surface? = null
    private var muxer: MediaMuxer? = null
    private var audioTrack = -1
    private var videoTrack = -1
    private var muxerStarted = false
    private var firstVideoTimestampNs: Long? = null
    private var audioFrames = 0L
    private val pendingSamples = mutableListOf<PendingSample>()
    private var pendingBytes = 0

    private fun startBeforeAdmission(
        continuation: CancellableContinuation<CallRecorder>,
    ) {
        val startTask = Runnable {
            try {
                if (!continuation.isActive || !startOwnership.isStarting()) {
                    startOwnership.cleanupBeforeAdmission()
                    return@Runnable
                }
                if (media == CallMedia.Video) {
                    egl = EglBase.create(sharedContext, EglBase.CONFIG_RECORDABLE)
                    frameDrawer = VideoFrameDrawer()
                    glDrawer = GlRectDrawer()
                }
                val audioFormat = MediaFormat.createAudioFormat(
                    MediaFormat.MIMETYPE_AUDIO_AAC, 48_000, 1,
                ).apply {
                    setInteger(
                        MediaFormat.KEY_AAC_PROFILE,
                        MediaCodecInfo.CodecProfileLevel.AACObjectLC,
                    )
                    setInteger(MediaFormat.KEY_BIT_RATE, 96_000)
                    setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16 * 1024)
                }
                audioEncoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
                    .also { it.configure(audioFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE) }

                if (media == CallMedia.Video) {
                    val videoFormat = MediaFormat.createVideoFormat(
                        MediaFormat.MIMETYPE_VIDEO_AVC, 1_280, 720,
                    ).apply {
                        setInteger(
                            MediaFormat.KEY_COLOR_FORMAT,
                            MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
                        )
                        setInteger(MediaFormat.KEY_BIT_RATE, 2_000_000)
                        setInteger(MediaFormat.KEY_FRAME_RATE, 24)
                        setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
                        setInteger(
                            MediaFormat.KEY_PROFILE,
                            MediaCodecInfo.CodecProfileLevel.AVCProfileBaseline,
                        )
                    }
                    videoEncoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
                        .also { encoder ->
                            encoder.configure(videoFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                            videoInputSurface = encoder.createInputSurface()
                            val videoEgl = requireNotNull(egl)
                            videoEgl.createSurface(videoInputSurface)
                            videoEgl.makeCurrent()
                            GLES20.glClearColor(0f, 0f, 0f, 1f)
                        }
                }
                muxer = MediaMuxer(
                    file.absolutePath,
                    MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4,
                )
                audioEncoder!!.start()
                videoEncoder?.start()
                if (!continuation.isActive || !startOwnership.isStarting()) {
                    startOwnership.cleanupBeforeAdmission()
                    return@Runnable
                }
                if (!startOwnership.transferToController()) return@Runnable
                accepting.set(true)
                continuation.resume(this) { _, cancelledRecorder, _ ->
                    cancelledRecorder.startOwnership.cleanupCancelledDelivery()
                }
            } catch (error: Throwable) {
                if (!startOwnership.cleanupBeforeAdmission()) {
                    startOwnership.cleanupCancelledDelivery()
                }
                if (continuation.isActive) {
                    continuation.resumeWithException(error)
                }
            }
        }
        try {
            executor.execute(startTask)
        } catch (failure: RejectedExecutionException) {
            startOwnership.cleanupBeforeAdmission()
            if (continuation.isActive) continuation.resumeWithException(failure)
        }
    }

    fun onAudioSamples(samples: JavaAudioDeviceModule.AudioSamples) {
        if (!accepting.get() || samples.audioFormat != AudioFormat.ENCODING_PCM_16BIT ||
            samples.channelCount != 1 || samples.sampleRate != 48_000
        ) return
        val bytes = samples.data.copyOf()
        try {
            executor.execute { encodeAudio(bytes) }
        } catch (_: RejectedExecutionException) {
            // Teardown won the accepting/submission race; the sample has no owner.
        }
    }

    override fun onFrame(frame: VideoFrame) {
        if (!accepting.get() || media != CallMedia.Video) return
        if (queuedVideoFrames.incrementAndGet() > 2) {
            queuedVideoFrames.decrementAndGet()
            return
        }
        frame.retain()
        try {
            executor.execute {
                try { encodeVideo(frame) }
                finally {
                    frame.release()
                    queuedVideoFrames.decrementAndGet()
                }
            }
        } catch (_: RejectedExecutionException) {
            frame.release()
            queuedVideoFrames.decrementAndGet()
        }
    }

    suspend fun stop(): File = suspendCancellableCoroutine { continuation ->
        accepting.set(false)
        executor.execute {
            try {
                queueAudioEndOfStream()
                videoEncoder?.signalEndOfInputStream()
                drainUntilEnded()
                check(muxerStarted) { localized("Recording contained no playable media.") }
                muxer!!.stop()
                releaseMediaResourcesQuietly()
                check(file.isFile && file.length() > 0) { localized("Recording is empty.") }
                continuation.resume(file)
            } catch (error: Throwable) {
                releaseMediaResourcesQuietly()
                discardRecordingFile()
                continuation.resumeWithException(error)
            } finally {
                executor.shutdown()
            }
        }
    }

    private fun encodeAudio(bytes: ByteArray) {
        val encoder = audioEncoder ?: return
        drain(encoder, Track.Audio)
        var sourceOffset = 0
        while (sourceOffset < bytes.size) {
            val index = encoder.dequeueInputBuffer(0)
            if (index < 0) return
            val input = encoder.getInputBuffer(index) ?: return
            input.clear()
            val count = minOf(input.remaining(), bytes.size - sourceOffset)
            input.put(bytes, sourceOffset, count)
            val presentationTimeUs = audioFrames * 1_000_000L / 48_000L
            audioFrames += count / 2
            encoder.queueInputBuffer(index, 0, count, presentationTimeUs, 0)
            sourceOffset += count
            drain(encoder, Track.Audio)
        }
    }

    private fun encodeVideo(frame: VideoFrame) {
        val encoder = videoEncoder ?: return
        val videoEgl = egl ?: return
        val videoFrameDrawer = frameDrawer ?: return
        val videoGlDrawer = glDrawer ?: return
        val first = firstVideoTimestampNs ?: frame.timestampNs.also {
            firstVideoTimestampNs = it
        }
        val timestampNs = (frame.timestampNs - first).coerceAtLeast(0)
        videoEgl.makeCurrent()
        GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
        videoFrameDrawer.drawFrame(
            frame, videoGlDrawer, null, 0, 0, 1_280, 720,
        )
        videoEgl.swapBuffers(timestampNs)
        drain(encoder, Track.Video)
    }

    private fun drain(encoder: MediaCodec, track: Track, waitUs: Long = 0): Boolean {
        val info = MediaCodec.BufferInfo()
        var ended = false
        while (true) {
            val index = encoder.dequeueOutputBuffer(info, waitUs)
            when {
                index == MediaCodec.INFO_TRY_AGAIN_LATER -> return ended
                index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    val number = muxer!!.addTrack(encoder.outputFormat)
                    if (track == Track.Audio) audioTrack = number else videoTrack = number
                    startMuxerIfReady()
                }
                index >= 0 -> {
                    val output = encoder.getOutputBuffer(index)
                    if (output != null && info.size > 0 &&
                        info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0
                    ) writeOrQueue(track, output, info)
                    ended = info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                    encoder.releaseOutputBuffer(index, false)
                    if (ended) return true
                }
            }
        }
    }

    private fun writeOrQueue(
        track: Track,
        output: ByteBuffer,
        info: MediaCodec.BufferInfo,
    ) {
        output.position(info.offset)
        output.limit(info.offset + info.size)
        if (muxerStarted) {
            muxer!!.writeSampleData(
                if (track == Track.Audio) audioTrack else videoTrack,
                output,
                info,
            )
            return
        }
        check(pendingBytes + info.size <= 8 * 1024 * 1024) {
            localized("Recording encoder startup exceeded its bounded buffer.")
        }
        val bytes = ByteArray(info.size)
        output.get(bytes)
        pendingSamples += PendingSample(track, bytes, info.presentationTimeUs, info.flags)
        pendingBytes += bytes.size
    }

    private fun startMuxerIfReady() {
        if (muxerStarted || audioTrack < 0 ||
            (media == CallMedia.Video && videoTrack < 0)
        ) return
        muxer!!.start()
        muxerStarted = true
        pendingSamples.groupBy(PendingSample::track).values.forEach { samples ->
            samples.sortedBy(PendingSample::presentationTimeUs).forEach { sample ->
                val info = MediaCodec.BufferInfo().apply {
                    set(0, sample.bytes.size, sample.presentationTimeUs, sample.flags)
                }
                muxer!!.writeSampleData(
                    if (sample.track == Track.Audio) audioTrack else videoTrack,
                    ByteBuffer.wrap(sample.bytes),
                    info,
                )
            }
        }
        pendingSamples.clear()
        pendingBytes = 0
    }

    private fun queueAudioEndOfStream() {
        val encoder = audioEncoder ?: return
        repeat(100) {
            drain(encoder, Track.Audio)
            val index = encoder.dequeueInputBuffer(10_000)
            if (index >= 0) {
                val presentationTimeUs = audioFrames * 1_000_000L / 48_000L
                encoder.queueInputBuffer(
                    index, 0, 0, presentationTimeUs, MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                )
                return
            }
        }
        error(localized("Audio encoder did not accept end of stream."))
    }

    private fun drainUntilEnded() {
        var audioEnded = false
        var videoEnded = media != CallMedia.Video
        repeat(500) {
            if (!audioEnded) audioEnded = drain(audioEncoder!!, Track.Audio, 10_000)
            if (!videoEnded) videoEnded = drain(videoEncoder!!, Track.Video, 10_000)
            if (audioEnded && videoEnded) return
        }
        error(localized("Recording encoder did not finish."))
    }

    private fun scheduleFailedStartCleanup() {
        accepting.set(false)
        if (!terminalCleanupScheduled.compareAndSet(false, true)) return
        val cleanup = Runnable {
            try {
                releaseMediaResourcesQuietly()
                discardRecordingFile()
            } finally {
                executor.shutdown()
            }
        }
        try {
            executor.execute(cleanup)
        } catch (_: RejectedExecutionException) {
            cleanup.run()
        }
    }

    private fun discardRecordingFile(): Boolean =
        discardQuarantinedCallRecording(filesDirectory, file)

    private fun releaseMediaResourcesQuietly() {
        if (!mediaReleased.compareAndSet(false, true)) return
        accepting.set(false)
        runCatching { audioEncoder?.stop() }
        runCatching { videoEncoder?.stop() }
        runCatching { audioEncoder?.release() }
        runCatching { videoEncoder?.release() }
        runCatching { videoInputSurface?.release() }
        runCatching { frameDrawer?.release() }
        runCatching { glDrawer?.release() }
        runCatching { egl?.release() }
        runCatching { muxer?.release() }
        audioEncoder = null
        videoEncoder = null
        videoInputSurface = null
        frameDrawer = null
        glDrawer = null
        egl = null
        muxer = null
        pendingSamples.clear()
        pendingBytes = 0
    }
}
