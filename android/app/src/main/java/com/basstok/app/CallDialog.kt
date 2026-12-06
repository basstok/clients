package com.basstok.app







import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.Modifier
import androidx.compose.ui.Alignment
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import com.basstok.app.model.BasstokCall
import com.basstok.app.model.CallMedia
import com.basstok.app.model.CallEndpointState
import com.basstok.app.model.CallParticipant
import com.basstok.app.model.CallRecordingStatus
import com.basstok.app.model.CallSignal
import com.basstok.app.model.CallSignalKind
import com.basstok.app.model.CallStatus
import java.io.File
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.webrtc.AudioSource
import org.webrtc.AudioTrack
import org.webrtc.Camera2Enumerator
import org.webrtc.CameraVideoCapturer
import org.webrtc.DataChannel
import org.webrtc.DefaultVideoDecoderFactory
import org.webrtc.DefaultVideoEncoderFactory
import org.webrtc.EglBase
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RtpReceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.SurfaceTextureHelper
import org.webrtc.SurfaceViewRenderer
import org.webrtc.VideoSource
import org.webrtc.VideoTrack
import org.webrtc.audio.JavaAudioDeviceModule
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

internal sealed interface AndroidCallLaunch {
    data class Start(val chatId: String, val media: CallMedia) : AndroidCallLaunch
    data class Answer(val call: BasstokCall) : AndroidCallLaunch
}

@Composable
internal fun CallDialog(
    launch: AndroidCallLaunch,
    memberId: String,
    model: BasstokViewModel,
    close: () -> Unit,
) {
    val context = LocalContext.current
    val controller = remember(launch, memberId) {
        AndroidCallController(context.applicationContext, model, memberId, close)
    }
    var permissionAction by remember { mutableStateOf<(() -> Unit)?>(null) }
    val permissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) { result ->
        if (result.values.all { it }) permissionAction?.invoke()
        else controller.permissionDenied()
        permissionAction = null
    }
    val requestMediaPermission: (CallMedia, () -> Unit) -> Unit = { media, action ->
        val permissions = buildList {
            add(Manifest.permission.RECORD_AUDIO)
            if (media == CallMedia.Video) add(Manifest.permission.CAMERA)
        }
        if (permissions.all {
                ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED
            }
        ) action() else {
            permissionAction = action
            permissionLauncher.launch(permissions.toTypedArray())
        }
    }

    LaunchedEffect(controller) {
        when (launch) {
            is AndroidCallLaunch.Answer -> controller.showIncoming(launch.call)
            is AndroidCallLaunch.Start -> requestMediaPermission(launch.media) {
                controller.scope.launch { controller.start(launch.chatId, launch.media) }
            }
        }
    }
    DisposableEffect(controller) {
        onDispose { controller.closeWithoutWaiting() }
    }

    val portraitHeight = (LocalConfiguration.current.screenHeightDp * 0.35f).dp.coerceIn(120.dp, 320.dp)
    val media = controller.call?.media ?: when (launch) {
        is AndroidCallLaunch.Start -> launch.media
        is AndroidCallLaunch.Answer -> launch.call.media
    }
    AlertDialog(
        onDismissRequest = {},
        icon = {
            Icon(
                if (media == CallMedia.Audio) painterResource(R.drawable.ms_call)
                else painterResource(R.drawable.ms_videocam),
                null,
                modifier = Modifier.size(if (controller.incoming) 40.dp else 24.dp)
                    .testTag("call-media-${controller.call?.media?.wire ?: "pending"}"),
            )
        },
        title = {
            Text(if (media == CallMedia.Video) localized("Video call") else localized("Audio call"))
        },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(20.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                if (controller.incoming) {
                    val caller = controller.call?.participants?.firstOrNull { it.memberId == controller.call?.startedByMemberId }
                    BoxWithConstraints(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
                        MemberAvatar(caller?.displayName ?: localized("Member"), caller?.memberId, model, minOf(maxWidth, portraitHeight))
                    }
                }
                Text(controller.status, style = if (controller.incoming) MaterialTheme.typography.headlineSmall else MaterialTheme.typography.bodyLarge)
                if (!controller.incoming) {
                    ParticipantGrid(controller, model)
                    CallMediaControls(
                        microphoneEnabled = controller.microphoneEnabled,
                        cameraEnabled = controller.cameraEnabled,
                        showCamera = controller.call?.media == CallMedia.Video,
                        toggleMicrophone = controller::toggleMicrophone,
                        toggleCamera = controller::toggleCamera,
                    )
                    RecordingControls(controller)
                }
                Text(
                    localized("Audio and video travel directly between participants. Basstok does not carry them."),
                    style = MaterialTheme.typography.bodySmall,
                )
            }
        },
        confirmButton = {
            if (controller.incoming) Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                OutlinedButton(onClick = { controller.scope.launch { controller.leave() } }, modifier = Modifier.weight(1f).heightIn(min = 56.dp)) { Text(localized("Decline")) }
                Button(onClick = {
                    controller.call?.let { call -> requestMediaPermission(call.media) { controller.scope.launch { controller.answer() } } }
                }, modifier = Modifier.weight(1f).heightIn(min = 56.dp)) { Text(localized("Answer")) }
            } else TextButton(onClick = { controller.scope.launch { controller.leave() } }) {
                Text(localized("Leave"))
            }
        },
    )
}

