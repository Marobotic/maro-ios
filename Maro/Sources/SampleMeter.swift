import Foundation

/**
 * The real per-second bitrate of a stream, counted from the very bytes the
 * player is given - no second download. StreamLoader feeds it what it serves;
 * the sizes of the compressed audio samples are read out of the container
 * (MP4, fragmented or not, and MP3) and summed per second of the song, which
 * is what RateMeter gets from a file.
 *
 * Bytes may come in any order (a seek jumps) and more than once.
 */
final class SampleMeter: @unchecked Sendable {
    private enum Kind { case unknown, mp4, mp3, other }

    /** One stretch of the file, read from where it started. */
    private struct Run {
        /** File offset of `buf`'s first byte; past `end` while a box is skipped. */
        var pos: Int64
        /** File offset after the last byte received. */
        var end: Int64
        var buf: [UInt8] = []
        /** `pos` is at the start of a box or frame. */
        var synced: Bool
        /** Song time of the next sample, when known. */
        var time: Double?
    }

    struct Mp4Track: Equatable {
        var id: UInt32
        var timescale: Double
        var defaultDuration: UInt32 = 0
        var defaultSize: UInt32 = 0
    }

    private let lock = NSLock()
    private var kind = Kind.unknown
    /** The file's first bytes, until there are enough to know its kind. */
    private var opening = Data()
    private var runs: [Run] = []
    private var track: Mp4Track?
    /** File offsets known to start a box. */
    private var bounds: Set<Int64> = [0]
    /** Boxes counted already, by file offset. */
    private var seen: Set<Int64> = []
    /** MP3 frames counted already: file offset -> song time. */
    private var frames: [Int64: Double] = [:]
    private var mp3Start: Int64 = 0
    private var sizes: [Int: Int] = [:]
    private var times: [Int: Double] = [:]
    private var longest = 0.0
    private var cached: [Int]?

    /** kbps of each whole second measured so far, 0 where there is none. */
    var line: [Int] {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        // Samples count where they start, so a whole second is up to one short.
        let whole = max(0.85, 1 - longest * 1.01)
        var out: [Int] = []
        if let last = times.filter({ $0.value >= whole }).keys.max() {
            out = (0...last).map { s in
                (times[s] ?? 0) >= whole ? Int((Double(sizes[s] ?? 0) * 8 / 1000).rounded()) : 0
            }
        }
        cached = out
        return out
    }

    /** `data` is the file's bytes from `offset`. */
    func feed(_ data: Data, at offset: Int64) {
        guard !data.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        if kind == .unknown {
            // AVPlayer's first request is for two bytes: too few to tell by.
            if offset == 0 { opening = Data() }
            guard offset == Int64(opening.count) else { return }
            opening.append(data)
            guard opening.count >= 12 else { return }
            kind = Self.sniff(opening)
            let start = opening
            opening = Data()
            return take(start, at: 0)
        }
        take(data, at: offset)
    }

    private func take(_ data: Data, at offset: Int64) {
        guard kind == .mp4 || kind == .mp3 else { return }
        let i: Int
        if let k = runs.lastIndex(where: { $0.end == offset }) {
            i = k
        } else {
            if runs.count >= 12 { runs.removeFirst() }
            runs.append(Run(pos: offset, end: offset, synced: offset == 0 || (kind == .mp4 && bounds.contains(offset)),
                            time: offset == 0 ? 0 : nil))
            i = runs.count - 1
        }
        var run = runs[i]
        let from = run.end
        run.end += Int64(data.count)
        if run.end > run.pos {
            run.buf.append(contentsOf: data.suffix(Int(run.end - max(from, run.pos))))
            if kind == .mp4 { readMp4(&run) } else { readMp3(&run) }
        }
        runs[i] = run
    }

    private static func sniff(_ data: Data) -> Kind {
        let b = [UInt8](data.prefix(12))
        guard b.count >= 8 else { return .other }
        if ["ftyp", "styp", "moov"].contains(String(decoding: b[4..<8], as: UTF8.self)) { return .mp4 }
        return isMp3(data) ? .mp3 : .other
    }

