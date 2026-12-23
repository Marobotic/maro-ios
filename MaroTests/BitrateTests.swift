import AVFoundation
import os
import XCTest

// StreamLoader is built here on its own: its two loggers, as plain ones.
func RLogger(category: String) -> Logger { Logger(subsystem: "dev.marobotic.maro.tests", category: category) }

final class ConsoleLog: @unchecked Sendable {
    static let shared = ConsoleLog()
    @discardableResult
    func log(_ tag: String, _ message: String) -> Int { print("[\(tag)] \(message)"); return 0 }
}

/** The bitrate shown is the one measured by the device making the sound. */
final class BitrateTests: XCTestCase {
    // -- as a remote -------------------------------------------------------

    func testRemoteShowsTheMeasuredNumberAsItIs() {
        // The server's own copy of this video is a ~129 file: it plays no part.
        let doc: [String: Any] = ["videoId": "6fVlX2AbW_U", "copy": "", "kbps": 256, "avg": 250, "at": 73.0, "tier": "", "measured": true]
        XCTAssertEqual(Bitrate.published(doc), MeasuredRate(kbps: 256, avg: 250, at: 73))
    }

    func testRemoteShowsNothingThatIsNotMeasured() {
        XCTAssertNil(Bitrate.published(nil))
        // An empty tier is not a measurement (handoff G2).
        XCTAssertNil(Bitrate.published(["videoId": "6fVlX2AbW_U", "copy": "", "kbps": 129, "tier": ""]))
        XCTAssertNil(Bitrate.published(["videoId": "6fVlX2AbW_U", "copy": "max.m4a", "kbps": 256, "tier": "max", "measured": false]))
        XCTAssertNil(Bitrate.published(["videoId": "", "kbps": 0, "measured": true]))
    }

    func testRemoteReadsTheServersJson() throws {
        let text = #"{"audio":{"videoId":"","copy":"","kbps":251,"avg":256,"at":null,"tier":"","inTier":null,"measured":true},"none":null}"#
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(Bitrate.published(doc["audio"] as? [String: Any]), MeasuredRate(kbps: 251, avg: 256, at: nil))
        XCTAssertNil(Bitrate.published(doc["none"] as? [String: Any]))
    }

    func testNumberOfAnotherSecondIsNotThisOnes() {
        XCTAssertTrue(Bitrate.matches(73, playhead: 75.5))
        XCTAssertTrue(Bitrate.matches(nil, playhead: 75.5))
        XCTAssertFalse(Bitrate.matches(73, playhead: 120))
    }

    // -- at the playhead ---------------------------------------------------

    func testRateAtThePlayhead() {
        let line = [0, 128, 256, 130, 0, 0, 0, 0, 200]
        XCTAssertNil(Bitrate.rate(line, at: 0.5), "nothing until a whole second is measured")
        XCTAssertEqual(Bitrate.rate(line, at: 2.9), MeasuredRate(kbps: 256, avg: 192, at: 2.9))
        XCTAssertEqual(Bitrate.rate(line, at: 4.2)?.kbps, 130, "a second still arriving shows the one before")
        XCTAssertNil(Bitrate.rate(line, at: 7), "a seek past what is measured shows nothing")
        XCTAssertNil(Bitrate.rate([], at: 3))
        XCTAssertNil(Bitrate.rate(line, at: .nan))
    }

    // -- what is sent ------------------------------------------------------

    func testPublishedBodyIsTheSameForEveryRoute() throws {
        // Server copy, saved file and YouTube have a video id; Spotify and SoundCloud none.
        for videoId in ["6fVlX2AbW_U", ""] {
            let body = try XCTUnwrap(Bitrate.body(MeasuredRate(kbps: 251, avg: 256, at: 73.04), videoId: videoId) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["videoId", "copy", "kbps", "avg", "at", "tier", "measured"])
            XCTAssertEqual(body["videoId"] as? String, videoId)
            XCTAssertEqual(body["copy"] as? String, "")
            XCTAssertEqual(body["tier"] as? String, "")
            XCTAssertEqual(body["kbps"] as? Int, 251)
            XCTAssertEqual(body["avg"] as? Int, 256)
            XCTAssertEqual(body["at"] as? Double, 73)
            XCTAssertEqual(body["measured"] as? Bool, true)
            XCTAssertEqual(Bitrate.published(body), MeasuredRate(kbps: 251, avg: 256, at: 73))
        }
        XCTAssertTrue(Bitrate.body(nil, videoId: "6fVlX2AbW_U") is NSNull)
    }