// The media controls are toggles, not list filters. Material owns their state,
// shape, accessibility and motion; the existing call controller owns permission
// and media changes.
@Composable
internal fun CallMediaControls(
    microphoneEnabled: Boolean,
    cameraEnabled: Boolean,
    showCamera: Boolean,
    toggleMicrophone: () -> Unit,
    toggleCamera: () -> Unit,
) {
    FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        ToggleButton(checked = microphoneEnabled, onCheckedChange = { toggleMicrophone() }, icon = {
            Icon(painterResource(if (microphoneEnabled) R.drawable.ms_mic else R.drawable.ms_mic_off), null)
        }) { Text(localized(if (microphoneEnabled) "Mute" else "Unmute")) }
        if (showCamera) ToggleButton(checked = cameraEnabled, onCheckedChange = { toggleCamera() }, icon = {
            Icon(painterResource(if (cameraEnabled) R.drawable.ms_videocam else R.drawable.ms_videocam_off), null)
        }) { Text(localized(if (cameraEnabled) "Stop camera" else "Start camera")) }
    }
}

@Composable
private fun ParticipantGrid(controller: AndroidCallController, model: BasstokViewModel) {
    val participants = controller.call?.participants.orEmpty()
    LazyVerticalGrid(
        columns = GridCells.Adaptive(112.dp),
        modifier = Modifier.fillMaxWidth().heightIn(min = 150.dp, max = 340.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        items(participants, key = CallParticipant::memberId) { participant ->
            val track = if (participant.memberId == controller.memberId)
                controller.localVideo else controller.remoteVideos[participant.memberId]
            if (track != null) CallVideo(
                track, controller.eglContext,
                mirror = participant.memberId == controller.memberId,
            ) else Column(
                Modifier.fillMaxWidth().heightIn(min = 150.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                MemberAvatar(participant.displayName, participant.memberId, model, 80.dp)
                Text(if (participant.memberId == controller.memberId) localized("You") else participant.displayName)
                if (!participant.joined) Text(localized("Invited"), style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
    }
}

@Composable
private fun RecordingControls(controller: AndroidCallController) {
    if (controller.hasPendingRecording) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                localized("Your recording is kept on this device until it is saved."),
                style = MaterialTheme.typography.bodySmall,
            )
            OutlinedButton(
                enabled = !controller.savingRecording,
                onClick = {
                    controller.scope.launch { controller.retryPendingRecording() }
                },
            ) {
                Text(if (controller.savingRecording) localized("Saving…") else localized("Retry saving"))
            }
        }
    } else when (controller.call?.recordingStatus) {
        CallRecordingStatus.Off -> OutlinedButton(
            onClick = { controller.scope.launch { controller.recordingConsent(true) } },
        ) {
            Icon(painterResource(R.drawable.ms_radio_button_checked), null)
            Text(localized("Record call"))
        }
        CallRecordingStatus.AwaitingConsent -> if (controller.hasConsented) {
            Text(localized("Waiting for everyone to agree"), style = MaterialTheme.typography.bodySmall)
        } else Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                localized("A participant wants to record this call. Recording starts only if everyone agrees."),
                style = MaterialTheme.typography.bodySmall,
            )
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                TextButton(onClick = {
                    controller.scope.launch { controller.recordingConsent(false) }
                }) { Text(localized("Decline")) }
                Button(onClick = {
                    controller.scope.launch { controller.recordingConsent(true) }
                }) { Text(localized("Allow recording")) }
            }
        }
        CallRecordingStatus.Recording -> OutlinedButton(
            onClick = { controller.scope.launch { controller.recordingConsent(false) } },
        ) {
            Icon(painterResource(R.drawable.ms_stop_circle_filled), null)
            Text(localized("Stop recording"))
        }
        CallRecordingStatus.Declined -> Text(
            localized("Recording is off"), style = MaterialTheme.typography.bodySmall,
        )
        null -> Unit
    }
}

