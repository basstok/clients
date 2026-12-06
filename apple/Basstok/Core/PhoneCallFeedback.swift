import AVFoundation
import Foundation


nonisolated final class PhoneCallFeedback: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    enum Tone: Equatable, Sendable { case connecting, ringing, keypad(String) }
    private let lock = NSLock()
    private let playbackQueue: DispatchQueue
    private let render: (@Sendable (Tone?) -> Void)?
    private var requested: Tone?
    private var playing: Tone?
    private var scheduled: Tone?
    private var active = false
    private var closed = false
    private var player: AVAudioPlayer?
    private var keypressCompletion: CheckedContinuation<Bool, Never>?

    init(playbackQueue: DispatchQueue = DispatchQueue(label: "com.basstok.phone-feedback", qos: .userInitiated),
         render: (@Sendable (Tone?) -> Void)? = nil) {
        self.playbackQueue = playbackQueue
        self.render = render
        super.init()
    }

    var tone: Tone? { lock.withLock { playing } }

    func beginOutgoing() {
        lock.withLock {
            guard !closed, requested == nil else { return }
            requested = .connecting
            reconcile()
        }
    }

    func playKeypress(_ digit: String) async -> Bool {
        guard Self.keypadFrequencies(digit) != nil else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { completion in
                lock.withLock {
                    guard !closed, requested == nil, !Task.isCancelled else { completion.resume(returning: false); return }
                    keypressCompletion = completion
                    requested = .keypad(digit)
                    active = true
                    reconcile()
                }
            }
        } onCancel: { self.end() }
    }

    func activate() {
        lock.withLock {
            guard !closed else { return }
            active = true
            reconcile()
        }
    }

    func networkRinging() {
        lock.withLock {
            guard !closed, requested != nil else { return }
            requested = .ringing
            reconcile()
        }
    }

    func end() {
        lock.withLock { finish(successfully: false) }
    }

    private func finish(successfully: Bool) {
        closed = true
        active = false
        requested = nil
        reconcile()
        let completion = keypressCompletion
        keypressCompletion = nil
        completion?.resume(returning: successfully)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        lock.withLock {
            guard self.player === player else { return }
            finish(successfully: flag)
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        audioPlayerDidFinishPlaying(player, successfully: false)
    }

    // Called with lock held. The actual audio owner admits playback: CallKit
    // for call progress, the existing local lease for unsent dial keypresses.
    // This renderer never configures or activates AVAudioSession.
    private func reconcile() {
        let next = active && !closed ? requested : nil
        guard next != scheduled else { return }
        scheduled = next
        guard let next else { stopPlayback(); return }
        // AVAudioPlayer.play() can synchronously prepare/activate audio even
        // after didActivate. Never perform that work in the Main callback.
        // Intent has only two forward states, so at most two jobs are queued.
        playbackQueue.async { [self] in
            precondition(!Thread.isMainThread)
            let data = render == nil ? Self.wave(next) : nil
            lock.withLock {
                // end() shares this lock: after it returns, no queued job can
                // start and no already-started player can overlap native voice.
                guard !closed, active, requested == next, scheduled == next else { return }
                stopPlayback()
                if let render { playing = next; render(next); return }
                guard let data, let output = try? AVAudioPlayer(data: data) else {
                    if case .keypad = next { finish(successfully: false) }
                    return
                }
                if case .keypad = next { output.numberOfLoops = 0; output.delegate = self }
                else { output.numberOfLoops = -1 }
                guard output.play() else {
                    if case .keypad = next { finish(successfully: false) }
                    return
                }
                player = output
                playing = next
            }
        }
    }

    // The synchronous stop is also used by the native pre-media callback.
    // Keep the player and its lifetime under the same lock as admission.
    private func stopPlayback() {
        player?.stop()
        player?.delegate = nil
        player = nil
        guard playing != nil else { return }
        playing = nil
        render?(nil)
    }


    static func wave(_ tone: Tone) -> Data {
        let rate = 16_000
        let duration: Double
        let audible: Double
        let frequencies: (Double, Double)
        switch tone {
        case .connecting: duration = 3; audible = 0.12; frequencies = (620, 620)
        case .ringing: duration = 6; audible = 2; frequencies = (440, 480)
        case .keypad(let digit): duration = 0.12; audible = duration; frequencies = keypadFrequencies(digit) ?? (0, 0)
        }
        let frames = Int(Double(rate) * duration)
        var data = Data()
        func integer(_ value: UInt32, bytes: Int) {
            for offset in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (offset * 8))) }
        }
        data.append(contentsOf: "RIFF".utf8)
        integer(UInt32(36 + frames * 2), bytes: 4)
        data.append(contentsOf: "WAVEfmt ".utf8)
        integer(16, bytes: 4)
        integer(1, bytes: 2)
        integer(1, bytes: 2)
        integer(UInt32(rate), bytes: 4)
        integer(UInt32(rate * 2), bytes: 4)
        integer(2, bytes: 2)
        integer(16, bytes: 2)
        data.append(contentsOf: "data".utf8)
        integer(UInt32(frames * 2), bytes: 4)
        for frame in 0..<frames {
            let time = Double(frame) / Double(rate)
            let envelope: Double
            let amplitude: Double
            if case .keypad = tone {
                // Raised-cosine edges reach zero with zero slope. The last
                // sample is silent too, so natural completion has no step.
                let attack = min(1, time / 0.020)
                let release = min(1, Double(frames - 1 - frame) / Double(rate) / 0.030)
                envelope = (1 - cos(.pi * attack)) * (1 - cos(.pi * release)) / 4
                amplitude = 1_800
            } else {
                envelope = max(0, min(1, time / 0.01, (audible - time) / 0.01))
                amplitude = tone == .connecting ? 900 : 2_400
            }
            let signal = (sin(2 * .pi * frequencies.0 * time) + sin(2 * .pi * frequencies.1 * time)) / 2
            let sample = Int16(signal * envelope * amplitude)
            integer(UInt32(UInt16(bitPattern: sample)), bytes: 2)
        }
        return data
    }

    static func keypadFrequencies(_ digit: String) -> (Double, Double)? {
        let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"]
        guard let index = keys.firstIndex(of: digit) else { return nil }
        return ([697, 770, 852, 941][index / 3], [1209, 1336, 1477][index % 3])
    }

    deinit { player?.stop() }
}

