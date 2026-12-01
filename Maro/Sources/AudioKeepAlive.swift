import AVFoundation
import Foundation

/**
 * Silence that keeps the app playing. With the screen locked, iOS suspends an
 * app the moment its audio stops: between two songs (the next one's address
 * is a network round trip away), while a stall is being recovered, or while a
 * song that would not play is being skipped. A suspended app never comes back
 * to start the next song, and the music just stops.
 *
 * Any part of the app that has a gap to cover holds a reason; while any reason
 * is held, a second of real silent samples loops on its own player in the same
 * audio session. The listener hears nothing and iOS sees an app playing audio.
 * Pausing or stopping (the listener's own choice) lets go of every reason.
 */
@MainActor
final class AudioKeepAlive {
    static let shared = AudioKeepAlive()

    private var reasons: Set<String> = []
    private var player: AVAudioPlayer?

    private static let file: URL = {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("keepalive-silence.wav")
        if !FileManager.default.fileExists(atPath: url.path) { try? silentWav(seconds: 1).write(to: url, options: .atomic) }
        return url
    }()

    /** One second (or more) of 16-bit mono silence at 44.1 kHz, as a WAV file. */
    private static func silentWav(seconds: Int) -> Data {
        let rate: UInt32 = 44_100, samples = rate * UInt32(seconds), bytes = samples * 2
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        d.append(Data(count: Int(bytes)))
        return d
    }

    var holding: Bool { !reasons.isEmpty }

    func hold(_ reason: String) {
        let was = reasons.isEmpty
        reasons.insert(reason)
        guard was else { return }
        if player == nil {
            player = try? AVAudioPlayer(contentsOf: Self.file)
            player?.numberOfLoops = -1
            player?.volume = 1          // real silence, not a muted player: it counts as playing
            player?.prepareToPlay()
        }
        PhonePlayer.activate()
        player?.play()
        ConsoleLog.shared.info("Audio", "Keeping the audio alive (\(reason)): iOS must not suspend Jukebox between songs")
    }

    func release(_ reason: String) {
        guard reasons.remove(reason) != nil, reasons.isEmpty else { return }
        player?.pause()
    }

    /** The listener paused or stopped: nothing is held any more. */
    func releaseAll() {
        reasons.removeAll()
        player?.pause()
    }
}
