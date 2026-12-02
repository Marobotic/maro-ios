import Foundation

/**
 * An HLS song (SoundCloud's) as one file that is fetched piece by piece.
 *
 * AVPlayer fetches an HLS stream's pieces itself, out of this app's sight, so
 * its bitrate could not be measured without downloading it twice. Its pieces
 * laid end to end are an ordinary fragmented MP4: with the size of each one
 * known, StreamLoader serves that file and sees every byte the player plays.
 */
struct JoinedStream: Sendable {
    struct Part: Equatable, Sendable {
        let url: URL
        /** Where in the joined file this piece starts. */
        let start: Int64
        let size: Int64
    }

    struct Piece: Equatable, Sendable {
        let url: URL
        let seconds: Double
    }

    struct Playlist: Equatable, Sendable {
        var map: URL?
        var pieces: [Piece] = []
    }

    /** The init segment and an index of the pieces (AVPlayer seeks by it). */
    let lead: Data
    let parts: [Part]
    let total: Int64

    /** A plain song playlist, or nil for anything this cannot join (encrypted, live, variants, byte ranges). */
    static func parse(_ text: String, base: URL) -> Playlist? {
        var out = Playlist()
        var seconds = 0.0
        var ended = false
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-KEY") && !line.contains("METHOD=NONE") { return nil }
            if line.hasPrefix("#EXT-X-STREAM-INF") || line.hasPrefix("#EXT-X-BYTERANGE") || line.hasPrefix("#EXT-X-DISCONTINUITY") { return nil }
            if line.hasPrefix("#EXT-X-ENDLIST") { ended = true }
            if line.hasPrefix("#EXT-X-MAP:") {
                guard out.map == nil, !line.contains("BYTERANGE"), let r = line.range(of: "URI=\""),
                      let close = line[r.upperBound...].firstIndex(of: "\""),
                      let u = URL(string: String(line[r.upperBound..<close]), relativeTo: base) else { return nil }
                out.map = u.absoluteURL
            } else if line.hasPrefix("#EXTINF:") {
                seconds = Double(String(line.dropFirst(8).prefix(while: { $0 != "," }))) ?? 0
            } else if !line.isEmpty && !line.hasPrefix("#") {
                guard let u = URL(string: line, relativeTo: base) else { return nil }
                out.pieces.append(Piece(url: u.absoluteURL, seconds: seconds))
            }
        }
        return ended && !out.pieces.isEmpty && out.pieces.count <= 1500 ? out : nil
    }

    /** `first` is the first piece's bytes: what kind of file this is. */
    init?(playlist: Playlist, initSegment: Data, sizes: [Int64], first: Data) {
        guard sizes.count == playlist.pieces.count, sizes.allSatisfy({ $0 > 0 && $0 < 1 << 31 }) else { return nil }
        if playlist.map != nil {
            guard let track = SampleMeter.audioTrack(of: initSegment) else { return nil }
            lead = initSegment + Self.index(track: track.id, sizes: sizes, seconds: playlist.pieces.map(\.seconds))
        } else {
            // MP3 pieces join as they are; a transport stream does not.
            guard initSegment.isEmpty, SampleMeter.isMp3(first) else { return nil }
            lead = Data()
        }
        var at = Int64(lead.count)
        var out: [Part] = []
        for (piece, size) in zip(playlist.pieces, sizes) {
            out.append(Part(url: piece.url, start: at, size: size))
            at += size
        }
        parts = out
        total = at
    }

    /** The piece the byte at `offset` is in. */
    func part(at offset: Int64) -> Part? {
        parts.first { offset >= $0.start && offset < $0.start + $0.size }
    }

    /** A "sidx" box: how long and how big each piece is. */
    static func index(track: UInt32, sizes: [Int64], seconds: [Double]) -> Data {
        var d = Data()
        func put(_ v: UInt32) { withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) } }
        put(UInt32(32 + sizes.count * 12))
        d.append(contentsOf: Array("sidx".utf8))
        put(0)                                  // version, flags
        put(track)
        put(1_000_000)                          // ticks a second
        put(0)                                  // starts at 0
        put(0)                                  // the first piece follows at once
        put(UInt32(sizes.count))                // reserved (16 bits), count (16 bits)
        var time = 0.0, ticks: Int64 = 0
        for (size, s) in zip(sizes, seconds) {
            time += s
            let end = Int64((time * 1_000_000).rounded())
            put(UInt32(size))
            put(UInt32(clamping: end - ticks))
            put(0x9000_0000)                    // starts with a sync sample
            ticks = end
        }
        return d
    }
}
