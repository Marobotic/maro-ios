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
 * Every byte the player gets passes here, so this is also where a stream's
 * real bitrate is counted (SampleMeter): see `meter(of:)`.
 */
final class StreamLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = StreamLoader()

    /** About 8 s of 256 kbps audio, past the index and the first fragment. */
    static let headBytes = 256 * 1024
    private static let scheme = "jbstream"
    private static let keep = 60

    private struct Source { let url: URL; let headers: [String: String] }
    private struct Head { let data: Data; let total: Int64 }

    let queue = DispatchQueue(label: "dev.marobotic.maro.stream")
    private let lock = NSLock()
    private var sources: [String: Source] = [:]
    private var heads: [String: Head] = [:]
    private var headOrder: [String] = []
    private var fetching: [String: [(Head?) -> Void]] = [:]
    private var running = 0
    /** Asked and answered 404: not on the droplet (the player's failure says so). */
    private var missing: Set<String> = []
    private var waiting: [String] = []

    /** One asset's own share: what it was served, and the pieces it is joined from (HLS). */
    private final class Feed {
        let meter = SampleMeter()
        let joined: JoinedStream?
        let head: Head?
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
    func asset(_ url: URL, headers: [String: String]) -> AVURLAsset {
        asset(url, headers: headers, feed: Feed())
    }

    private func asset(_ url: URL, headers: [String: String], feed: Feed) -> AVURLAsset {
        let key = url.absoluteString, id = UUID().uuidString
        lock.lock()
        sources[key] = Source(url: url, headers: headers)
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
    func prefetch(_ url: URL, headers: [String: String]) {
        let key = url.absoluteString
        lock.lock()
        sources[key] = Source(url: url, headers: headers)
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

    /** The head of `key`: from memory, or one ranged request. Calls back on `queue`. */
    private func fetchHead(_ key: String, _ done: @escaping (Head?) -> Void) {
        lock.lock()
        if let h = heads[key] { lock.unlock(); queue.async { done(h) }; return }
        if fetching[key] != nil { fetching[key]!.append(done); lock.unlock(); return }
        guard let src = sources[key] else { lock.unlock(); queue.async { done(nil) }; return }
        fetching[key] = [done]
        lock.unlock()
        var req = URLRequest(url: src.url, timeoutInterval: 15)
        for (k, v) in src.headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-\(Self.headBytes - 1)", forHTTPHeaderField: "Range")
        let task = plain.dataTask(with: req) { data, response, error in
            var head: Head?
            if let http = response as? HTTPURLResponse, http.statusCode != 200 && http.statusCode != 206 {
                ConsoleLog.shared.log("StreamLoader", "GET \(src.url.path) HTTP \(http.statusCode)")
            } else if let error {
                ConsoleLog.shared.log("StreamLoader", "GET \(src.url.path) failed: \(error.localizedDescription)")
            }
            if (response as? HTTPURLResponse)?.statusCode == 404 {
                self.lock.lock(); self.missing.insert(key); self.lock.unlock()
            }
            if let data, let http = response as? HTTPURLResponse, http.statusCode == 200 || http.statusCode == 206 {
                var total = Int64(data.count)
                if http.statusCode == 206, let range = http.value(forHTTPHeaderField: "Content-Range"),
                   let slash = range.lastIndex(of: "/"), let n = Int64(range[range.index(after: slash)...]) {
                    total = n
                }
                head = Head(data: data, total: total)
            }
            self.lock.lock()
            if let head {
                self.heads[key] = head
                self.headOrder.removeAll { $0 == key }
                self.headOrder.append(key)
                while self.headOrder.count > Self.keep { self.heads.removeValue(forKey: self.headOrder.removeFirst()) }
            }
            let callbacks = self.fetching.removeValue(forKey: key) ?? []
            self.lock.unlock()
            self.queue.async { callbacks.forEach { $0(head) } }
        }
        task.priority = URLSessionTask.highPriority
        task.resume()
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
        fetchHead(key) { head in
            if loadingRequest.contentInformationRequest != nil {
                slog.info("head \(had ? "on the phone" : "fetched", privacy: .public) in \(Int(Date().timeIntervalSince(asked) * 1000)) ms (\(head?.data.count ?? -1) bytes)")
            }
            guard let head else {
                // CoreMedia's code for an HTTP 404, which PhonePlayer reads as "not on the droplet".
                self.lock.lock(); let gone = self.missing.remove(key) != nil; self.lock.unlock()
                loadingRequest.finishLoading(with: NSError(domain: "dev.marobotic.maro.stream", code: gone ? -12938 : -1,
                                                           userInfo: [NSLocalizedDescriptionKey: gone ? "404 not on the server" : "The stream did not start"]))
                return
            }
            self.serve(loadingRequest, key: key, head: head, feed: feed)
        }
        return true
    }

    private func serve(_ loading: AVAssetResourceLoadingRequest, key: String, head: Head, feed: Feed?) {
        if loading.isCancelled { return }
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
        var url = src.url, first = from, last = end - 1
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
        guard let p = pending[dataTask.taskIdentifier] else { return dataTask.cancel() }
        if p.request.isCancelled { pending.removeValue(forKey: dataTask.taskIdentifier); return dataTask.cancel() }
        guard let asked = p.request.dataRequest else { return }
        p.feed?.meter.feed(data, at: asked.currentOffset)
        asked.respond(with: data)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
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
