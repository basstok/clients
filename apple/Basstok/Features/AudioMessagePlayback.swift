import AVFoundation
import SwiftUI
import UIKit

// Disposable presentation derived from the exact authorized Asset, never a
// recording-purpose tag or retained copy of Chat history.
struct AudioMessageWaveform: Equatable, Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    static let maximumDuration: Double = 600
    let duration: Double
    let peaks: [Float]

    static func recording(duration: Double, levels: [Float]) -> Self {
        let count = min(48, levels.count)
        var peaks = [Float](repeating: 0, count: count)
        for (index, level) in levels.enumerated() where count > 0 {
            let bin = min(count - 1, index * count / levels.count)
            if level.isFinite { peaks[bin] = max(peaks[bin], min(1, max(0, level))) }
        }
        return Self(duration: min(maximumDuration, max(0, duration)), peaks: peaks)
    }

    // Restored outbox files have no resident capture meter.
    static func fileDuration(_ url: URL) throws -> Double {
        try Task.checkCancellation()
        guard url.isFileURL,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let bytes = attributes[.size] as? NSNumber,
              bytes.intValue > 0, bytes.intValue <= maximumBytes else { throw BasstokTransportError.invalidResponse }
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        guard duration.isFinite, duration > 0, duration <= maximumDuration else {
            throw BasstokTransportError.invalidResponse
        }
        return duration
    }

    static func file(_ url: URL) throws -> Self {
        _ = try fileDuration(url)
        return try decode(Data(contentsOf: url))
    }

    static func decode(_ bytes: Data) throws -> Self {
        try Task.checkCancellation()
        guard !bytes.isEmpty, bytes.count <= maximumBytes else { throw BasstokTransportError.payloadTooLarge }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Audio")
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let duration = Double(file.length) / format.sampleRate
        guard file.length > 0, (8_000...96_000).contains(format.sampleRate),
              (1...2).contains(format.channelCount), duration.isFinite,
              duration > 0, duration <= maximumDuration,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw BasstokTransportError.invalidResponse
        }
        let binCount = min(48, Int(file.length))
        var peaks = [Float](repeating: 0, count: binCount)
        var position: AVAudioFramePosition = 0
        while position < file.length {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(4096, file.length - position))
            try file.read(into: buffer, frameCount: count)
            guard buffer.frameLength == count, let channels = buffer.floatChannelData else {
                throw BasstokTransportError.invalidResponse
            }
            for frame in 0..<Int(count) {
                let bin = min(binCount - 1, Int((position + Int64(frame)) * Int64(binCount) / file.length))
                for channel in 0..<Int(format.channelCount) {
                    let sample = channels[channel][frame]
                    guard sample.isFinite else { throw BasstokTransportError.invalidResponse }
                    peaks[bin] = max(peaks[bin], min(1, abs(sample)))
                }
            }
            position += Int64(count)
        }
        return Self(duration: duration, peaks: peaks)
    }
}

// The same measured waveform is used by Messages capture, review and playback.
// An unknown waveform is a quiet baseline, never invented sample amplitudes.
private struct MessageAudioWaveform: View {
    let peaks: [Float]
    var progress: Double = 0
    var color: Color = .primary
    var live = false

