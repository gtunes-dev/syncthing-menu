import Foundation
import Testing
@testable import SyncthingMenu

/// Decoding tests for the transfer stream's shapes: DownloadProgress, whose
/// `data` IS the folder → path → progress map; RemoteDownloadProgress's
/// block-count state map (and its null form); the bare `id` that
/// FolderPaused and DeviceDisconnected use; ItemFinished's `item`.
struct TransferEventDecodingTests {

    private func decode(_ json: [String: Any]) throws -> SyncthingAPI.TransferEvent {
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(SyncthingAPI.TransferEvent.self, from: data)
    }

    /// Upstream `PullerProgress` field names, as the daemon marshals them.
    @Test func downloadProgressDecodesEveryPull() throws {
        let event = try decode([
            "id": 3, "type": "DownloadProgress", "time": "2026-09-25T10:00:00.123456789Z",
            "data": ["f1": ["big.mov": [
                "total": 100, "reused": 2, "copiedFromOrigin": 60,
                "copiedFromOriginShifted": 0, "copiedFromElsewhere": 3,
                "pulled": 15, "pulling": 20,
                "bytesDone": 10_485_760, "bytesTotal": 13_107_200,
            ]]],
        ])
        let progress = try #require(event.pulls?["f1"]?["big.mov"])
        #expect(progress.total == 100 && progress.pulled == 15 && progress.pulling == 20)
        #expect(progress.localBlocks == 65)
        #expect(progress.doneBlocks == 80)
        #expect(progress.bytesPerBlock == 131_072)
        #expect(event.folder == nil && event.peerBlocks == nil)
        #expect(event.time == ISO8601DateFormatter.withFraction.date(from: "2026-09-25T10:00:00.123Z"))
    }

    /// An empty report (the final one after the last pull ends) is an empty
    /// map, not a missing one — it must replace the set with nothing.
    @Test func emptyDownloadProgressIsAnEmptyMap() throws {
        let event = try decode(["id": 4, "type": "DownloadProgress",
                                "time": "2026-09-25T10:00:05Z", "data": [String: Any]()])
        #expect(event.pulls?.isEmpty == true)
    }

    @Test func remoteDownloadProgressDecodesTheStateMap() throws {
        let event = try decode([
            "id": 5, "type": "RemoteDownloadProgress", "time": "2026-09-25T10:00:00Z",
            "data": ["device": "REMOTE7-FULL-ID", "folder": "f1", "state": ["big.mov": 12]],
        ])
        #expect(event.device == "REMOTE7-FULL-ID" && event.folder == "f1")
        #expect(event.peerBlocks == ["big.mov": 12])

        // A device with no progress state at all marshals a nil map: null.
        let null = try decode([
            "id": 6, "type": "RemoteDownloadProgress", "time": "2026-09-25T10:00:00Z",
            "data": ["device": "REMOTE7-FULL-ID", "folder": "f1", "state": NSNull()],
        ])
        #expect(null.peerBlocks == nil && null.folder == "f1")
    }

    /// FolderPaused names its folder `id` (+ label); DeviceDisconnected names
    /// its device `id`; ItemFinished names its path `item`.
    @Test func bareIDsAndItemDecodeByEventFamily() throws {
        let paused = try decode(["id": 7, "type": "FolderPaused", "time": "2026-09-25T10:00:00Z",
                                 "data": ["id": "f1", "label": "Folder One"]])
        #expect(paused.folder == "f1" && paused.device == nil)

        let gone = try decode(["id": 8, "type": "DeviceDisconnected", "time": "2026-09-25T10:00:00Z",
                               "data": ["id": "REMOTE7-FULL-ID", "error": "EOF"]])
        #expect(gone.device == "REMOTE7-FULL-ID" && gone.folder == nil)

        let finished = try decode([
            "id": 9, "type": "ItemFinished", "time": "2026-09-25T10:00:00Z",
            "data": ["folder": "f1", "item": "big.mov", "error": NSNull(),
                     "type": "file", "action": "update"],
        ])
        #expect(finished.folder == "f1" && finished.path == "big.mov")
    }
}

private extension ISO8601DateFormatter {
    static let withFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