// Unsent Phone keypad feedback. No endpoint, CallKit action, microphone request,
// file or network operation is created by tapping a digit. A real call always
// interrupts this short local lease; its authorized DTMF path stays separate.
@MainActor
final class PhoneDialFeedback {
    private let ownership: MediaOwnership
    private var lease: MediaOwnership.Lease?
    private var feedback: PhoneCallFeedback?
    private var work: Task<Void, Never>?
    private var idleRelease: Task<Void, Never>?
    private var pendingDigit: String?

    init(ownership: MediaOwnership = .shared) { self.ownership = ownership }

    func play(_ key: String) {
        let digit = key == "+" ? "0" : key
        guard PhoneCallFeedback.keypadFrequencies(digit) != nil else { return }
        idleRelease?.cancel(); idleRelease = nil
        pendingDigit = digit
        // Finish the current short cue's release, retaining only the newest
        // pending key. Rapid input cannot build a backlog or cut a sine wave.
        guard work == nil else { return }
        let needsActivation = lease == nil
        if lease == nil {
            lease = try? ownership.acquireLocalAudio(interruptible: true, interrupt: { [weak self] in self?.stop() })
        }
        guard let acquired = lease, ownership.owner == acquired else { stop(); return }
        work = Task { [self] in
            do {
                if needsActivation { try await ownership.activateLocalAudio(for: acquired, activate: {
                    let session = AVAudioSession.sharedInstance()
                    // Ambient preserves native silent-switch/other-audio behavior.
                    try session.setCategory(.ambient, mode: .default)
                    if #available(iOS 27, *) {
                        guard try await session.activate(options: []) else { throw CancellationError() }
                    } else { try session.setActive(true) }
                }, deactivate: {
                    let session = AVAudioSession.sharedInstance()
                    if #available(iOS 27, *) {
                        guard try await session.deactivate(options: .notifyOthersOnDeactivation) else { throw CancellationError() }
                    } else { try session.setActive(false, options: .notifyOthersOnDeactivation) }
                }, cleanupFailed: {}) }
                while lease == acquired, ownership.owner == acquired, !Task.isCancelled, let digit = pendingDigit {
                    pendingDigit = nil
                    let output = PhoneCallFeedback()
                    feedback = output
                    // Native completion, not a deadline started before the
                    // playback queue runs, owns the full attack and release.
                    guard await output.playKeypress(digit) else {
                        if lease == acquired { stop() }
                        return
                    }
                    guard lease == acquired, ownership.owner == acquired, !Task.isCancelled else { return }
                    feedback = nil
                }
                guard lease == acquired, ownership.owner == acquired, !Task.isCancelled else { return }
                work = nil
                // Reuse the same session across ordinary quick typing. This
                // idle grace never delays a call, competing media or departure.
                idleRelease = Task { [self] in
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                    if lease == acquired, work == nil { stop() }
                }
            } catch {
                if lease == acquired { stop() }
            }
        }
    }

    func stop() {
        work?.cancel(); work = nil
        idleRelease?.cancel(); idleRelease = nil; pendingDigit = nil
        feedback?.end(); feedback = nil
        if let lease { ownership.releaseLocalAudio(lease) }
        lease = nil
    }

}
