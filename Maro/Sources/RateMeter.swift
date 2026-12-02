import AVFoundation
import Foundation

/**
 * The real per-second bitrate of a song saved on this phone, from its own
 * compressed samples - what the desktop counts as it decodes. AVAssetReader
 * hands over the samples without decoding them (outputSettings nil), so each
 * second's bytes are just summed. A stream is measured from the bytes the
 * player gets (SampleMeter), never downloaded again to be counted.
 */
actor RateMeter {
    static let shared = RateMeter()

    private var lines: [String: [Int]] = [:]
    private var busy: Set<String> = []

    /** Measure `file`, once; nil while busy or on failure. */
    func measure(file: URL) async -> [Int]? {
        // A better copy saved over this one is another file: its size and date say so.
        let a = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (a?[.size] as? NSNumber)?.int64Value ?? 0
        let made = (a?[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(file.path)|\(size)|\(made)"
        if let line = lines[key] { return line }
        guard !busy.contains(key) else { return nil }
        busy.insert(key)
        defer { busy.remove(key) }
        guard let line = await Self.count(file), !line.isEmpty else { return nil }
        if lines.count > 64 { lines.removeAll() }
        lines[key] = line
        return line
    }

    /** Sum each second's compressed sample bytes, as kbps. The last part-second is left out. */
    static func count(_ file: URL) async -> [Int]? {
        let asset = AVURLAsset(url: file)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        var seconds: [Int: Int] = [:]
        while let buffer = output.copyNextSampleBuffer() {
            let count = CMSampleBufferGetNumSamples(buffer)
            guard count > 0 else { continue }
            let start = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            let each = CMSampleBufferGetDuration(buffer).seconds / Double(count)
            for i in 0..<count {
                let t = start + Double(i) * (each.isFinite ? each : 0)
                guard t.isFinite, t >= 0 else { continue }
                seconds[Int(t), default: 0] += CMSampleBufferGetSampleSize(buffer, at: i)
            }
        }
        guard reader.status == .completed, let last = seconds.keys.max() else { return nil }
        return (0..<last).map { Int((Double(seconds[$0] ?? 0) * 8 / 1000).rounded()) }
    }
}