    func testSentOncePerSecondAndAtOnceOnAChange() {
        var s = RateSender()
        func r(_ kbps: Int, _ at: Double) -> MeasuredRate { MeasuredRate(kbps: kbps, avg: kbps, at: at) }
        XCTAssertEqual(s.next(now: 0, song: "1", rate: nil), .clear, "a new song starts with null")
        XCTAssertEqual(s.next(now: 0.5, song: "1", rate: nil), .nothing, "null is said once")
        XCTAssertEqual(s.next(now: 0.75, song: "1", rate: r(128, 0.5)), .rate(r(128, 0.5)), "the first second goes at once")
        XCTAssertEqual(s.next(now: 1.25, song: "1", rate: r(130, 1)), .nothing)
        XCTAssertEqual(s.next(now: 1.75, song: "1", rate: r(130, 1.5)), .rate(r(130, 1.5)))
        XCTAssertEqual(s.next(now: 1.9, song: "1", rate: r(99, 90)), .nothing, "never within 250 ms")
        XCTAssertEqual(s.next(now: 2.1, song: "1", rate: r(99, 90)), .rate(r(99, 90)), "a seek goes at once")
        XCTAssertEqual(s.next(now: 2.5, song: "2", rate: r(200, 0)), .clear, "the next song: null first")
        XCTAssertEqual(s.next(now: 2.8, song: "2", rate: r(200, 0.3)), .rate(r(200, 0.3)))
        XCTAssertEqual(s.next(now: 3.1, song: "2", rate: nil), .clear, "no song")
    }

    func testPauseSendsTheLastNumberOnceAndNeverNull() {
        var s = RateSender()
        func r(_ kbps: Int, _ at: Double) -> MeasuredRate { MeasuredRate(kbps: kbps, avg: 250, at: at) }
        XCTAssertEqual(s.next(now: 0, song: "1", rate: r(251, 72)), .rate(r(251, 72)))
        XCTAssertEqual(s.next(now: 0.4, song: "1", rate: r(251, 72.4), playing: false), .rate(r(251, 72.4)), "the paused playhead's, at once")
        for t in [0.7, 2, 30, 600] {
            XCTAssertEqual(s.next(now: t, song: "1", rate: r(251, 72.4), playing: false), .nothing, "kept, not repeated")
        }
        XCTAssertEqual(s.next(now: 601, song: "1", rate: r(199, 20), playing: false), .rate(r(199, 20)), "a seek while paused")
        XCTAssertEqual(s.next(now: 602, song: "1", rate: r(199, 20.1)), .rate(r(199, 20.1)), "plays on")
        // Said from the start again (a failed send) while paused: the number, no null.
        var again = RateSender()
        XCTAssertEqual(again.next(now: 9, song: "1", rate: r(251, 72.4), playing: false), .rate(r(251, 72.4)))
    }

    func testLastNumberIsHeldOverAPauseButNotIntoTheNextSong() {
        var h = RateHold()
        XCTAssertNil(h.next(now: 0, song: "1", measured: nil, position: 0.2, playing: true), "first second not measured")
        XCTAssertNil(h.next(now: 0, song: "1", measured: nil, position: 0.2, playing: false))
        let m = MeasuredRate(kbps: 251, avg: 250, at: 72)
        XCTAssertEqual(h.next(now: 1, song: "1", measured: m, position: 72, playing: true), m)
        XCTAssertEqual(h.next(now: 500, song: "1", measured: nil, position: 72.4, playing: false), MeasuredRate(kbps: 251, avg: 250, at: 72.4))
        XCTAssertNotNil(h.next(now: 501, song: "1", measured: nil, position: 73, playing: true))
        XCTAssertNil(h.next(now: 530, song: "1", measured: nil, position: 100, playing: true), "playing, and nothing measures it")
        _ = h.next(now: 531, song: "1", measured: m, position: 72, playing: true)
        XCTAssertNil(h.next(now: 532, song: "2", measured: nil, position: 0, playing: false), "a new song")
        _ = h.next(now: 533, song: "2", measured: m, position: 72, playing: true)
        XCTAssertNil(h.next(now: 534, song: "", measured: nil, position: 0, playing: false), "no song")
    }

