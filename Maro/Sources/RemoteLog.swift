import Foundation
import os
import UIKit

/**
 * Every log line, sent to the server as it happens (POST /cache/logs), so a
 * song that stops on the phone at uni can be read back afterwards.
 *
 * Lines wait in memory (2000 at most, the oldest dropped) and go up in one
 * request at most every second, 100 at a time. A failed request keeps them
 * and tries again later; nothing here ever blocks playback. A background task
 * gives the last lines time to leave when the app goes to the background.
 */
final class RemoteLog: @unchecked Sendable {
    static let shared = RemoteLog()

    /** Read on each send: the account session (nil: sent as anonymous) and this device's id. */
    var session: () -> String? = { nil }
    var device: () -> String = { "" }

    private let lock = NSLock()
    private var queue: [[String: Any]] = []
    private var sending = false
    private var scheduled = false
    private var failures = 0
    private let worker = DispatchQueue(label: "dev.marobotic.maro.remotelog")
    private static let cap = 2000
    private static let batch = 100

    private let app: String = {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(v) (\(b))"
    }()

    private lazy var http: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 15
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    private init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.flushInBackground()
        }
    }

    func add(level: String, area: String, msg: String, details: String = "", track: String = "") {
        var line: [String: Any] = ["at": Int64(Date().timeIntervalSince1970 * 1000), "level": level, "area": area, "msg": msg]
        if !details.isEmpty { line["details"] = details }
        if !track.isEmpty { line["track"] = track }
        lock.lock()
        queue.append(line)
        if queue.count > Self.cap { queue.removeFirst(queue.count - Self.cap) }
        let start = !scheduled && !sending
        if start { scheduled = true }
        lock.unlock()
        if start { worker.asyncAfter(deadline: .now() + 1) { self.send() } }
    }

    private func send() {
        lock.lock()
        scheduled = false
        guard !sending, !queue.isEmpty else { lock.unlock(); return }
        let device = self.device()
        guard !device.isEmpty else {
            // No device id yet (the app is still starting): later.
            scheduled = true
            lock.unlock()
            worker.asyncAfter(deadline: .now() + 2) { self.send() }
            return
        }
        sending = true
        let take = Array(queue.prefix(Self.batch))
        lock.unlock()

        var req = URLRequest(url: URL(string: MaroClient.base + "/logs")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let s = session(), !s.isEmpty { req.setValue("Bearer " + s, forHTTPHeaderField: "Authorization") }
        let body: [String: Any] = ["device": device, "platform": "ios", "app": app, "lines": take]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        http.dataTask(with: req) { _, resp, error in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let ok = error == nil && (200..<300).contains(code)
            self.lock.lock()
            self.sending = false
            if ok {
                // The lines sent are the first ones still there, unless the cap dropped some meanwhile.
                let n = min(take.count, self.queue.count)
                self.queue.removeFirst(n)
                self.failures = 0
            } else if (400..<500).contains(code) && code != 429 && code != 408 {
                self.queue.removeFirst(min(take.count, self.queue.count))   // refused for good: never loop on it
            } else {
                self.failures += 1
            }
            let more = !self.queue.isEmpty
            let wait = ok ? 0.2 : min(60, pow(2, Double(min(self.failures, 6))))
            if more { self.scheduled = true }
            self.lock.unlock()
            if more { self.worker.asyncAfter(deadline: .now() + wait) { self.send() } }
        }.resume()
    }

    private func flushInBackground() {
        DispatchQueue.main.async {
            var id: UIBackgroundTaskIdentifier = .invalid
            id = UIApplication.shared.beginBackgroundTask(withName: "logs") {
                UIApplication.shared.endBackgroundTask(id)
                id = .invalid
            }
            self.worker.async { self.send() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
            }
        }
    }
}

/**
 * os.Logger with the same call shape (`log.info("x \(v, privacy: .public)")`)
 * whose lines also go to the server: the developer log is part of "all logs".
 */
struct RLogger {
    let category: String
    private let os: Logger

    init(subsystem: String = "dev.marobotic.maro", category: String) {
        self.category = category
        self.os = Logger(subsystem: subsystem, category: category)
    }

    func info(_ m: RLogMessage) { os.info("\(m.text, privacy: .public)"); RemoteLog.shared.add(level: "debug", area: category, msg: m.text) }
    func debug(_ m: RLogMessage) { os.debug("\(m.text, privacy: .public)"); RemoteLog.shared.add(level: "debug", area: category, msg: m.text) }
    func notice(_ m: RLogMessage) { os.notice("\(m.text, privacy: .public)"); RemoteLog.shared.add(level: "info", area: category, msg: m.text) }
    func warning(_ m: RLogMessage) { os.warning("\(m.text, privacy: .public)"); RemoteLog.shared.add(level: "warn", area: category, msg: m.text) }
    func error(_ m: RLogMessage) { os.error("\(m.text, privacy: .public)"); RemoteLog.shared.add(level: "error", area: category, msg: m.text) }
}

enum RLogPrivacy { case `public`, `private`, auto }
enum RLogFormat { case fixed(precision: Int) }

struct RLogMessage: ExpressibleByStringInterpolation, ExpressibleByStringLiteral {
    var text: String

    init(stringLiteral value: String) { text = value }
    init(stringInterpolation: Interpolation) { text = stringInterpolation.text }

    struct Interpolation: StringInterpolationProtocol {
        var text = ""
        init(literalCapacity: Int, interpolationCount: Int) { text.reserveCapacity(literalCapacity * 2) }
        mutating func appendLiteral(_ literal: String) { text += literal }
        mutating func appendInterpolation<T>(_ value: T) { text += String(describing: value) }
        mutating func appendInterpolation<T>(_ value: T, privacy: RLogPrivacy) { text += String(describing: value) }
        mutating func appendInterpolation(_ value: Double, format: RLogFormat) {
            switch format { case .fixed(let p): text += String(format: "%.\(p)f", value) }
        }
    }
}
