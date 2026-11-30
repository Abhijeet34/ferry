import FerryTorrent
import Foundation
import Synchronization
import Testing

@Suite("Extra tracker list")
struct TrackerListTests {
    @Test func onlyTrackersWithAHostAreKeptOnceEach() {
        let text = """
        udp://tracker.example.org:1337/announce

        https://tracker.example.net:443/announce
        # a comment
        ws://tracker.example.com/announce
        http:///announce
        udp://tracker.example.org:1337/announce
        UDP://TRACKER.EXAMPLE.ORG:1337/announce
          http://spaced.example.org/announce  
        """
        #expect(TrackerList.parse(text) == [
            "udp://tracker.example.org:1337/announce",
            "https://tracker.example.net:443/announce",
            "http://spaced.example.org/announce",
        ])
        let many = (0..<500).map { "udp://t\($0).example.org/announce" }.joined(separator: "\n")
        #expect(TrackerList.parse(many).count == TrackerList.cap)
    }

    @Test func theListIsFetchedAtMostOnceADayAndABadAnswerKeepsTheOldOne() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "ferry-tl-\(UUID().uuidString)/trackers.txt")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }  // best effort: a temporary fixture
        let source = URL(string: "https://list.example.org/best.txt")!
        let fetches = Mutex(0)
        let answer = Mutex("udp://one.example.org/announce\n")
        let fetch: (URL) async throws -> Data = { _ in
            fetches.withLock { $0 += 1 }
            return Data(answer.withLock { $0 }.utf8)
        }
        let now = Date()
        #expect(try await TrackerList.refresh(from: source, into: file, now: now, fetch: fetch) == ["udp://one.example.org/announce"])
        answer.withLock { $0 = "udp://two.example.org/announce\n" }
        #expect(try await TrackerList.refresh(from: source, into: file, now: now.addingTimeInterval(3600), fetch: fetch)
            == ["udp://one.example.org/announce"], "fetched again within a day")
        #expect(fetches.withLock { $0 } == 1)
        let tomorrow = now.addingTimeInterval(TrackerList.maxAge + 3600)
        #expect(try await TrackerList.refresh(from: source, into: file, now: tomorrow, fetch: fetch) == ["udp://two.example.org/announce"])
        answer.withLock { $0 = "<html>not a list</html>" }
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        #expect(try await TrackerList.refresh(from: source, into: file, now: tomorrow, fetch: fetch) == ["udp://two.example.org/announce"],
                "a garbled answer replaced the list")
    }
}
