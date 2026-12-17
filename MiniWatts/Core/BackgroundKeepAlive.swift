import AVFoundation
import Foundation
import Observation
import UIKit

/// Keeps MiniWatts' 1-second sensor tick alive in the background while charging,
/// without requiring a visible Picture-in-Picture floating window.
///
/// Sideload-only iOS apps already declare `UIBackgroundModes = ["audio"]` for
/// Picture in Picture (`Info.plist`). When background recording is enabled and an
/// external charger is connected, MiniWatts arms an inaudible, mixed playback
/// session (`.playback` + `[.mixWithOthers]`, `volume = 0.0`, no Now Playing
/// metadata) so switching apps or locking the screen no longer suspends
/// IOKit/HID polling, session energy accumulation, or Live Activity updates.
///
/// The session stops and deactivates automatically as soon as the charger is
/// unplugged (or the setting is turned off).
@Observable
final class BackgroundKeepAlive {
    private(set) var isActive = false

    private var player: AVAudioPlayer?
    private var shouldKeepAlive = false
    private var shortGraceTaskID: UIBackgroundTaskIdentifier = .invalid
    nonisolated(unsafe) private var interruptionObserver: (any NSObjectProtocol)?

    init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let rawType = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            Task { @MainActor [weak self] in
                self?.handleInterruption(rawType: rawType)
            }
        }
    }

    deinit {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Arms or tears down silent background keep-alive based on setting + plug state.
    func sync(enabled: Bool, externalConnected: Bool, floatingMeterRunning: Bool) {
        let wantActive = enabled && externalConnected
        shouldKeepAlive = wantActive

        if wantActive {
            endShortGrace()
            startIfNeeded()
        } else {
            stop(deactivateAudioSession: !floatingMeterRunning)
        }
    }

    /// Grants ~25–30 seconds of background tick grace when persistent background
    /// recording is disabled, so brief app switches do not break the 1 Hz session.
    func beginShortGrace(onExpire: @escaping @MainActor @Sendable () -> Void) {
        endShortGrace()
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "MiniWattsShortGrace") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endShortGrace()
                onExpire()
            }
        }
        if taskID != .invalid {
            shortGraceTaskID = taskID
        } else {
            onExpire()
        }
    }

    func endShortGrace() {
        guard shortGraceTaskID != .invalid else { return }
        let id = shortGraceTaskID
        shortGraceTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func startIfNeeded() {
        if let player, player.isPlaying {
            if !isActive { isActive = true }
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let audioPlayer: AVAudioPlayer
            if let existing = player {
                audioPlayer = existing
            } else {
                audioPlayer = try AVAudioPlayer(data: Self.silentWAVData, fileTypeHint: AVFileType.wav.rawValue)
                audioPlayer.numberOfLoops = -1
                audioPlayer.volume = 0.0
                audioPlayer.prepareToPlay()
                player = audioPlayer
            }

            isActive = audioPlayer.play()
        } catch {
            isActive = false
        }
    }

    private func stop(deactivateAudioSession: Bool) {
        if let player {
            player.stop()
            self.player = nil
        }
        isActive = false
        if deactivateAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    private func handleInterruption(rawType: UInt?) {
        guard let rawType,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            if shouldKeepAlive {
                isActive = false
            }
        case .ended:
            guard shouldKeepAlive else { return }
            startIfNeeded()
        @unknown default:
            break
        }
    }

    /// 1 second of 8 kHz 16-bit mono PCM silence in memory (44-byte RIFF/WAVE header + 16,000 zero bytes).
    nonisolated private static let silentWAVData: Data = {
        let sampleRate: UInt32 = 8_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let dataSize: UInt32 = sampleRate * UInt32(blockAlign)
        let chunkSize: UInt32 = 36 + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }()
}