@Composable
private fun CallVideo(track: VideoTrack, eglContext: EglBase.Context, mirror: Boolean) {
    val context = LocalContext.current
    val renderer = remember(track, eglContext) {
        SurfaceViewRenderer(context).also {
            it.init(eglContext, null)
            it.setMirror(mirror)
            it.setEnableHardwareScaler(true)
            track.addSink(it)
        }
    }
    DisposableEffect(renderer, track) {
        onDispose {
            track.removeSink(renderer)
            renderer.release()
        }
    }
    AndroidView(
        factory = { renderer },
        modifier = Modifier.fillMaxWidth().heightIn(min = 120.dp, max = 240.dp),
    )
}

internal class AndroidCallController(
    private val context: Context,
    private val model: BasstokViewModel,
    internal val memberId: String,
    private val closed: () -> Unit,
) {
    private data class PendingRecording(
        val call: BasstokCall,
        val assetId: String,
        val file: File,
    )

    private val ownerJob = SupervisorJob()
    internal val scope = CoroutineScope(ownerJob + Dispatchers.Main.immediate)
    var call by mutableStateOf<BasstokCall?>(null)
        private set
    var status by mutableStateOf(localized("Preparing call…"))
        private set
    var microphoneEnabled by mutableStateOf(true)
        private set
    var cameraEnabled by mutableStateOf(false)
        private set
    var hasPendingRecording by mutableStateOf(false)
        private set
    var savingRecording by mutableStateOf(false)
        private set
    var localVideo by mutableStateOf<VideoTrack?>(null)
        private set
    val remoteVideos = mutableStateMapOf<String, VideoTrack>()
    val eglContext: EglBase.Context get() = runtime.eglBase.eglBaseContext
    val incoming: Boolean get() = call?.participants?.firstOrNull {
        it.memberId == memberId
    }?.joined == false
    val hasConsented: Boolean get() = call?.recordingConsentedMemberIds?.contains(memberId) == true

    private var recorder: CallRecorder? = null
    private var pendingRecording: PendingRecording? = null
    private fun createRuntimeOwner() = lazy {
        AndroidWebRtcRuntime(context) { samples -> recorder?.onAudioSamples(samples) }
    }
    private var runtimeOwner = createRuntimeOwner()
    private val runtime get(): AndroidWebRtcRuntime {
        checkNotNull(audioLease)
        return runtimeOwner.value
    }
    private val constraints = MediaConstraints()
    private val peers = mutableMapOf<String, PeerConnection>()
    private val pendingCandidates = mutableMapOf<String, MutableList<IceCandidate>>()
    private val sentOffers = mutableSetOf<String>()
    private val processedSignals = mutableSetOf<String>()
    private val updateMutex = Mutex()
    private val recordingMutex = Mutex()
    private var audioSource: AudioSource? = null
    private var audioTrack: AudioTrack? = null
    private var videoSource: VideoSource? = null
    private var videoTrack: VideoTrack? = null
    private var cameraCapturer: CameraVideoCapturer? = null
    private var textureHelper: SurfaceTextureHelper? = null
    private var outboundKbps = 128
    private var eventJob: Job? = null
    private var refreshJob: Job? = null
    private var recordingLimitJob: Job? = null
    private var leaving = false
    private var audioLease: CallAudioOwnership.Lease? = null

    suspend fun showIncoming(value: BasstokCall) {
        call = value
        status = localized("{0} is calling.", callerName(value))
        observe()
    }

    suspend fun start(chatId: String, media: CallMedia) {
        try {
            prepareLocalMedia(media)
            outboundKbps = availableOutboundKbps(media)
            apply(model.startCall(chatId, media, outboundKbps))
            observe()
        } catch (error: Throwable) {
            status = error.message ?: localized("The call could not start.")
            dispose()
        }
    }

    suspend fun answer() {
        val current = call ?: return
        try {
            prepareLocalMedia(current.media)
            outboundKbps = availableOutboundKbps(current.media)
            apply(model.joinCall(current, outboundKbps))
        } catch (error: Throwable) {
            status = error.message ?: localized("The call could not connect.")
            dispose()
        }
    }

    fun permissionDenied() {
        status = if (call?.media == CallMedia.Video) localized("Allow microphone and camera access to join.")
            else localized("Allow microphone access to join.")
    }

    fun toggleMicrophone() {
        microphoneEnabled = !microphoneEnabled
        audioTrack?.setEnabled(microphoneEnabled)
    }

    fun toggleCamera() {
        cameraEnabled = !cameraEnabled
        videoTrack?.setEnabled(cameraEnabled)
    }

    suspend fun recordingConsent(accepted: Boolean) {
        val current = call ?: return
        try { apply(model.setCallRecordingConsent(current, accepted)) }
        catch (error: Throwable) { status = error.message ?: localized("Recording could not be updated.") }
    }

    suspend fun leave() {
        if (leaving) return
        leaving = true
        eventJob?.cancel()
        refreshJob?.cancel()
        recordingLimitJob?.cancel()
        val current = call
        try {
            if (current != null) {
                finishRecording(current)
                try {
                    model.leaveCall(current)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Throwable) {
                    // Local teardown remains authoritative when leave delivery fails.
                }
            }
        } finally {
            withContext(NonCancellable) {
                runCatching { discardPendingRecording() }
            }
            dispose()
            call = null
            closed()
            ownerJob.cancel()
        }
    }

    fun closeWithoutWaiting() {
        if (!leaving) scope.launch { leave() }
    }

    private fun observe() {
        eventJob?.cancel()
        eventJob = scope.launch {
            while (isActive) {
                try { model.observeCallEvents(memberId) { refresh() } }
                catch (_: CancellationException) { return@launch }
                catch (_: Throwable) { delay(3_000) }
            }
        }
        refreshJob?.cancel()
        refreshJob = scope.launch {
            while (isActive) {
                delay(3_000)
                refresh()
            }
        }
    }

    private suspend fun refresh() {
        val current = call ?: return
        try { apply(model.call(current)) }
        catch (_: Throwable) {
            status = localized("Call ended.")
            leave()
        }
    }

    private suspend fun apply(next: BasstokCall) = updateMutex.withLock {
        val previous = call
        val previousRecording = previous?.recordingStatus
        call = next
        if (next.status in setOf(CallStatus.Ended, CallStatus.Interrupted) || next.endpointState == CallEndpointState.other_session) {
            scope.launch { leave() }
            return@withLock
        }
        val self = next.participants.firstOrNull { it.memberId == memberId }
        if (self?.joined != true) {
            status = localized("{0} is calling.", callerName(next))
            return@withLock
        }
        val remotes = next.participants.filter { it.joined && it.memberId != memberId }
        val remoteIds = remotes.mapTo(mutableSetOf(), CallParticipant::memberId)
        peers.keys.toList().filter { id ->
            id !in remoteIds || previous?.participants?.singleOrNull { it.memberId == id }?.endpointId !=
                remotes.singleOrNull { it.memberId == id }?.endpointId
        }.forEach { id ->
            peers.remove(id)?.let { it.close(); it.dispose() }
            pendingCandidates.remove(id)
            sentOffers.remove(id)
            remoteVideos.remove(id)
        }
        for (remote in remotes) {
            val peer = peer(remote)
            if (memberId < remote.memberId && sentOffers.add(remote.memberId)) {
                try { sendOffer(next, remote, peer) }
                catch (error: Throwable) {
                    sentOffers.remove(remote.memberId)
                    throw error
                }
            }
        }
        for (signal in next.signals.sortedBy(CallSignal::sequence)) {
            if (processedSignals.add(signal.id)) try { applySignal(next, signal) }
            catch (error: Throwable) {
                processedSignals.remove(signal.id)
                throw error
            }
        }
        applyBandwidthLimit()
        status = if (next.status == CallStatus.Live) localized("Connected") else localized("Calling…")
        if (next.recordingStatus == CallRecordingStatus.Recording &&
            previousRecording != CallRecordingStatus.Recording
        ) startRecording(next)
        else if (previousRecording == CallRecordingStatus.Recording &&
            next.recordingStatus != CallRecordingStatus.Recording
        ) finishRecording(next)
    }

    private fun peer(participant: CallParticipant): PeerConnection {
        peers[participant.memberId]?.let { return it }
        val configuration = PeerConnection.RTCConfiguration(
            listOf(
                PeerConnection.IceServer.builder("stun:stun.cloudflare.com:3478")
                    .createIceServer(),
            ),
        ).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY
        }
        val observer = CallPeerObserver(participant)
        val created = checkNotNull(
            runtime.factory.createPeerConnection(configuration, constraints, observer),
        )
        audioTrack?.let { created.addTrack(it, listOf("basstok")) }
        videoTrack?.let { created.addTrack(it, listOf("basstok")) }
        peers[participant.memberId] = created
        return created
    }

    private suspend fun sendOffer(current: BasstokCall, member: CallParticipant, peer: PeerConnection) {
        val description = createDescription(peer, offer = true)
        setDescription(peer, description, local = true)
        model.signalCall(
            current, CallSignalKind.Offer, member,
            sessionDescription = description.description,
        )
    }

    private suspend fun applySignal(current: BasstokCall, signal: CallSignal) {
        if (signal.fromMemberId == memberId || signal.toMemberId != memberId ||
            current.participants.singleOrNull { it.memberId == memberId }?.endpointId != signal.toEndpointId) return
        val participant = call?.participants?.firstOrNull {
            it.memberId == signal.fromMemberId && it.joined && it.endpointId == signal.fromEndpointId
        } ?: return
        val peer = peer(participant)
        when (signal.kind) {
            CallSignalKind.Offer -> {
                setDescription(
                    peer,
                    SessionDescription(
                        SessionDescription.Type.OFFER,
                        requireNotNull(signal.sessionDescription),
                    ),
                    local = false,
                )
                addPendingCandidates(participant.memberId, peer)
                val answer = createDescription(peer, offer = false)
                setDescription(peer, answer, local = true)
                model.signalCall(
                    current, CallSignalKind.Answer, participant,
                    sessionDescription = answer.description,
                )
            }
            CallSignalKind.Answer -> {
                setDescription(
                    peer,
                    SessionDescription(
                        SessionDescription.Type.ANSWER,
                        requireNotNull(signal.sessionDescription),
                    ),
                    local = false,
                )
                addPendingCandidates(participant.memberId, peer)
            }
            CallSignalKind.IceCandidate -> {
                val candidate = IceCandidate(
                    signal.sdpMid,
                    requireNotNull(signal.sdpMLineIndex),
                    requireNotNull(signal.candidate),
                )
                if (peer.remoteDescription == null)
                    pendingCandidates.getOrPut(participant.memberId, ::mutableListOf).add(candidate)
                else check(peer.addIceCandidate(candidate))
            }
        }
    }

    private fun addPendingCandidates(member: String, peer: PeerConnection) {
        pendingCandidates.remove(member).orEmpty().forEach { check(peer.addIceCandidate(it)) }
    }

    private suspend fun prepareLocalMedia(media: CallMedia) {
        if (audioTrack != null) return
        check(!leaving)
        if (audioLease == null) audioLease = CallAudioOwnership.acquire()
        // Receiving an invitation needs no media runtime. Load the native
        // library off the UI thread only after the Member chooses to join.
        withContext(Dispatchers.IO) { AndroidWebRtcRuntime.initialize(context) }
        check(!leaving)
        val newAudioSource = runtime.factory.createAudioSource(constraints)
        audioSource = newAudioSource
        audioTrack = runtime.factory.createAudioTrack("audio", newAudioSource).also {
            it.setEnabled(true)
        }
        microphoneEnabled = true
        if (media == CallMedia.Video) {
            val enumerator = Camera2Enumerator(context)
            val camera = enumerator.deviceNames.firstOrNull(enumerator::isFrontFacing)
                ?: enumerator.deviceNames.firstOrNull()
                ?: error(localized("No camera is available."))
            cameraCapturer = checkNotNull(enumerator.createCapturer(camera, null))
            val newTextureHelper = SurfaceTextureHelper.create(
                "BasstokCallCamera", runtime.eglBase.eglBaseContext,
            )
            textureHelper = newTextureHelper
            val newVideoSource = runtime.factory.createVideoSource(false)
            videoSource = newVideoSource
            cameraCapturer!!.initialize(
                newTextureHelper, context, newVideoSource.capturerObserver,
            )
            cameraCapturer!!.startCapture(1_280, 720, 24)
            videoTrack = runtime.factory.createVideoTrack("video", newVideoSource).also {
                it.setEnabled(true)
                localVideo = it
            }
            cameraEnabled = true
        }
    }

    private fun availableOutboundKbps(media: CallMedia): Int {
        if (media == CallMedia.Audio) return 128
        val manager = context.getSystemService(android.net.ConnectivityManager::class.java)
        val capabilities = manager.getNetworkCapabilities(manager.activeNetwork)
        val reported = capabilities?.linkUpstreamBandwidthKbps ?: 0
        return if (reported > 0) (reported / 2).coerceIn(800, 4_000) else 1_600
    }

    private fun applyBandwidthLimit() {
        if (peers.isEmpty()) return
        val perPeer = outboundKbps * 1_000 / peers.size
        peers.values.forEach { peer ->
            peer.setBitrate(null, null, perPeer)
            peer.senders.forEach { sender ->
                val parameters = sender.parameters
                parameters.encodings.forEach { encoding ->
                    encoding.maxBitrateBps = if (sender.track()?.kind() == "audio")
                        minOf(48_000, perPeer) else maxOf(64_000, perPeer - 48_000)
                }
                sender.setParameters(parameters)
            }
        }
    }

    private suspend fun startRecording(current: BasstokCall) {
        if (pendingRecording != null) {
            runCatching { model.setCallRecordingConsent(current, false) }
            status = localized("Save the previous recording before recording again.")
            return
        }
        try {
            val next = CallRecorder.start(
                context,
                current.media,
                runtime.eglBase.eglBaseContext,
            )
            recorder = next
            if (current.media == CallMedia.Video) videoTrack?.addSink(next)
            status = localized("Recording")
            recordingLimitJob?.cancel()
            recordingLimitJob = scope.launch {
                delay(30 * 60 * 1_000L)
                val activeCall = call
                if (activeCall?.recordingStatus == CallRecordingStatus.Recording) {
                    runCatching {
                        apply(model.setCallRecordingConsent(activeCall, false))
                    }.onFailure { status = localized("Recording limit reached; stopping…") }
                }
            }
        } catch (_: Throwable) {
            runCatching { model.setCallRecordingConsent(current, false) }
            status = localized("Recording could not start.")
        }
    }

    private suspend fun finishRecording(current: BasstokCall) = recordingMutex.withLock {
        val active = recorder
        if (active != null) {
            recorder = null
            recordingLimitJob?.cancel()
            recordingLimitJob = null
            videoTrack?.removeSink(active)
            try {
                status = localized("Saving recording…")
                // Bounded terminal completion adopts the file before returning
                // to a possibly-cancelled controller job. Network upload stays
                // in the ordinary cancellable context below.
                withContext(NonCancellable) {
                    val file = active.stop()
                    pendingRecording = PendingRecording(
                        call = current,
                        assetId = UUID.randomUUID().toString(),
                        file = file,
                    )
                    hasPendingRecording = true
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Throwable) {
                status = localized("The recording could not be saved.")
            }
        }
        if (pendingRecording != null) savePendingRecordingLocked()
    }

    internal suspend fun retryPendingRecording() {
        if (!savingRecording) savePendingRecording()
    }

    private suspend fun savePendingRecording() = recordingMutex.withLock {
        savePendingRecordingLocked()
    }

    private suspend fun savePendingRecordingLocked() {
        val pending = pendingRecording ?: return
        savingRecording = true
        status = localized("Saving recording…")
        try {
            model.uploadCallRecording(pending.call, pending.file, pending.assetId)
            // A committed upload must never retain an upload-eligible retry.
            // Failed deletion leaves the file only in the cleanup quarantine,
            // which no controller can adopt or upload again.
            model.discardPendingCallRecording(pending.file)
            pendingRecording = null
            hasPendingRecording = false
            status = localized("Recording saved.")
        } catch (cancelled: CancellationException) {
            status = localized("The recording is waiting to be saved.")
            throw cancelled
        } catch (_: Throwable) {
            status = localized("The recording could not be saved.")
        } finally {
            savingRecording = false
        }
    }

    private suspend fun discardPendingRecording() = recordingMutex.withLock {
        val pending = pendingRecording ?: return@withLock
        model.discardPendingCallRecording(pending.file)
        pendingRecording = null
        hasPendingRecording = false
    }

    private fun stopLocalMedia() {
        runCatching { cameraCapturer?.stopCapture() }
        runCatching { cameraCapturer?.dispose() }
        runCatching { textureHelper?.dispose() }
        videoTrack?.dispose()
        videoSource?.dispose()
        audioTrack?.dispose()
        audioSource?.dispose()
        cameraCapturer = null
        textureHelper = null
        videoTrack = null
        videoSource = null
        audioTrack = null
        audioSource = null
        localVideo = null
    }

    private fun dispose() {
        peers.values.forEach { it.close(); it.dispose() }
        peers.clear()
        remoteVideos.clear()
        stopLocalMedia()
        if (runtimeOwner.isInitialized()) runtime.dispose()
        runtimeOwner = createRuntimeOwner()
        audioLease?.close()
        audioLease = null
    }

    private fun callerName(value: BasstokCall): String = value.participants
        .firstOrNull { it.memberId == value.startedByMemberId }?.displayName ?: "A member"

    private suspend fun createDescription(
        peer: PeerConnection,
        offer: Boolean,
    ): SessionDescription = suspendCancellableCoroutine { continuation ->
        val observer = object : SdpObserver {
            override fun onCreateSuccess(description: SessionDescription) = continuation.resume(description)
            override fun onCreateFailure(error: String) = continuation.resumeWithException(IllegalStateException(error))
            override fun onSetSuccess() = Unit
            override fun onSetFailure(error: String) = Unit
        }
        if (offer) peer.createOffer(observer, constraints) else peer.createAnswer(observer, constraints)
    }

    private suspend fun setDescription(
        peer: PeerConnection,
        description: SessionDescription,
        local: Boolean,
    ) = suspendCancellableCoroutine { continuation ->
        val observer = object : SdpObserver {
            override fun onCreateSuccess(description: SessionDescription) = Unit
            override fun onCreateFailure(error: String) = Unit
            override fun onSetSuccess() = continuation.resume(Unit)
            override fun onSetFailure(error: String) =
                continuation.resumeWithException(IllegalStateException(error))
        }
        if (local) peer.setLocalDescription(observer, description)
        else peer.setRemoteDescription(observer, description)
    }

    private inner class CallPeerObserver(private val remote: CallParticipant) : PeerConnection.Observer {
        private val remoteMemberId get() = remote.memberId
        override fun onIceCandidate(candidate: IceCandidate) {
            scope.launch {
                val current = call ?: return@launch
                if (current.participants.none { it.memberId == remote.memberId && it.endpointId == remote.endpointId }) return@launch
                runCatching {
                    model.signalCall(
                        current, CallSignalKind.IceCandidate, remote,
                        candidate = candidate.sdp, sdpMid = candidate.sdpMid,
                        sdpMLineIndex = candidate.sdpMLineIndex,
                    )
                }.onFailure { status = localized("Reconnecting…") }
            }
        }
        override fun onAddTrack(receiver: RtpReceiver, mediaStreams: Array<out MediaStream>) {
            val track = receiver.track() as? VideoTrack ?: return
            scope.launch(Dispatchers.Main.immediate) { remoteVideos[remoteMemberId] = track }
        }
        override fun onConnectionChange(newState: PeerConnection.PeerConnectionState) {
            if (newState == PeerConnection.PeerConnectionState.FAILED)
                scope.launch(Dispatchers.Main.immediate) { status = localized("A participant could not connect.") }
        }
        override fun onSignalingChange(state: PeerConnection.SignalingState) = Unit
        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) = Unit
        override fun onIceConnectionReceivingChange(receiving: Boolean) = Unit
        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) = Unit
        override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>) = Unit
        override fun onAddStream(stream: MediaStream) = Unit
        override fun onRemoveStream(stream: MediaStream) = Unit
        override fun onDataChannel(channel: DataChannel) = Unit
        override fun onRenegotiationNeeded() = Unit
    }
}

