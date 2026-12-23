import AVFoundation
import Foundation
import os

private let slog = RLogger(category: "Stream")

/**
 * The start of a song, on the phone before the tap - the iPhone's version of
 * the Android app's ExoPlayer cache.
 *
 * A song from the droplet (or YouTube's own stream) took 2-8 s to start on
 * 4G: AVPlayer reads the head of the file (the index and the first seconds)
 * in several round trips before it plays. Here the first `headBytes` of the
 * songs on screen and next in the queue are fetched ahead with one request
 * each, and the player reads through this loader: what is in the head comes
 * from memory at once, the rest streams from the network behind it.
 *
 * A head that is not here yet when the song is tapped is not waited for: the
 * player is fed its bytes as they arrive (HeadFetch), so the song sounds
 * from the first of them and the rest loads behind what is playing. Before,
 * the whole head had to be here first: quick on a good line, seconds of
 * nothing on a slow one.
 *
 * Every byte the player gets passes here, so this is also where a stream's
 * real bitrate is counted (SampleMeter): see `meter(of:)`.
 */
final class StreamLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = StreamLoader()

    /** About 8 s of 256 kbps audio, past the index and the first fragment. */
    static let headBytes = 256 * 1024
    private static let scheme = "jbstream"
    private static let keep = 60

    /**
     * `exact` names the file an answer came from, as an address that only
     * ever gives that file's bytes. An address that hands out "the best copy"
     * (the droplet's plain one) changes file when a better copy is stored;
     * the rest of a song asked there would then be another encode's bytes
     * joined to this one's start: noise or silence under a moving playhead
     * (2026-12-22, songs fetched for the play: the 130 kbps file, then the
     * 257 kbps one a minute later). So everything after the head is asked of
     * the exact address the head named.
     */
    typealias Exact = @Sendable (HTTPURLResponse) -> URL?
    private struct Source { let url: URL; let headers: [String: String]; let exact: Exact? }
    private struct Head { let data: Data; let total: Int64; var exact: URL? = nil }

    let queue = DispatchQueue(label: "dev.marobotic.maro.stream")
    private let lock = NSLock()
    private var sources: [String: Source] = [:]
    private var heads: [String: Head] = [:]
    private var headOrder: [String] = []
    /**
     * A head on its way. `done` is changed under `lock`; the rest only on
     * `queue`, where the session and the player both call.
     */
    private final class HeadFetch {
        var data = Data()
        /** The whole file's size, once the answer's headers said it (-1 before). */
        var total: Int64 = -1
        var status = 0
        var done: [(Head?) -> Void] = []
        /** The exact file that is answering (Source.exact), nil when it cannot be named. */
        var exact: URL?
        /** The player's requests being fed from `data` as it grows. */
        var waiters: [Waiter] = []
    }
    private struct Waiter {
        let loading: AVAssetResourceLoadingRequest
        let feed: Feed?
        let asked: Date
    }
    private var fetching: [String: HeadFetch] = [:]
    /**
     * Told each time the player is handed a piece of a head that is still
     * arriving: how much of the head was here at that moment (on `queue`).
     * The tests read it; nothing in the app does.
     */
    var onStreamed: ((Int) -> Void)?
    /** URLSession task id -> the head it fetches (queue only). */
    private var headTasks: [Int: String] = [:]
    private var running = 0
    /** Asked and answered 404: not on the droplet (the player's failure says so). */
    private var missing: Set<String> = []
    private var waiting: [String] = []

    /** One asset's own share: what it was served, and the pieces it is joined from (HLS). */
    private final class Feed {
        let meter = SampleMeter()
        let joined: JoinedStream?
        let head: Head?
        /** The exact file this asset's head came from (queue only). */
        var exact: URL?
        init(joined: JoinedStream? = nil, head: Head? = nil) {
            self.joined = joined
            self.head = head
        }
    }
    /** By the asset's number; each Feed lives as long as its asset. */
    private let feeds = NSMapTable<NSString, Feed>.strongToWeakObjects()
    private static var feedKey: UInt8 = 0

    private let config: URLSessionConfiguration
    /** For heads, playlists and sizes; the player's own requests use `session`. */
    private let plain: URLSession

    /** `configuration` is for tests, which answer the requests themselves. */
    init(configuration: URLSessionConfiguration? = nil) {
        config = configuration ?? .default
        plain = configuration.map { URLSession(configuration: $0) } ?? .shared
        super.init()
    }

    private lazy var session: URLSession = {
        let ops = OperationQueue()
        ops.underlyingQueue = queue
        ops.maxConcurrentOperationCount = 1
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: ops)
    }()

    // -- the asset ---------------------------------------------------------

    /** An asset that plays `url` through the head kept here. */
    func asset(_ url: URL, headers: [String: String], exact: Exact? = nil) -> AVURLAsset {
        asset(url, headers: headers, feed: Feed(), exact: exact)
    }

    private func asset(_ url: URL, headers: [String: String], feed: Feed, exact: Exact? = nil) -> AVURLAsset {
        let key = url.absoluteString, id = UUID().uuidString
        lock.lock()
        sources[key] = Source(url: url, headers: headers, exact: exact)
        feeds.setObject(feed, forKey: id as NSString)
        lock.unlock()
        var c = URLComponents()
        c.scheme = Self.scheme
        c.host = "stream"
        c.queryItems = [URLQueryItem(name: "u", value: key), URLQueryItem(name: "n", value: id)]
        let asset = AVURLAsset(url: c.url!)
        objc_setAssociatedObject(asset, &Self.feedKey, feed, .OBJC_ASSOCIATION_RETAIN)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    /** The address `asset` plays (the `url` it was made for); nil for one that does not play through here. */
    static func source(of asset: AVURLAsset) -> String? {
        guard asset.url.scheme == scheme else { return nil }
        return URLComponents(url: asset.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "u" }?.value
    }

    /**
     * A stream that answered with an error page past its first bytes (YouTube
     * gives the head, then 403 for every later range): its address and the
     * HTTP status, on the main queue. The player moves the song elsewhere at
     * once instead of playing out the head and stalling.
     */
    var onRefused: (@MainActor (URL, Int) -> Void)?
    /** HTTP status of a player request that got an error page, by task (queue only). */
    private var refused: [Int: Int] = [:]

    /** What `asset` was measured to be so far; nil for one that does not play through here. */
    func meter(of asset: AVAsset) -> SampleMeter? {
        (objc_getAssociatedObject(asset, &Self.feedKey) as? Feed)?.meter
    }

    /**
     * An HLS song as one joined file (JoinedStream), so its bytes pass here
     * too. The playlist, the init segment, the first piece and each piece's
     * size are asked for first (about two round trips). A playlist that cannot
     * be joined plays as plain HLS, and no bitrate is shown for it.
     */
    func hlsAsset(_ playlist: URL, headers: [String: String]) async -> AVURLAsset {
        do {
            let (joined, first) = try await withThrowingTaskGroup(of: (JoinedStream, Data).self) { group in
                group.addTask { try await self.join(playlist, headers) }
                group.addTask {
                    try await Task.sleep(nanoseconds: 4_000_000_000)
                    throw URLError(.timedOut)
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            let head = Head(data: joined.lead + first, total: joined.total)
            return asset(playlist, headers: headers, feed: Feed(joined: joined, head: head))
        } catch {
            ConsoleLog.shared.log("StreamLoader", "HLS plays unmeasured, its pieces could not be joined: \(error.localizedDescription)")
            return AVURLAsset(url: playlist)
        }
    }

    private func join(_ url: URL, _ headers: [String: String]) async throws -> (JoinedStream, Data) {
        let text = String(decoding: try await get(url, headers).0, as: UTF8.self)
        guard let list = JoinedStream.parse(text, base: url) else { throw URLError(.cannotParseResponse) }
        async let initial = list.map == nil ? Data() : get(list.map!, headers).0
        async let opening = get(list.pieces[0].url, headers).0
        var sizes = [Int64](repeating: 0, count: list.pieces.count)
        try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
            for i in list.pieces.indices.dropFirst() {
                let piece = list.pieces[i].url
                group.addTask {
                    // One byte, for the answer's "bytes 0-0/<size>".
                    let (_, http) = try await self.get(piece, headers, range: "bytes=0-0")
                    guard http.statusCode == 206, let size = Self.total(http) else { throw URLError(.badServerResponse) }
                    return (i, size)
                }
            }
            for try await (i, size) in group { sizes[i] = size }
        }
        let first = try await opening
        sizes[0] = Int64(first.count)
        guard let joined = JoinedStream(playlist: list, initSegment: try await initial, sizes: sizes, first: first) else {
            throw URLError(.cannotParseResponse)
        }
        return (joined, first)
    }

    private func get(_ url: URL, _ headers: [String: String], range: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url, timeoutInterval: 5)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        let (data, resp) = try await plain.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    /** The whole file's size, from a ranged answer. */
    private static func total(_ http: HTTPURLResponse) -> Int64? {
        http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
    }

    /** Whether the start of `url` is on the phone. */
    func hasHead(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return heads[url.absoluteString] != nil
    }

    // -- fetching heads ahead ---------------------------------------------

    /** Fetch the start of `url` in the background, three at a time. */
    func prefetch(_ url: URL, headers: [String: String], exact: Exact? = nil) {
        let key = url.absoluteString
        lock.lock()
        sources[key] = Source(url: url, headers: headers, exact: exact)
        let skip = heads[key] != nil || fetching[key] != nil || waiting.contains(key)
        if !skip { waiting.append(key) }
        lock.unlock()
        if !skip { queue.async { self.pump() } }
    }

    /** Ahead-of-time fetches waiting for a slot are dropped: a tap comes first. */
    func dropWaiting() {
        lock.lock(); waiting.removeAll(); lock.unlock()
    }

    private func pump() {
        while true {
            lock.lock()
            guard running < 3, !waiting.isEmpty else { lock.unlock(); return }
            let key = waiting.removeFirst()
            running += 1
            lock.unlock()
            fetchHead(key) { _ in
                self.lock.lock(); self.running -= 1; self.lock.unlock()
                self.pump()
            }
        }
    }

    /**
     * The head of `key`: from memory, or one ranged request. Calls back on
     * `queue` once all of it is here. `waiter` is a request of the player's
     * for a song whose head is not here: it is fed as the bytes arrive.
     * Always called on `queue` (the player's requests, the pump and the
     * session all run there), so a head cannot end between a request being
     * added to it here and being fed.
     */
    private func fetchHead(_ key: String, feeding waiter: Waiter? = nil, _ done: @escaping (Head?) -> Void) {
        lock.lock()
        if let h = heads[key] {
            lock.unlock()
            if let waiter { serve(waiter.loading, key: key, head: h, feed: waiter.feed) }
            queue.async { done(h) }
            return
        }
        if let f = fetching[key] {
            f.done.append(done)
            lock.unlock()
            if let waiter {
                f.waiters.append(waiter)
                feedWaiters(f, key: key)
            }
            return
        }
        guard let src = sources[key] else {
            lock.unlock()
            if let waiter { fail(waiter.loading, key: key) }
            queue.async { done(nil) }
            return
        }
        let f = HeadFetch()
        f.done = [done]
        if let waiter { f.waiters.append(waiter) }
        fetching[key] = f
        lock.unlock()
        var req = URLRequest(url: src.url, timeoutInterval: 15)
        for (k, v) in src.headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-\(Self.headBytes - 1)", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: req)
        task.priority = URLSessionTask.highPriority
        headTasks[task.taskIdentifier] = key
        task.resume()
    }

    /**
     * Hand each waiting request of the player's what has arrived of the head
     * since it was last fed (queue only). One that has all it asked for is
     * finished; one that wants bytes past the head goes on from the network.
     */
    private func feedWaiters(_ f: HeadFetch, key: String) {
        // Nothing can be said before the file's size is known, nor its type
        // before its first bytes are here.
        guard f.total > 0, f.data.count >= 4 else { return }
        let have = Int64(f.data.count)
        f.waiters.removeAll { w in
            let loading = w.loading
            if loading.isCancelled || loading.isFinished { return true }
            if let exact = f.exact { w.feed?.exact = exact }
            if let info = loading.contentInformationRequest, info.contentType == nil {
                info.contentType = (SampleMeter.isMp3(f.data) ? AVFileType.mp3 : .m4a).rawValue
                info.contentLength = f.total
                info.isByteRangeAccessSupported = true
                slog.info("head streaming: first bytes in \(Int(Date().timeIntervalSince(w.asked) * 1000)) ms (\(f.data.count) bytes so far)")
            }
            guard let data = loading.dataRequest else { loading.finishLoading(); return true }
            let end = data.requestsAllDataToEndOfResource ? f.total : min(f.total, data.requestedOffset + Int64(data.requestedLength))
            // Past the head (the end of the file, a seek): its own request.
            if data.currentOffset >= Int64(Self.headBytes) {
                self.fetchOn(loading, data, end: end, key: key, feed: w.feed)
                return true
            }
            let upTo = min(end, have)
            if upTo > data.currentOffset {
                let start = data.currentOffset
                let bytes = f.data.subdata(in: Int(start)..<Int(upTo))
                w.feed?.meter.feed(bytes, at: start)
                data.respond(with: bytes)
                self.onStreamed?(f.data.count)
            }
            if data.currentOffset >= end { loading.finishLoading(); return true }
            return false
        }
    }

    /** The answer to a head's request began (queue only). False: not audio, it is cancelled. */
    private func headAnswered(_ key: String, _ response: URLResponse) -> Bool {
        lock.lock(); let f = fetching[key]; let name = sources[key]?.exact; lock.unlock()
        guard let f, let http = response as? HTTPURLResponse else { return false }
        f.status = http.statusCode
        if http.statusCode == 200 || http.statusCode == 206 { f.exact = name?(http) }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            ConsoleLog.shared.log("StreamLoader", "GET \(http.url?.path ?? "head") HTTP \(http.statusCode)")
            if http.statusCode == 404 { lock.lock(); missing.insert(key); lock.unlock() }
            return false
        }
        if http.statusCode == 206 {
            f.total = Self.total(http) ?? -1
        } else if http.expectedContentLength > 0 {
            f.total = http.expectedContentLength
        }
        return true
    }

    /** A head's request is over (queue only): kept if any of it came, and whoever waited is told. */
    private func headEnded(_ key: String, _ error: Error?) {
        lock.lock(); let f = fetching[key]; let path = sources[key]?.url.path ?? "head"; lock.unlock()
        guard let f else { return }
        if let error, (error as NSError).code != NSURLErrorCancelled || f.status == 0 {
            ConsoleLog.shared.log("StreamLoader", "GET \(path) failed: \(error.localizedDescription)")
        }
        var head: Head?
        let ok = f.status == 200 || f.status == 206
        if ok && !f.data.isEmpty && (error == nil || f.total > 0) {
            // Cut short by a dropped connection: what came is still the start
            // of the song, and the player goes on from the network after it.
            head = Head(data: f.data, total: f.total > 0 ? f.total : Int64(f.data.count), exact: f.exact)
        }
        lock.lock()
        if let head {
            heads[key] = head
            headOrder.removeAll { $0 == key }
            headOrder.append(key)
            while headOrder.count > Self.keep { heads.removeValue(forKey: headOrder.removeFirst()) }
        }
        fetching.removeValue(forKey: key)
        let callbacks = f.done
        f.done = []
        lock.unlock()
        let waiters = f.waiters
        f.waiters = []
        for w in waiters where !w.loading.isCancelled && !w.loading.isFinished {
            if let head {
                serve(w.loading, key: key, head: head, feed: w.feed)
            } else {
                fail(w.loading, key: key)
            }
        }
        callbacks.forEach { $0(head) }
    }

    /** The song's start could not be had: the player hears whether it is not on the droplet (404) or did not start. */
    private func fail(_ loading: AVAssetResourceLoadingRequest, key: String) {
        // CoreMedia's code for an HTTP 404, which PhonePlayer reads as "not on the droplet".
        lock.lock(); let gone = missing.remove(key) != nil; lock.unlock()
        loading.finishLoading(with: NSError(domain: "dev.marobotic.maro.stream", code: gone ? -12938 : -1,
                                            userInfo: [NSLocalizedDescriptionKey: gone ? "404 not on the server" : "The stream did not start"]))
    }

    // -- serving the player ------------------------------------------------

    private struct Pending {
        let request: AVAssetResourceLoadingRequest
        let end: Int64
        let key: String
        let feed: Feed?
        /** Where this answer starts in the file. */
        let from: Int64
    }
    private var pending: [Int: Pending] = [:]   // URLSession task id -> request (queue only)

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let key = items.first(where: { $0.name == "u" })?.value
        else { return false }
        let id = items.first { $0.name == "n" }?.value ?? ""
        lock.lock()
        let had = heads[key] != nil
        let feed = feeds.object(forKey: id as NSString)
        lock.unlock()
        if let head = feed?.head {
            serve(loadingRequest, key: key, head: head, feed: feed)
            return true
        }
        let asked = Date()
        if had {
            // On the phone already: all of it at once.
            fetchHead(key) { head in
                if loadingRequest.contentInformationRequest != nil {
                    slog.info("head on the phone in \(Int(Date().timeIntervalSince(asked) * 1000)) ms (\(head?.data.count ?? -1) bytes)")
                }
                guard let head else { return self.fail(loadingRequest, key: key) }
                self.serve(loadingRequest, key: key, head: head, feed: feed)
            }
            return true
        }
        // Not here yet: the player gets its bytes as they arrive (feedWaiters),
        // and is finished or failed when the head's request ends (headEnded).
        let info = loadingRequest.contentInformationRequest != nil
        fetchHead(key, feeding: Waiter(loading: loadingRequest, feed: feed, asked: asked)) { head in
            if info {
                slog.info("head fetched in \(Int(Date().timeIntervalSince(asked) * 1000)) ms (\(head?.data.count ?? -1) bytes)")
            }
        }
        return true
    }

    private func serve(_ loading: AVAssetResourceLoadingRequest, key: String, head: Head, feed: Feed?) {
        if loading.isCancelled { return }
        if let exact = head.exact { feed?.exact = exact }
        if let info = loading.contentInformationRequest {
            info.contentType = (SampleMeter.isMp3(head.data) ? AVFileType.mp3 : .m4a).rawValue
            info.contentLength = head.total
            info.isByteRangeAccessSupported = true
        }
        guard let data = loading.dataRequest else { loading.finishLoading(); return }
        let start = data.currentOffset
        let end = data.requestsAllDataToEndOfResource ? head.total : min(head.total, data.requestedOffset + Int64(data.requestedLength))
        if start < Int64(head.data.count) {
            let upTo = min(end, Int64(head.data.count))
            let bytes = head.data.subdata(in: Int(start)..<Int(upTo))
            feed?.meter.feed(bytes, at: start)
            data.respond(with: bytes)
        }
        fetchOn(loading, data, end: end, key: key, feed: feed)
    }

    /** The bytes after what `loading` has, from the network: all of them, or the next piece's of a joined stream. */
    private func fetchOn(_ loading: AVAssetResourceLoadingRequest, _ data: AVAssetResourceLoadingDataRequest, end: Int64, key: String, feed: Feed?) {
        let from = data.currentOffset
        if from >= end { loading.finishLoading(); return }
        lock.lock()
        let src = sources[key]
        lock.unlock()
        guard let src else { loading.finishLoading(with: URLError(.cannotLoadFromNetwork)); return }
        // The file the head came from, by its own address when it has one.
        var url = feed?.exact ?? src.url, first = from, last = end - 1
        if let joined = feed?.joined {
            guard let part = joined.part(at: from) else { loading.finishLoading(with: URLError(.cannotLoadFromNetwork)); return }
            url = part.url
            first = from - part.start
            last = min(end, part.start + part.size) - part.start - 1
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        for (k, v) in src.headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=\(first)-\(last)", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: req)
        task.priority = URLSessionTask.highPriority
        pending[task.taskIdentifier] = Pending(request: loading, end: end, key: key, feed: feed, from: from)
        task.resume()
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        for (id, p) in pending where p.request === loadingRequest {
            pending.removeValue(forKey: id)
            session.getAllTasks { tasks in tasks.first { $0.taskIdentifier == id }?.cancel() }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if let key = headTasks[dataTask.taskIdentifier] {
            lock.lock(); let f = fetching[key]; lock.unlock()
            guard let f else { return dataTask.cancel() }
            f.data.append(data)
            feedWaiters(f, key: key)
            return
        }
        guard let p = pending[dataTask.taskIdentifier] else { return dataTask.cancel() }
        if p.request.isCancelled { pending.removeValue(forKey: dataTask.taskIdentifier); return dataTask.cancel() }
        guard let asked = p.request.dataRequest else { return }
        p.feed?.meter.feed(data, at: asked.currentOffset)
        asked.respond(with: data)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let key = headTasks[dataTask.taskIdentifier] {
            return completionHandler(headAnswered(key, response) ? .allow : .cancel)
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 && http.statusCode != 206 {
            ConsoleLog.shared.log("StreamLoader", "GET \(response.url?.path ?? "stream") HTTP \(http.statusCode)")
            refused[dataTask.taskIdentifier] = http.statusCode
            // An error page is not audio: neither the player nor the meter gets it.
            return completionHandler(.cancel)
        }
        if let p = pending[dataTask.taskIdentifier], p.feed?.joined != nil, (response as? HTTPURLResponse)?.statusCode != 206 {
            return completionHandler(.cancel)   // a whole piece where part of one was asked for
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let key = headTasks.removeValue(forKey: task.taskIdentifier) { return headEnded(key, error) }
        let status = refused.removeValue(forKey: task.taskIdentifier)
        guard let p = pending.removeValue(forKey: task.taskIdentifier), !p.request.isCancelled else { return }
        if let status {
            // Refused, not cancelled: the player hears why, and the view model moves the song.
            lock.lock(); let url = sources[p.key]?.url; lock.unlock()
            p.request.finishLoading(with: NSError(domain: "dev.marobotic.maro.stream", code: status,
                                                  userInfo: [NSLocalizedDescriptionKey: "HTTP \(status) from \(url?.host ?? "the stream")"]))
            if let url, let report = onRefused {
                DispatchQueue.main.async { MainActor.assumeIsolated { report(url, status) } }
            }
            return
        }
        if let error {
            ConsoleLog.shared.log("StreamLoader", "stream request failed: \(error.localizedDescription)")
            p.request.finishLoading(with: error)
        } else if let data = p.request.dataRequest, p.feed?.joined != nil, data.currentOffset > p.from {
            fetchOn(p.request, data, end: p.end, key: p.key, feed: p.feed)      // the next piece
        } else {
            p.request.finishLoading()
        }
    }
}