    func testRemoteKeepsThePausedNumber() {
        XCTAssertFalse(Bitrate.expired(playing: false, silentFor: 3600))
        XCTAssertFalse(Bitrate.expired(playing: true, silentFor: 16))
        XCTAssertTrue(Bitrate.expired(playing: true, silentFor: 21))
        let paused = MeasuredRate(kbps: 251, avg: 250, at: 72.4), old = MeasuredRate(kbps: 180, avg: 250, at: 10)
        // Opened while the other device is paused: its number shows, however long ago it was said.
        XCTAssertEqual(Bitrate.remote(shown: nil, got: paused, playhead: 72.4, playing: false, silentFor: 3600), paused)
        XCTAssertNil(Bitrate.remote(shown: old, got: old, playhead: 72.4, playing: false, silentFor: 1), "another second's")
        XCTAssertEqual(Bitrate.remote(shown: paused, got: old, playhead: 73, playing: true, silentFor: 1), paused)
        XCTAssertNil(Bitrate.remote(shown: paused, got: old, playhead: 90, playing: true, silentFor: 6))
        XCTAssertNil(Bitrate.remote(shown: paused, got: nil, playhead: 72.4, playing: false, silentFor: 0), "null clears")
    }

    // -- counting ----------------------------------------------------------

    /** 128 kbps is 16000 bytes a second (the desktop's own test). */
    func testMp3FramesAreCountedPerSecond() {
        let (mp3, _) = Self.mp3(seconds: 12)
        let m = SampleMeter()
        for (at, chunk) in Self.chunks(mp3, 7001) { m.feed(chunk, at: at) }
        XCTAssertGreaterThanOrEqual(m.line.count, 11)
        for k in m.line { XCTAssertEqual(Double(k), 128, accuracy: 4) }
        // As AVPlayer asks: two bytes first, then from the start again, or on from there.
        for next in [0, 2] {
            let p = SampleMeter()
            p.feed(mp3.prefix(2), at: 0)
            p.feed(mp3.subdata(in: next..<mp3.count), at: Int64(next))
            XCTAssertEqual(p.line, m.line)
        }
        // Read again, in another order: counted once.
        let before = m.line
        for (at, chunk) in Self.chunks(mp3, 5000).reversed() { m.feed(chunk, at: at) }
        XCTAssertEqual(m.line, before)
    }

    func testMp3SeekIsMeasuredWhereItLands() {
        let (mp3, start) = Self.mp3(seconds: 60)
        let m = SampleMeter()
        m.feed(mp3.prefix(start + 16000 * 4), at: 0)
        let jump = start + 16000 * 30 + 123
        m.feed(mp3.subdata(in: jump..<(jump + 16000 * 4)), at: Int64(jump))
        XCTAssertEqual(Double(Bitrate.rate(m.line, at: 32)?.kbps ?? 0), 128, accuracy: 4)
        XCTAssertNil(Bitrate.rate(m.line, at: 20))
    }

    func testOrdinaryMp4MatchesTheFile() async throws {
        let file = try Self.m4a(seconds: 20)
        let want = try await Self.unwrap(RateMeter.count(file))
        let data = try Data(contentsOf: file)
        let m = SampleMeter()
        for (at, chunk) in Self.chunks(data, 9973) { m.feed(chunk, at: at) }
        Self.same(m.line, want)
    }

    func testFragmentedMp4MatchesTheFile() async throws {
        let hls = try await Self.fragmented(try Self.m4a(seconds: 20))
        let joined = hls.initial + hls.segments.reduce(Data(), +)
        let file = Self.temp("mp4")
        try joined.write(to: file)
        let want = try await Self.unwrap(RateMeter.count(file))
        let m = SampleMeter()
        for (at, chunk) in Self.chunks(joined, 8191) { m.feed(chunk, at: at) }
        Self.same(m.line, want)

        // A jump into the middle of a piece: measured from the next one on.
        let seek = SampleMeter()
        let from = hls.initial.count + hls.segments[0].count + hls.segments[1].count / 2
        seek.feed(hls.initial, at: 0)
        for (at, chunk) in Self.chunks(joined.subdata(in: from..<joined.count), 8191) { seek.feed(chunk, at: at + Int64(from)) }
        XCTAssertNil(Bitrate.rate(seek.line, at: 2))
        let late = want.count - 4
        XCTAssertEqual(Double(seek.line[late]), Double(want[late]), accuracy: 8)
    }

    // -- HLS joined into one stream ----------------------------------------