    /** Whether a file that starts with `data` is an MP3. */
    static func isMp3(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(4))
        guard b.count == 4 else { return false }
        return (b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33) || Mp3Frame(b, 0) != nil
    }

    private func add(_ time: Double, _ duration: Double, _ size: Int) {
        guard time.isFinite, duration > 0, time > -1, time < 86400 else { return }
        let s = Int(max(0, time))
        sizes[s, default: 0] += size
        times[s, default: 0] += duration
        longest = max(longest, min(duration, 0.2))
        cached = nil
    }

    // -- MP4 ------------------------------------------------------------------

    private func readMp4(_ run: inout Run) {
        var i = 0
        let b = run.buf
        while true {
            if !run.synced {
                guard let at = Self.findBox(b, from: i) else {
                    i = max(i, b.count - 15)
                    break
                }
                i = at
                run.synced = true
                run.time = nil
            }
            guard b.count - i >= 8 else { break }
            var size = Int64(Self.u32(b, i)), header = 8
            if size == 1 {
                guard b.count - i >= 16 else { break }
                size = Int64(clamping: Self.u64(b, i + 8))
                header = 16
            } else if size == 0 {
                size = Self.toTheEnd
            }
            guard size >= Int64(header), size <= Self.toTheEnd, b[(i + 4)..<(i + 8)].allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) else {
                run.synced = false
                i += 1
                continue
            }
            let at = run.pos + Int64(i)
            let type = String(decoding: b[(i + 4)..<(i + 8)], as: UTF8.self)
            if (type == "moov" || type == "moof") && size < 32 << 20 {
                guard Int64(b.count - i) >= size else { break }
                let body = (i + header)..<(i + Int(size))
                if type == "moov" { readMoov(b, body, at: at) } else { readMoof(b, body, at: at, &run) }
            }
            bounds.insert(at + size)
            if Int64(b.count - i) >= size {
                i += Int(size)
            } else {
                run.pos = at + size             // the rest of it passes by unread
                run.buf = []
                return
            }
        }
        run.pos += Int64(i)
        run.buf = Array(b[i...])
    }

    private static let toTheEnd: Int64 = 1 << 50

    /** The next "moof"/"moov" in the middle of nowhere, told by its first child. */
    private static func findBox(_ b: [UInt8], from: Int) -> Int? {
        b.withUnsafeBufferPointer { p -> Int? in
            var i = from
            while i + 16 <= p.count {
                // .... m o o f .... m f h d, or .... m o o v .... m v h d
                if p[i + 4] == 0x6d, p[i + 5] == 0x6f, p[i + 6] == 0x6f, p[i] <= 1,
                   p[i + 12] == 0x6d, p[i + 14] == 0x68, p[i + 15] == 0x64,
                   p[i + 7] == p[i + 13], p[i + 7] == 0x66 || p[i + 7] == 0x76 { return i }
                i += 1
            }
            return nil
        }
    }

    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        guard i >= 0, i + 4 <= b.count else { return 0 }
        return UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    private static func u64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(u32(b, i)) << 32 | UInt64(u32(b, i + 4)) }

    /** The boxes directly inside `range`, as (type, body). */
    private static func boxes(_ b: [UInt8], _ range: Range<Int>) -> [(String, Range<Int>)] {
        var out: [(String, Range<Int>)] = []
        var i = range.lowerBound
        while i + 8 <= range.upperBound {
            let size = Int(u32(b, i))
            guard size >= 8, i + size <= range.upperBound else { break }
            out.append((String(decoding: b[(i + 4)..<(i + 8)], as: UTF8.self), (i + 8)..<(i + size)))
            i += size
        }
        return out
    }

    private static func child(_ b: [UInt8], _ range: Range<Int>, _ path: String...) -> Range<Int>? {
        var r = range
        for name in path {
            guard let next = boxes(b, r).first(where: { $0.0 == name }) else { return nil }
            r = next.1
        }
        return r
    }

    /** The sound track a "moov" describes, and its trak box. */
    private static func audioTrack(_ b: [UInt8], _ moov: Range<Int>) -> (Mp4Track, Range<Int>)? {
        for (type, trak) in boxes(b, moov) where type == "trak" {
            guard let hdlr = child(b, trak, "mdia", "hdlr"), hdlr.count >= 12,
                  u32(b, hdlr.lowerBound + 8) == 0x736f756e,             // "soun"
                  let tkhd = child(b, trak, "tkhd"), tkhd.count >= 24,
                  let mdhd = child(b, trak, "mdia", "mdhd"), mdhd.count >= 24 else { continue }
            let id = u32(b, tkhd.lowerBound + (b[tkhd.lowerBound] == 1 ? 20 : 12))
            let scale = u32(b, mdhd.lowerBound + (b[mdhd.lowerBound] == 1 ? 20 : 12))
            guard scale > 0 else { continue }
            var t = Mp4Track(id: id, timescale: Double(scale))
            if let mvex = child(b, moov, "mvex") {
                for (type, trex) in boxes(b, mvex) where type == "trex" && trex.count >= 20 && u32(b, trex.lowerBound + 4) == id {
                    t.defaultDuration = u32(b, trex.lowerBound + 12)
                    t.defaultSize = u32(b, trex.lowerBound + 16)
                }
            }
            return (t, trak)
        }
        return nil
    }

    /** The sound track of a file that starts with `data` (an HLS stream's init segment). */
    static func audioTrack(of data: Data) -> Mp4Track? {
        let b = [UInt8](data)
        guard let moov = child(b, 0..<b.count, "moov") else { return nil }
        return audioTrack(b, moov)?.0
    }

    private func readMoov(_ b: [UInt8], _ moov: Range<Int>, at offset: Int64) {
        guard !seen.contains(offset), let (t, trak) = Self.audioTrack(b, moov) else { return }
        seen.insert(offset)
        track = t
        // An ordinary MP4 lists every sample here; a fragmented one lists none.
        guard let stbl = Self.child(b, trak, "mdia", "minf", "stbl"),
              let stsz = Self.child(b, stbl, "stsz"), stsz.count >= 12,
              let stts = Self.child(b, stbl, "stts"), stts.count >= 8 else { return }
        let each = Self.u32(b, stsz.lowerBound + 4)
        let count = Int(Self.u32(b, stsz.lowerBound + 8))
        guard count > 0, count < 20_000_000, each > 0 || stsz.count >= 12 + count * 4 else { return }
        var n = 0, ticks = 0.0
        let entries = min(Int(Self.u32(b, stts.lowerBound + 4)), (stts.count - 8) / 8)
        for e in 0..<entries {
            let delta = Double(Self.u32(b, stts.lowerBound + 12 + e * 8))
            let run = min(Int(Self.u32(b, stts.lowerBound + 8 + e * 8)), count - n)
            for _ in 0..<run {
                let size = each > 0 ? each : Self.u32(b, stsz.lowerBound + 12 + n * 4)
                add(ticks / t.timescale, delta / t.timescale, Int(size))
                ticks += delta
                n += 1
            }
        }
    }

    private func readMoof(_ b: [UInt8], _ moof: Range<Int>, at offset: Int64, _ run: inout Run) {
        guard let track else { return }
        for (type, traf) in Self.boxes(b, moof) where type == "traf" {
            let inside = Self.boxes(b, traf)
            guard let tfhd = inside.first(where: { $0.0 == "tfhd" })?.1, tfhd.count >= 8,
                  Self.u32(b, tfhd.lowerBound + 4) == track.id else { continue }
            let flags = Self.u32(b, tfhd.lowerBound)
            var p = tfhd.lowerBound + 8
            if flags & 0x1 != 0 { p += 8 }
            if flags & 0x2 != 0 { p += 4 }
            var duration = track.defaultDuration, size = track.defaultSize
            if flags & 0x8 != 0 { duration = Self.u32(b, p); p += 4 }
            if flags & 0x10 != 0 { size = Self.u32(b, p) }
            if let tfdt = inside.first(where: { $0.0 == "tfdt" })?.1, tfdt.count >= 8 {
                let ticks = b[tfdt.lowerBound] == 1 ? Double(Self.u64(b, tfdt.lowerBound + 4)) : Double(Self.u32(b, tfdt.lowerBound + 4))
                run.time = ticks / track.timescale
            }
            guard var time = run.time else { continue }      // no telling where in the song this is
            let count = seen.insert(offset).inserted
            for (type, trun) in inside where type == "trun" && trun.count >= 8 {
                let f = Self.u32(b, trun.lowerBound)
                let samples = Int(Self.u32(b, trun.lowerBound + 4))
                var q = trun.lowerBound + 8
                if f & 0x1 != 0 { q += 4 }
                if f & 0x4 != 0 { q += 4 }
                var fields = 0
                for bit: UInt32 in [0x100, 0x200, 0x400, 0x800] where f & bit != 0 { fields += 4 }
                guard samples < 1_000_000, q + samples * fields <= trun.upperBound else { continue }
                for _ in 0..<samples {
                    var d = duration, s = size, r = q
                    if f & 0x100 != 0 { d = Self.u32(b, r); r += 4 }
                    if f & 0x200 != 0 { s = Self.u32(b, r) }
                    q += fields
                    let seconds = Double(d) / track.timescale
                    if count { add(time, seconds, Int(s)) }
                    time += seconds
                }
            }
            run.time = time
        }
    }

    // -- MP3 ------------------------------------------------------------------

    /** An MPEG audio layer III frame header. */
    struct Mp3Frame {
        let length: Int
        let duration: Double
        /** Where a "Xing"/"Info" tag sits in the frame, if it has one. */
        let tagAt: Int

        private static let rates1 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
        private static let rates2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]

        init?(_ b: [UInt8], _ i: Int) {
            guard i + 4 <= b.count, b[i] == 0xff, b[i + 1] & 0xe0 == 0xe0 else { return nil }
            let version = (b[i + 1] >> 3) & 3, layer = (b[i + 1] >> 1) & 3
            let rate = Int(b[i + 2] >> 4), freq = Int((b[i + 2] >> 2) & 3)
            guard version != 1, layer == 1, rate > 0, rate < 15, freq < 3 else { return nil }
            let v1 = version == 3
            let kbps = v1 ? Self.rates1[rate] : Self.rates2[rate]
            let divide = v1 ? 1 : version == 2 ? 2 : 4
            let hz = [44100, 48000, 32000][freq] / divide
            let mono = b[i + 3] >> 6 == 3
            let padding = Int((b[i + 2] >> 1) & 1)
            length = (v1 ? 144 : 72) * kbps * 1000 / hz + padding
            duration = (v1 ? 1152.0 : 576.0) / Double(hz)
            tagAt = 4 + (v1 ? (mono ? 17 : 32) : (mono ? 9 : 17))
        }
    }

    private func readMp3(_ run: inout Run) {
        if run.pos == 0 {
            let b = run.buf
            guard b.count >= 10 else { return }
            if b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 {
                // The ID3 tag (and the cover in it) is not audio.
                let size = Int(b[6] & 0x7f) << 21 | Int(b[7] & 0x7f) << 14 | Int(b[8] & 0x7f) << 7 | Int(b[9] & 0x7f)
                let skip = 10 + size + (b[5] & 0x10 != 0 ? 10 : 0)
                mp3Start = Int64(skip)
                run.pos = Int64(skip)
                run.buf = b.count > skip ? Array(b[skip...]) : []
            }
        }
        let b = run.buf
        var i = 0
        while b.count - i >= 4 {
            guard let f = Mp3Frame(b, i) else {
                run.synced = false
                i += 1
                continue
            }
            if !run.synced {
                // Any 0xff in the audio can look like a frame: another must follow it.
                guard b.count - i >= f.length + 4 else { break }
                guard Mp3Frame(b, i + f.length) != nil else { i += 1; continue }
                run.synced = true
            }
            guard b.count - i >= f.length else { break }
            let at = run.pos + Int64(i)
            if let known = frames[at] {
                run.time = known + f.duration
            } else if run.time == 0, f.length >= f.tagAt + 4,
                      ["Xing", "Info"].contains(String(decoding: b[(i + f.tagAt)..<(i + f.tagAt + 4)], as: UTF8.self)) {
                // The encoder's index, not sound.
            } else if let time = run.time ?? guessTime(at) {
                frames[at] = time
                add(time, f.duration, f.length)
                run.time = time + f.duration
            }
            i += f.length
        }
        run.pos += Int64(i)
        run.buf = Array(b[i...])
    }

    /** Where in the song a jump landed: the bytes before it over what the song has measured so far. */
    private func guessTime(_ offset: Int64) -> Double? {
        let time = times.values.reduce(0, +)
        guard time >= 1 else { return nil }
        return Double(offset - mp3Start) / (Double(sizes.values.reduce(0, +)) / time)
    }
}
