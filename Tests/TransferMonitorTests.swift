import Foundation
import Testing
@testable import SyncthingMenu

/// The transfer monitor against the fake daemon: it runs only while wanted
/// and connected (and empties the board when it stops), feeds the board
/// from its own subscription, reads each upload's block count once, and
/// keeps names and the reporting interval current. The board's own rules
/// are pinned by `TransferBoardTests`.
@MainActor
struct TransferMonitorTests {

    private func api(for server: FakeSyncthingServer) -> SyncthingAPI {
        SyncthingAPI(baseURL: URL(string: server.baseURL)!, apiKey: "test-key")
    }

    /// One folder, ourselves, and one named, connected remote.
    private func standardServer() throws -> FakeSyncthingServer {
        let server = FakeSyncthingServer()
        try server.start()
        server.myID = "SELF"
        server.devices = [.init(deviceID: "SELF", paused: false),
                          .init(deviceID: "REMOTE7-FULL-ID", paused: false, name: "Laptop",
                                connected: true)]
        server.folders = [.init(id: "f1", label: "Folder One")]
        return server
    }

    private func makeMonitor() -> TransferMonitor {
        let monitor = TransferMonitor()
        monitor.retrySleep = fastSleep
        return monitor
    }

    /// Real long-polls on the TRANSFER subscription (its filter names
    /// DownloadProgress; the cursor request uses timeout=1).
    private func pollCount(_ server: FakeSyncthingServer) -> Int {
        server.requestedPaths.filter {
            $0.hasPrefix("/rest/events?") && $0.contains("DownloadProgress")
                && $0.contains("timeout=50")
        }.count
    }

    /// Wait until the loop is live — pushes before that land behind the
    /// cursor and vanish.
    private func waitUntilPolling(_ server: FakeSyncthingServer) async throws {
        try await expectEventually { pollCount(server) > 0 }
    }

    private func pullJSON(total: Int = 100, pulled: Int = 0) -> [String: Any] {
        ["total": total, "reused": 0, "copiedFromOrigin": 0, "copiedFromElsewhere": 0,
         "pulled": pulled, "pulling": total - pulled,
         "bytesDone": pulled * 131_072, "bytesTotal": total * 131_072]
    }

    private func fileReads(_ server: FakeSyncthingServer) -> Int {
        server.requestedPaths.filter { $0.hasPrefix("/rest/db/file?") }.count
    }

    // MARK: Lifecycle

    /// The frugality contract: connected but not wanted issues NO requests;
    /// wanted polls; unwanted stops the traffic and empties the board.
    @Test func pollsOnlyWhileWanted() async throws {
        let server = try standardServer()
        defer { server.stop() }
        let monitor = makeMonitor()
        defer { monitor.disconnect() }
        monitor.connect(api: api(for: server))

        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(server.requestedPaths.isEmpty)
        #expect(!monitor.isRunning)

        monitor.setWanted(true)
        try await waitUntilPolling(server)
        server.pushEvent(type: "DownloadProgress", data: ["f1": ["big.mov": pullJSON()]])
        try await expectEventually { !monitor.board.isEmpty }

        monitor.setWanted(false)
        #expect(monitor.board.isEmpty)
        #expect(!monitor.isRunning)
        try await Task.sleep(nanoseconds: 400_000_000)   // drain the in-flight poll
        let quiesced = server.requestedPaths.count
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(server.requestedPaths.count == quiesced)
    }

    /// Wanted before a daemon exists: the loop starts on connect, and a
    /// disconnect empties the board.
    @Test func wantedBeforeConnectStartsOnConnectAndDisconnectEmpties() async throws {
        let server = try standardServer()
        defer { server.stop() }
        let monitor = makeMonitor()
        monitor.setWanted(true)
        #expect(!monitor.isRunning)

        monitor.connect(api: api(for: server))
        try await waitUntilPolling(server)
        server.pushEvent(type: "DownloadProgress", data: ["f1": ["big.mov": pullJSON()]])
        try await expectEventually { !monitor.board.isEmpty }

        monitor.disconnect()
        #expect(monitor.board.isEmpty)
        #expect(!monitor.isRunning)
    }

    // MARK: The stream

    /// A download report lands on the board with the folder named and the
    /// reporting interval read; ItemFinished takes it off.
    @Test func downloadsFollowReportsAndFinish() async throws {
        let server = try standardServer()
        defer { server.stop() }
        let monitor = makeMonitor()
        defer { monitor.disconnect() }
        monitor.connect(api: api(for: server))
        monitor.setWanted(true)
        try await waitUntilPolling(server)

        server.pushEvent(type: "DownloadProgress",
                         data: ["f1": ["big.mov": pullJSON(pulled: 25)]])
        try await expectEventually { monitor.board.downloads.count == 1 }
        #expect(monitor.board.downloads[0].item == FolderItem(folder: "f1", path: "big.mov"))
        #expect(monitor.board.downloads[0].fraction == 0.25)
        #expect(monitor.folderNames["f1"] == "Folder One")
        #expect(monitor.board.downloadReporting == .every(5))

        server.pushEvent(type: "ItemFinished",
                         data: ["folder": "f1", "item": "big.mov", "type": "file",
                                "action": "update"])
        try await expectEventually { monitor.board.isEmpty }
    }