    var body: some View {
        Canvas { context, size in
            // Live capture adds nearby samples at a steady spacing. Stretching
            // the first few samples across the input makes each update jump.
            // A finalized clip instead maps its complete duration to the width.
            let count = live ? min(peaks.count, max(1, Int(size.width / 4))) : peaks.count
            let step = live ? CGFloat(4) : size.width / CGFloat(max(1, count))
            // Recorder levels already use full-scale 0...1 amplitudes. A new
            // louder sample must not resize bars already drawn during capture.
            let maximum: Float = live ? 1 : (peaks.max() ?? 0)
            var played = Path()
            var remaining = Path()
            for (index, peak) in peaks.suffix(count).enumerated() {
                let level = maximum > 0 ? min(1, max(0, peak / maximum)) : 0
                let height = max(2, CGFloat(level) * size.height)
                let rect = CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2,
                    width: max(1, min(2, step * 0.5)), height: height)
                if progress > 0 && Double(index) / Double(count) > progress {
                    remaining.addRoundedRect(in: rect, cornerSize: CGSize(width: 1, height: 1))
                } else {
                    played.addRoundedRect(in: rect, cornerSize: CGSize(width: 1, height: 1))
                }
            }
            // One fill per color, rather than a draw call for every measured
            // bar in every audio row entering the scrolling viewport.
            if !played.isEmpty { context.fill(played, with: .color(color)) }
            if !remaining.isEmpty { context.fill(remaining, with: .color(color.opacity(0.45))) }
            if peaks.isEmpty {
                var line = Path()
                line.move(to: CGPoint(x: 0, y: size.height / 2))
                line.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                context.stroke(line, with: .color(color.opacity(0.45)),
                    style: StrokeStyle(lineWidth: 2, dash: [1, 3]))
            }
        }
        .frame(height: 30)
    }
}

// UIKit decides direction before recognition, so a vertical touch remains the
// ordinary parent ScrollView pan. No scrolling or position correction is owned here.
@MainActor private struct MessageAudioScrubber: UIViewRepresentable {
    let enabled: Bool
    let seek: (Double, Bool) -> Void
    let cancelled: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(seek: seek, cancelled: cancelled) }
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        view.addGestureRecognizer(pan)
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        view.isUserInteractionEnabled = enabled
        context.coordinator.seek = seek
        context.coordinator.cancelled = cancelled
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var seek: (Double, Bool) -> Void
        var cancelled: () -> Void
        init(seek: @escaping (Double, Bool) -> Void, cancelled: @escaping () -> Void) {
            self.seek = seek; self.cancelled = cancelled
        }
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer, let view = pan.view else { return false }
            let velocity = pan.velocity(in: view)
            return abs(velocity.x) > abs(velocity.y)
        }
        @objc func pan(_ recognizer: UIPanGestureRecognizer) {
            guard let view = recognizer.view, view.bounds.width > 0 else { return }
            switch recognizer.state {
            case .began, .changed, .ended:
                let position = min(1, max(0, recognizer.location(in: view).x / view.bounds.width))
                seek(Double(position), recognizer.state == .ended)
            case .cancelled, .failed: cancelled()
            default: break
            }
        }
    }
}

private func messageAudioTime(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "—:——" }
    let seconds = Int(min(Double(Int.max / 2), max(0, value)).rounded(.down))
    return "\(seconds / 60):" + String(format: "%02d", seconds % 60)
}

private struct MessageAudioBubble: Shape {
    let outgoing: Bool

    func path(in rect: CGRect) -> Path {
        let width = rect.width, height = rect.height
        var path = Path()
        path.move(to: CGPoint(x: 20, y: 0))
        path.addLine(to: CGPoint(x: width - 24, y: 0))
        path.addQuadCurve(to: CGPoint(x: width - 4, y: 20), control: CGPoint(x: width - 4, y: 0))
        path.addLine(to: CGPoint(x: width - 4, y: height - 23))
        path.addQuadCurve(to: CGPoint(x: width - 9, y: height - 11), control: CGPoint(x: width - 4, y: height - 15))
        path.addQuadCurve(to: CGPoint(x: width, y: height), control: CGPoint(x: width - 8, y: height - 3))
        path.addQuadCurve(to: CGPoint(x: width - 22, y: height - 6), control: CGPoint(x: width - 13, y: height))
        path.addLine(to: CGPoint(x: 20, y: height - 4))
        path.addQuadCurve(to: CGPoint(x: 0, y: height - 24), control: CGPoint(x: 0, y: height - 4))
        path.addLine(to: CGPoint(x: 0, y: 20))
        path.addQuadCurve(to: CGPoint(x: 20, y: 0), control: .zero)
        path.closeSubpath()
        return outgoing ? path : path.applying(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0))
    }
}

