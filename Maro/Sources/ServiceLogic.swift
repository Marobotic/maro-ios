import Foundation

/**
 * What the services answer, read with no app around it (Foundation only, so
 * the test target builds it): the pages of a playlist Sync, and the YouTube
 * channels behind a Google sign-in.
 */

/** One channel (the account's own, or a brand account); `pageId` "" is its own. */
struct YtmChannel: Equatable {
    var pageId = ""
    var name = ""
    var handle = ""

    /** The account switcher's answer, which has a guard line before its JSON. */
    static func list(_ data: Data) -> [YtmChannel] {
        guard let open = data.firstIndex(of: UInt8(ascii: "{")),
              let root = try? JSONSerialization.jsonObject(with: Data(data[open...])) else { return [] }
        var out: [YtmChannel] = []
        func walk(_ node: Any) {
            if let object = node as? [String: Any] {
                for (key, value) in object {
                    if key == "accountItem", let item = value as? [String: Any] {
                        out.append(channel(item))
                    } else {
                        walk(value)
                    }
                }
            } else if let array = node as? [Any] {
                for value in array { walk(value) }
            }
        }
        walk(root)
        return out
    }

    private static func channel(_ item: [String: Any]) -> YtmChannel {
        func text(_ v: Any?) -> String {
            let object = v as? [String: Any]
            if let simple = object?["simpleText"] as? String { return simple }
            let runs = object?["runs"] as? [[String: Any]] ?? []
            return runs.compactMap { $0["text"] as? String }.joined()
        }
        let endpoint = item["serviceEndpoint"] as? [String: Any]
        let select = endpoint?["selectActiveIdentityEndpoint"] as? [String: Any]
        var pageId = ""
        for token in select?["supportedTokens"] as? [[String: Any]] ?? [] {
            let page = token["pageIdToken"] as? [String: Any]
            if let id = page?["pageId"] as? String, !id.isEmpty { pageId = id }
        }
        return YtmChannel(pageId: pageId, name: text(item["accountName"]), handle: text(item["channelHandle"]))
    }
}

enum ListPages {
    /** The token for the page after these YouTube Music rows; "" on the last page. */
    static func youtubeToken(_ rows: [[String: Any]]) -> String {
        let renderer = rows.last?["continuationItemRenderer"] as? [String: Any]
        let endpoint = renderer?["continuationEndpoint"] as? [String: Any]
        let command = endpoint?["continuationCommand"] as? [String: Any]
        return command?["token"] as? String ?? ""
    }

    /** The rows a YouTube Music continuation answered with. */
    static func youtubeRows(_ answer: [String: Any]) -> [[String: Any]] {
        let actions = answer["onResponseReceivedActions"] as? [[String: Any]]
        let append = actions?.first?["appendContinuationItemsAction"] as? [String: Any]
        return append?["continuationItems"] as? [[String: Any]] ?? []
    }

    /** SoundCloud's "next_href" as an API path and its query; nil after the last page. */
    static func soundcloudNext(_ href: String) -> (path: String, params: [String: String])? {
        guard let c = URLComponents(string: href), !c.path.isEmpty else { return nil }
        var params: [String: String] = [:]
        for item in c.queryItems ?? [] where item.name != "client_id" { params[item.name] = item.value ?? "" }
        return (c.path, params)
    }
}