    func testPlaylistIsReadOrRefused() throws {
        let base = URL(string: "https://cdn.test/a/list.m3u8")!
        let text = "#EXTM3U\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:10.0078,\n0.m4s?x=1\n#EXTINF:4.5,\nhttps://other.test/1.m4s\n#EXT-X-ENDLIST\n"
        let list = try XCTUnwrap(JoinedStream.parse(text, base: base))
        XCTAssertEqual(list.map?.absoluteString, "https://cdn.test/a/init.mp4")
        XCTAssertEqual(list.pieces.map(\.url.absoluteString), ["https://cdn.test/a/0.m4s?x=1", "https://other.test/1.m4s"])
        XCTAssertEqual(list.pieces.map(\.seconds), [10.0078, 4.5])
        XCTAssertNil(JoinedStream.parse(text.replacingOccurrences(of: "#EXTM3U", with: "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"k\""), base: base))
        XCTAssertNil(JoinedStream.parse(text.replacingOccurrences(of: "#EXT-X-ENDLIST", with: ""), base: base))
    }

    /** The whole way: AVPlayer plays an HLS song through StreamLoader, seeks in it, and it is measured with nothing fetched twice. */
    func testHlsPlaysAndSeeksThroughTheLoaderAndIsMeasured() async throws {
        let hls = try await Self.fragmented(try Self.m4a(seconds: 40))
        var list = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:6\n#EXT-X-MAP:URI=\"init.mp4\"\n"
        StubServer.files = ["/init.mp4": hls.initial]
        for (i, s) in hls.segments.enumerated() {
            list += "#EXTINF:\(hls.seconds[i]),\n\(i).m4s\n"
            StubServer.files["/\(i).m4s"] = s
        }
        StubServer.files["/list.m3u8"] = Data((list + "#EXT-X-ENDLIST\n").utf8)
        StubServer.sent = 0
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubServer.self]
        let loader = StreamLoader(configuration: config)
        let asset = await loader.hlsAsset(URL(string: "https://cdn.test/list.m3u8")!, headers: [:])
        let meter = try XCTUnwrap(loader.meter(of: asset), "the playlist was not joined")

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        for _ in 0..<200 where item.status == .unknown { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(item.status, .readyToPlay, "\(String(describing: item.error))")
        XCTAssertEqual(item.duration.seconds, 40, accuracy: 1.5)

        let landed = await player.seek(to: CMTime(seconds: 25, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(landed)
        XCTAssertEqual(player.currentTime().seconds, 25, accuracy: 0.1)
        for _ in 0..<200 where Bitrate.rate(meter.line, at: 27) == nil { try await Task.sleep(nanoseconds: 50_000_000) }

        let file = Self.temp("mp4")
        try (hls.initial + hls.segments.reduce(Data(), +)).write(to: file)
        let want = try await Self.unwrap(RateMeter.count(file))
        let now = try XCTUnwrap(Bitrate.rate(meter.line, at: 27), "nothing measured after the seek: \(meter.line)")
        XCTAssertEqual(Double(now.kbps), Double(want[27]), accuracy: 8)
        print("HLS: \(StubServer.sent) bytes sent of a \(hls.segments.reduce(0) { $0 + $1.count }) byte song")
        player.replaceCurrentItem(with: nil)
    }

    /**
     * A song whose start is not on the phone is played from its first bytes:
     * the player is fed while the head is still arriving, it does not wait for
     * all of it (2-12 s of nothing on a slow line), and it plays on past the
     * head from the network.
     */
    func testASongNotOnThePhoneIsFedAsItsBytesArrive() async throws {
        let hls = try await Self.fragmented(try Self.m4a(seconds: 40))
        let song = hls.initial + hls.segments.reduce(Data(), +)
        XCTAssertGreaterThan(song.count, StreamLoader.headBytes + 64 * 1024, "the test song must be longer than a head")
        StubServer.files = ["/song.mp4": song]
        StubServer.sent = 0
        // A slow line: 8 KB every 50 ms, so the head takes 1.6 s to arrive.
        StubServer.pace = (8 * 1024, 0.05)
        defer { StubServer.pace = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubServer.self]
        let loader = StreamLoader(configuration: config)
        // The address hands out "the best copy"; the head's answer names the
        // file it is (here: /song-exact.mp4), and the rest must be asked there.
        StubServer.files["/song-exact.mp4"] = song
        StubServer.asked = []
        let asset = loader.asset(URL(string: "https://cdn.test/song.mp4")!, headers: [:],
                                 exact: { _ in URL(string: "https://cdn.test/song-exact.mp4") })

        // What the loader hands the player while the head is still arriving.
        // (How soon the player then calls itself ready is its own business:
        // the Mac one reads this whole test song first.)
        let fed = FedLog()
        loader.onStreamed = { fed.add($0) }

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        for _ in 0..<1000 where item.status == .unknown { try await Task.sleep(nanoseconds: 10_000_000) }
        let sentWhenReady = StubServer.sent
        XCTAssertEqual(item.status, .readyToPlay, "\(String(describing: item.error))")
        XCTAssertEqual(item.duration.seconds, 40, accuracy: 1.5)
        // Before, nothing reached the player until all 256 KB of the head had
        // arrived. Now its first bytes do, and more with every piece after.
        let pieces = fed.all
        let sentWhenRead = pieces.first ?? -1
        XCTAssertGreaterThan(pieces.count, 4, "the head reached the player in \(pieces.count) pieces: \(pieces.prefix(8))")
        XCTAssertGreaterThan(sentWhenRead, 0)
        XCTAssertLessThan(sentWhenRead, StreamLoader.headBytes / 4, "the player got nothing until \(sentWhenRead) bytes of the head were here")

        // Past the head: the rest comes from the network behind it.
        StubServer.pace = nil
        let landed = await player.seek(to: CMTime(seconds: 30, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(landed)
        XCTAssertEqual(player.currentTime().seconds, 30, accuracy: 0.1)
        // Only the head was asked of the changing address; all the rest of the file that answered it.
        let plain = StubServer.asked.filter { $0.path == "/song.mp4" }
        XCTAssertEqual(plain.map(\.from), [0], "\(StubServer.asked)")
        XCTAssertTrue(StubServer.asked.contains { $0.path == "/song-exact.mp4" && $0.from >= StreamLoader.headBytes }, "\(StubServer.asked)")
        print("streamed head: index read after \(sentWhenRead) bytes, ready to play after \(sentWhenReady) (a head is \(StreamLoader.headBytes))")
        player.replaceCurrentItem(with: nil)
    }

    /** A song the server does not have still fails as "not on the server" (the view model then asks for a copy). */
    func testASongTheServerDoesNotHaveFailsAsNotThere() async throws {
        StubServer.files = [:]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubServer.self]
        let loader = StreamLoader(configuration: config)
        let item = AVPlayerItem(asset: loader.asset(URL(string: "https://cdn.test/gone.mp4")!, headers: [:]))
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        for _ in 0..<500 where item.status == .unknown { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(item.status, .failed)
        let chain = sequence(first: item.error as NSError?) { $0?.userInfo[NSUnderlyingErrorKey] as? NSError }.compactMap { $0 }
        XCTAssertTrue(chain.contains { $0.code == -12938 || $0.localizedDescription.contains("404") }, "\(chain)")
        player.replaceCurrentItem(with: nil)
    }

    // -- made here ---------------------------------------------------------

    private static func unwrap(_ line: [Int]?) throws -> [Int] { try XCTUnwrap(line) }

    private static func same(_ got: [Int], _ want: [Int], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(want.count, 5, file: file, line: line)
        XCTAssertLessThanOrEqual(abs(got.count - want.count), 1, "\(got) \(want)", file: file, line: line)
        for (i, (a, b)) in zip(got, want).enumerated() {
            XCTAssertEqual(Double(a), Double(b), accuracy: 8, "second \(i)", file: file, line: line)
        }
        let n = min(got.count, want.count)
        XCTAssertEqual(Double(got.prefix(n).reduce(0, +)) / Double(n), Double(want.prefix(n).reduce(0, +)) / Double(n), accuracy: 3, file: file, line: line)
    }

    private static func temp(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bitrate-\(UUID().uuidString).\(ext)")
    }

    private static func chunks(_ d: Data, _ size: Int) -> [(Int64, Data)] {
        stride(from: 0, to: d.count, by: size).map { (Int64($0), d.subdata(in: $0..<min(d.count, $0 + size))) }
    }

    /** 128 kbps frames behind an ID3 tag and an "Info" frame; and where the sound starts. */
    private static func mp3(seconds: Int) -> (Data, Int) {
        var d = Data([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 2, 0]) + Data(count: 256)
        var info = [UInt8](repeating: 0, count: 417)
        info.replaceSubrange(0..<4, with: [0xff, 0xfb, 0x90, 0])
        info.replaceSubrange(36..<40, with: Array("Info".utf8))
        d.append(contentsOf: info)
        let start = d.count
        var owed = 0.0
        for _ in 0..<Int(Double(seconds) * 44100 / 1152) {
            owed += 144.0 * 128_000 / 44100 - 417
            let pad = owed >= 1
            if pad { owed -= 1 }
            var f = [UInt8](repeating: 0x55, count: pad ? 418 : 417)
            f.replaceSubrange(0..<4, with: [0xff, 0xfb, pad ? 0x92 : 0x90, 0])
            d.append(contentsOf: f)
        }
        return (d, start)
    }

    /** An AAC file that is quiet, then noisy, so its seconds differ. */
    private static func m4a(seconds: Int) throws -> URL {
        let url = temp("m4a")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2,
                                       AVEncoderBitRateKey: 160_000, AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Variable]
        let out = try AVAudioFile(forWriting: url, settings: settings)
        var rng = SystemRandomNumberGenerator()
        for s in 0..<seconds {
            let buf = AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: 44100)!
            buf.frameLength = 44100
            let noise: Float = (s / 3) % 2 == 0 ? 0.002 : 0.4
            for c in 0..<2 {
                for i in 0..<44100 {
                    buf.floatChannelData![c][i] = 0.1 * sinf(Float(i) * 0.06) + Float.random(in: -noise...noise, using: &rng)
                }
            }
            try out.write(from: buf)
        }
        return url
    }

    private struct Fragments { var initial = Data(); var segments: [Data] = []; var seconds: [Double] = [] }

    private final class Collector: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
        var out = Fragments()
        func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
            if segmentType == .initialization {
                out.initial = data
            } else {
                out.segments.append(data)
                out.seconds.append(segmentReport?.trackReports.first?.duration.seconds ?? 0)
            }
        }
    }