struct AudioMessagePlayback: View {
    var controller: AssetPlaybackController? = nil
    let outgoing: Bool
    var geometry: (namespace: Namespace.ID, id: UUID)? = nil
    var waveform: AudioMessageWaveform? = nil
    var duration: Double? = nil
    var unavailable = false
    var play: ((Double?) -> Void)? = nil
    @State private var selectedTime: Double?


    // Original Messages keeps one waveform bubble through Play/Pause and seeking.
    // No library selection, expanded editor, or player is needed to draw the row.
    var body: some View {
        if let geometry {
            bubble.matchedGeometryEffect(id: geometry.id, in: geometry.namespace)
        } else {
            bubble
        }
    }

    private var bubble: some View {
        HStack(spacing: 8) {
            Button(action: togglePlayback) {
                Image(systemName: controller?.isPlayingOrWaiting == true ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(outgoing ? Color(uiColor: .systemBlue) : .primary)
                    .frame(width: 28, height: 28).background(outgoing ? Color.white : Color(uiColor: .tertiarySystemFill), in: Circle())
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain).disabled(failed)
            .accessibilityLabel(controller?.isPlayingOrWaiting == true ? localized("Pause audio") : localized("Play audio"))
            .accessibilityValue(messageAudioTime(totalDuration))
            .accessibilityIdentifier("audio-message-play")
            MessageAudioWaveform(peaks: (controller?.waveform ?? waveform)?.peaks ?? [],
                progress: totalDuration.map { position / max(0.01, $0) } ?? 0,
                color: outgoing ? .white : .primary)
                .frame(maxWidth: .infinity).frame(height: 44)
                .overlay {
                    MessageAudioScrubber(enabled: !failed && totalDuration != nil, seek: { fraction, finished in
                        guard !failed, let totalDuration else { return }
                        selectedTime = fraction * totalDuration
                        if finished, let controller, let selectedTime {
                            controller.seekAudio(to: selectedTime)
                            self.selectedTime = nil
                        }
                    }, cancelled: { selectedTime = nil })
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(localized("Playback position"))
                .accessibilityValue(messageAudioTime(position))
                .accessibilityAdjustableAction { direction in
                    guard !failed, let totalDuration else { return }
                    let offset: Double = direction == .increment ? 5 : -5
                    selectedTime = min(totalDuration, max(0, position + offset))
                    if let controller, let selectedTime {
                        controller.seekAudio(to: selectedTime)
                        self.selectedTime = nil
                    }
                }
                .accessibilityIdentifier("audio-message-waveform")
            VStack(spacing: 3) {
                if controller?.isPlayingOrWaiting == true {
                    Text(verbatim: (controller?.player.defaultRate ?? 1).formatted(.number.precision(.fractionLength(0...2))) + "×")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(.white.opacity(outgoing ? 0.2 : 0.5), in: Capsule())
                        .accessibilityLabel(localized("Playback speed"))
                        .accessibilityIdentifier("audio-message-rate")
                }
                Text(verbatim: playbackTime(displayedTime))
                    .font(controller?.isPlayingOrWaiting == true ? .caption2.monospacedDigit() : .caption.monospacedDigit())
                    .fixedSize()
                    .accessibilityLabel(localized("Audio playback time"))
                    .accessibilityValue(messageAudioTime(displayedTime))
                    .accessibilityIdentifier("audio-message-time")
            }
                .foregroundStyle(outgoing ? Color.white.opacity(0.8) : .secondary)
                .frame(width: 44, height: 44)
        }
        .padding(.leading, 7).padding(.trailing, 14).padding(.vertical, 10)
        .frame(width: 272)
        .foregroundStyle(outgoing ? .white : .primary)
        .background(outgoing ? Color(uiColor: .systemBlue) : Color(uiColor: .secondarySystemFill),
            in: MessageAudioBubble(outgoing: outgoing))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localized("Audio message"))
        .accessibilityValue((controller?.progress ?? 0).formatted(.percent.precision(.fractionLength(0))))
        .accessibilityIdentifier("audio-message-row")
    }

    private var failed: Bool { unavailable || controller?.failed == true }
    private var totalDuration: Double? { duration ?? (controller?.waveform ?? waveform)?.duration ?? controller?.duration }
    private var position: Double { min(totalDuration ?? 0, max(0, selectedTime ?? controller?.elapsed ?? 0)) }
    private var displayedTime: Double? {
        guard let totalDuration else { return nil }
        return controller?.isPlayingOrWaiting == true ? position : totalDuration
    }

    private func playbackTime(_ time: Double?) -> String {
        let value = messageAudioTime(time)
        return value.count == 4 && value.first?.isNumber == true ? "0" + value : value
    }

    private func togglePlayback() {
        if let play { play(selectedTime) }
        else {
            if let selectedTime { controller?.seekAudio(to: selectedTime) }
            controller?.toggleAudio()
        }
        selectedTime = nil
    }
}


// The original trailing waveform teaches on a short tap and records only once
// a native hold recognizes. Release has no send/discard behavior. UIKit owns
// the hold threshold and cancels the button's ordinary tap when it recognizes.
struct MessageAudioShortcut: UIViewRepresentable {
    let tap: () -> Void
    let hold: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(tap: tap, hold: hold) }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "waveform", withConfiguration:
            UIImage.SymbolConfiguration(pointSize: 22)), for: .normal)
        button.tintColor = .secondaryLabel
        button.accessibilityLabel = localized("Audio")
        button.accessibilityHint = localized("Touch and hold to record audio.")
        button.accessibilityIdentifier = "record-audio"
        button.addTarget(context.coordinator, action: #selector(Coordinator.tapped(_:)), for: .touchUpInside)
        button.addGestureRecognizer(UILongPressGestureRecognizer(target: context.coordinator,
            action: #selector(Coordinator.held(_:))))
        button.accessibilityCustomActions = [UIAccessibilityCustomAction(name: localized("Record audio"),
            target: context.coordinator, selector: #selector(Coordinator.recordAudio(_:)))]
        context.coordinator.button = button
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.tap = tap
        context.coordinator.hold = hold
        button.isEnabled = context.environment.isEnabled
    }

    @MainActor final class Coordinator: NSObject {
        var tap: () -> Void
        var hold: () -> Void
        weak var button: UIButton?

        init(tap: @escaping () -> Void, hold: @escaping () -> Void) {
            self.tap = tap; self.hold = hold
        }

        @objc func tapped(_ button: UIButton) {
            guard button.isEnabled else { return }
            tap()
        }

        @objc func held(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, button?.isEnabled == true else { return }
            hold()
        }

        @objc func recordAudio(_ action: UIAccessibilityCustomAction) -> Bool {
            guard button?.isEnabled == true else { return false }
            hold()
            return true
        }
    }
}


// Directly inspected original Messages footage: Audio starts capture; Stop
// changes the same input into Play / waveform / +duration / Send, with X outside.
// This is public SwiftUI composition, bound to the existing editing owner.
struct MessageAudioRecorder: View {
    let recorder: AudioAttachmentRecorder
    let capsule: Namespace.ID
    let geometryID: UUID
    let reviewing: Bool
    let previewPlaying: Bool
    let start: () -> Void
    let close: () -> Void
    let send: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Parent-supplied mode values keep the removed view's last appearance.
    // Closing native resources still happens immediately through its owner.
    private var duration: String { messageAudioTime(recorder.elapsed) }
    private var peaks: [Float] {
        reviewing ? recorder.messageWaveform.peaks : recorder.levels
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if reviewing || recorder.failure != nil {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.body)
                            .frame(width: 44, height: 44).background(.regularMaterial, in: Circle())
                    }
                    .accessibilityLabel(localized("Discard recording"))
                    .accessibilityIdentifier("message-audio-close")
                }
                HStack(spacing: 6) {
                    if reviewing {
                        Button {
                            if recorder.isPlaying { recorder.stopPreview() }
                            else { Task { do { try await recorder.play() } catch { } } }
                        } label: {
                            Image(systemName: previewPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(width: 32, height: 32).background(.quaternary, in: Circle())
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(previewPlaying ? localized("Pause preview") : localized("Play recording"))
                        .accessibilityIdentifier("message-audio-play")
                        .allowsHitTesting(!recorder.isPreparing)
                    }
                    MessageAudioWaveform(peaks: peaks,
                        progress: reviewing && previewPlaying ? recorder.previewProgress : 0,
                        color: reviewing ? .secondary : .red, live: !reviewing)
                        .accessibilityLabel(recorder.isRecording ? localized("Recording") : localized("Audio recording"))
                        .accessibilityValue(reviewing
                            ? recorder.previewProgress.formatted(.percent.precision(.fractionLength(0))) : duration)
                        .accessibilityIdentifier("message-audio-meter")
                    if reviewing {
                        if previewPlaying {
                            // Observed original Messages replaces Continue's
                            // total-duration pill with elapsed preview time.
                            // The same waveform uses that player's position.
                            Text(verbatim: messageAudioTime(recorder.previewPosition))
                                .font(.subheadline.monospacedDigit())
                                .fixedSize().frame(minHeight: 44)
                                .accessibilityLabel(localized("Audio playback time"))
                                .accessibilityIdentifier("message-audio-duration")
                        } else {
                            Button {
                                recorder.stopPreview()
                                Task { do { try await recorder.resume() } catch { } }
                            } label: {
                                Text(verbatim: "+ " + duration).font(.caption.monospacedDigit())
                                    .fixedSize().padding(.horizontal, 8).padding(.vertical, 5)
                                    .background(.quaternary, in: Capsule())
                                    .frame(minHeight: 44)
                                    .accessibilityIdentifier("message-audio-duration")
                            }
                            .accessibilityLabel(localized("Continue Recording"))
                            .accessibilityValue(duration)
                            .accessibilityIdentifier("message-audio-continue")
                            .disabled(!recorder.canContinue && !recorder.isPreparing && !recorder.isPlaying)
                            .allowsHitTesting(!recorder.isPreparing)
                        }
                        Button(action: send) {
                            Image(systemName: "arrow.up").font(.body.weight(.semibold)).foregroundStyle(.white)
                                .frame(width: 32, height: 32).background(Color(uiColor: .systemBlue), in: Circle())
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(localized("Send recording"))
                        .accessibilityIdentifier("message-audio-send")
                        .allowsHitTesting(!recorder.isPreparing)
                    } else {
                        Text(verbatim: duration).font(.caption.monospacedDigit()).foregroundStyle(.red)
                            .accessibilityIdentifier("message-audio-duration")
                        Button {
                            recorder.stop()
                            if recorder.canStart { close() }
                        } label: {
                            Image(systemName: "stop.fill").font(.system(size: 13)).foregroundStyle(.red)
                                .frame(width: 30, height: 30).background(.red.opacity(0.12), in: Circle())
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(localized("Stop recording"))
                        .accessibilityIdentifier("message-audio-stop")
                    }
                }
                .padding(.leading, reviewing ? 0 : 14).padding(.trailing, 2).padding(.vertical, 3)
                .frame(height: 66)
                .background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(Color(uiColor: .separator), lineWidth: 0.5) }
                .matchedGeometryEffect(id: geometryID, in: capsule)
            }
            if let failure = recorder.failure {
                HStack {
                    Text(verbatim: failure).font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("message-audio-error")
                    if recorder.canStart {
                        Button(localized("Try again"), action: start)
                            .accessibilityIdentifier("message-audio-record")
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .animation(reduceMotion ? nil : .smooth(duration: 0.5), value: reviewing)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("message-audio-recorder")
    }
}