private class AndroidWebRtcRuntime(
    context: Context,
    audioSamples: (JavaAudioDeviceModule.AudioSamples) -> Unit,
) {
    val eglBase: EglBase = EglBase.create()
    private val audioDevice: JavaAudioDeviceModule
    val factory: PeerConnectionFactory

    init {
        initialize(context)
        audioDevice = JavaAudioDeviceModule.builder(context)
            .setUseStereoInput(false)
            .setUseStereoOutput(false)
            .setSamplesReadyCallback(audioSamples)
            .createAudioDeviceModule()
        factory = PeerConnectionFactory.builder()
            .setAudioDeviceModule(audioDevice)
            .setVideoEncoderFactory(
                DefaultVideoEncoderFactory(eglBase.eglBaseContext, true, true),
            )
            .setVideoDecoderFactory(DefaultVideoDecoderFactory(eglBase.eglBaseContext))
            .createPeerConnectionFactory()
    }

    fun dispose() {
        factory.dispose()
        audioDevice.release()
        eglBase.release()
    }

    companion object {
        @Volatile private var initialized = false

        fun initialize(context: Context) {
            if (initialized) return
            synchronized(this) {
                if (initialized) return
                PeerConnectionFactory.initialize(
                    PeerConnectionFactory.InitializationOptions.builder(context)
                        .setEnableInternalTracer(false)
                        .createInitializationOptions(),
                )
                initialized = true
            }
        }
    }
}