    /// A peer's report becomes an upload, named; one block-count read gives
    /// it a fraction, and later reports reuse the count.
    @Test func uploadsGainTheirFractionFromOneRead() async throws {
        let server = try standardServer()
        defer { server.stop() }
        server.setFileBlockCount(folder: "f1", path: "big.mov", blocks: 40)
        let monitor = makeMonitor()
        defer { monitor.disconnect() }
        monitor.connect(api: api(for: server))
        monitor.setWanted(true)
        try await waitUntilPolling(server)

        server.pushEvent(type: "RemoteDownloadProgress",
                         data: ["device": "REMOTE7-FULL-ID", "folder": "f1",
                                "state": ["big.mov": 10]])
        try await expectEventually { monitor.board.uploads.first?.fraction == 0.25 }
        #expect(monitor.deviceNames["REMOTE7-FULL-ID"] == "Laptop")

        server.pushEvent(type: "RemoteDownloadProgress",
                         data: ["device": "REMOTE7-FULL-ID", "folder": "f1",
                                "state": ["big.mov": 20]])
        try await expectEventually { monitor.board.uploads.first?.fraction == 0.5 }
        #expect(fileReads(server) == 1)
    }

    /// No closing report comes when the peer disconnects or when we pause
    /// the folder — those events end the uploads.
    @Test func disconnectAndFolderPauseEndUploads() async throws {
        let server = try standardServer()
        defer { server.stop() }
        let monitor = makeMonitor()
        defer { monitor.disconnect() }
        monitor.connect(api: api(for: server))
        monitor.setWanted(true)
        try await waitUntilPolling(server)

        let report: [String: Any] = ["device": "REMOTE7-FULL-ID", "folder": "f1",
                                     "state": ["big.mov": 10]]
        server.pushEvent(type: "RemoteDownloadProgress", data: report)
        try await expectEventually { monitor.board.uploads.count == 1 }
        server.pushEvent(type: "DeviceDisconnected", data: ["id": "REMOTE7-FULL-ID"])
        try await expectEventually { monitor.board.isEmpty }

        server.pushEvent(type: "RemoteDownloadProgress", data: report)
        try await expectEventually { monitor.board.uploads.count == 1 }
        server.pushEvent(type: "FolderPaused", data: ["id": "f1", "label": "Folder One"])
        try await expectEventually { monitor.board.isEmpty }
    }

    /// Reporting disabled in the daemon is known as such — "downloads are
    /// not reported", not "nothing is downloading".
    @Test func disabledReportingIsKnown() async throws {
        let server = try standardServer()
        defer { server.stop() }
        server.progressUpdateIntervalS = -1
        let monitor = makeMonitor()
        defer { monitor.disconnect() }
        monitor.connect(api: api(for: server))
        monitor.setWanted(true)
        try await expectEventually { monitor.board.downloadReporting == .off }
    }

    /// ConfigSaved re-reads the names and the interval.
    @Test func configSavedRefreshesNamesAndInterval() async throws {
        let server = try standardServer()
        defer { server.stop() }
        let monitor = makeMonitor()
        defer { monitor.disconnect() }
        monitor.connect(api: api(for: server))
        monitor.setWanted(true)
        try await waitUntilPolling(server)
        #expect(monitor.folderNames["f1"] == "Folder One")

        server.folders = [.init(id: "f1", label: "Renamed")]
        server.progressUpdateIntervalS = 2
        server.pushEvent(type: "ConfigSaved")
        try await expectEventually { monitor.folderNames["f1"] == "Renamed" }
        #expect(monitor.board.downloadReporting == .every(2))
    }

    /// A ring-overflow gap reseeds: a stranded upload (its closing report
    /// lost in the gap) is cleared.
    @Test func gapInTheStreamClearsTheBoard() async throws {
        let server = try standardServer()
        defer { server.stop() }
        let monitor = makeMonitor()
        defer { monitor.disconnect() }
        monitor.connect(api: api(for: server))
        monitor.setWanted(true)
        try await waitUntilPolling(server)

        server.pushEvent(type: "RemoteDownloadProgress",
                         data: ["device": "REMOTE7-FULL-ID", "folder": "f1",
                                "state": ["big.mov": 10]])
        try await expectEventually { monitor.board.uploads.count == 1 }

        server.dropEvents(5)
        server.pushEvent(type: "ConfigSaved")
        try await expectEventually { monitor.board.isEmpty }
    }
}
