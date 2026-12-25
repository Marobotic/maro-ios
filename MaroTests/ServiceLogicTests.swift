import XCTest

/** The paging of a playlist Sync, and the YouTube channel list. */
final class ServiceLogicTests: XCTestCase {
    func testYouTubeChannels() {
        let answer = """
        )]}'
        {"data":{"actions":[{"contents":[
          {"accountItem":{"accountName":{"simpleText":"Me"},"channelHandle":{"runs":[{"text":"@me"}]}}},
          {"accountItem":{"accountName":{"simpleText":"Band"},"serviceEndpoint":{"selectActiveIdentityEndpoint":
            {"supportedTokens":[{"accountStateToken":{}},{"pageIdToken":{"pageId":"123"}}]}}}}
        ]}]}}
        """
        XCTAssertEqual(YtmChannel.list(Data(answer.utf8)), [
            YtmChannel(pageId: "", name: "Me", handle: "@me"),
            YtmChannel(pageId: "123", name: "Band", handle: ""),
        ])
        XCTAssertTrue(YtmChannel.list(Data("Sign in".utf8)).isEmpty)
    }

    func testYouTubePages() {
        let song: [String: Any] = ["musicResponsiveListItemRenderer": [String: Any]()]
        let command: [String: Any] = ["token": "abc"]
        let endpoint: [String: Any] = ["continuationCommand": command]
        let renderer: [String: Any] = ["continuationEndpoint": endpoint]
        let more: [String: Any] = ["continuationItemRenderer": renderer]
        XCTAssertEqual(ListPages.youtubeToken([song, more]), "abc")
        XCTAssertEqual(ListPages.youtubeToken([song]), "", "the last page has no token")
        XCTAssertEqual(ListPages.youtubeToken([]), "")
        let append: [String: Any] = ["continuationItems": [song, more]]
        let action: [String: Any] = ["appendContinuationItemsAction": append]
        let answer: [String: Any] = ["onResponseReceivedActions": [action]]
        XCTAssertEqual(ListPages.youtubeRows(answer).count, 2)
        XCTAssertTrue(ListPages.youtubeRows([:]).isEmpty)
    }

    func testSoundCloudNextPage() {
        let next = ListPages.soundcloudNext("https://api-v2.soundcloud.com/users/7/track_likes?offset=123&limit=200&client_id=x")
        XCTAssertEqual(next?.path, "/users/7/track_likes")
        XCTAssertEqual(next?.params, ["offset": "123", "limit": "200"])
        XCTAssertNil(ListPages.soundcloudNext(""))
    }
}