    /** The same samples as an HLS stream's init segment and pieces (as SoundCloud serves them). */
    private static func fragmented(_ file: URL) async throws -> Fragments {
        let asset = AVURLAsset(url: file)
        let track = try await asset.loadTracks(withMediaType: .audio)[0]
        let hint = try await track.load(.formatDescriptions)[0]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 6, preferredTimescale: 1)
        writer.initialSegmentStartTime = .zero
        let collector = Collector()
        writer.delegate = collector
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
        writer.add(input)
        XCTAssertTrue(reader.startReading())
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        while let sample = output.copyNextSampleBuffer() {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            input.append(sample)
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        XCTAssertGreaterThan(collector.out.segments.count, 2)
        return collector.out
    }
}

/** What StreamLoader.onStreamed reported, in order. */
private final class FedLog: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Int] = []
    func add(_ n: Int) { lock.lock(); seen.append(n); lock.unlock() }
    var all: [Int] { lock.lock(); defer { lock.unlock() }; return seen }
}

/** A CDN in memory that answers ranges. */
private final class StubServer: URLProtocol {
    static var files: [String: Data] = [:]
    static var sent = 0
    /** Every request answered: its path and where its range starts (0 without one). */
    static var asked: [(path: String, from: Int)] = []
    /** A slow line: this many bytes, then this long a wait, until all are sent (nil: all at once). */
    static var pace: (bytes: Int, every: TimeInterval)?
    private static let slow = DispatchQueue(label: "stub.slow")
    private var body = Data()
    private var at = 0
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.slow.async { self.stopped = true } }

    /** The next piece of a paced answer (on `slow`). */
    private func step(_ pace: (bytes: Int, every: TimeInterval)) {
        if stopped { return }
        if at >= body.count { client?.urlProtocolDidFinishLoading(self); return }
        let piece = body.subdata(in: at..<min(body.count, at + pace.bytes))
        at += piece.count
        Self.sent += piece.count
        client?.urlProtocol(self, didLoad: piece)
        Self.slow.asyncAfter(deadline: .now() + pace.every) { self.step(pace) }
    }

    override func startLoading() {
        let url = request.url!
        guard var data = Self.files[url.path] else {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var code = 200
        var headers: [String: String] = [:]
        let wanted = request.value(forHTTPHeaderField: "Range")?.dropFirst(6).split(separator: "-").compactMap({ Int($0) }) ?? []
        Self.asked.append((url.path, wanted.first ?? 0))
        if let range = request.value(forHTTPHeaderField: "Range")?.dropFirst(6).split(separator: "-").compactMap({ Int($0) }), range.count == 2 {
            code = 206
            let total = data.count, last = min(range[1], total - 1)
            headers["Content-Range"] = "bytes \(range[0])-\(last)/\(total)"
            data = data.subdata(in: range[0]..<(last + 1))
        }
        headers["Content-Length"] = "\(data.count)"
        if let pace = Self.pace {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            body = data
            Self.slow.async { self.step(pace) }
            return
        }
        Self.sent += data.count
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
