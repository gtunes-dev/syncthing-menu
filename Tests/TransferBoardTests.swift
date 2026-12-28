import Foundation
import Testing
@testable import SyncthingMenu

/// The transfer board's rules, pure — no daemon, no clock: reports replace
/// their sets, the rate is network-only and withheld when it isn't a
/// current measurement, block counts are read once per item and never
/// guessed, and the events that end uploads without a closing report.
struct TransferBoardTests {

    private let start = Date(timeIntervalSinceReferenceDate: 0)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private static let blockSize: Int64 = 131_072

    /// A pull of `total` 128 KiB blocks, with the given blocks done by each
    /// route.
    private func pull(total: Int = 100, pulled: Int = 0, copied: Int = 0,
                      reused: Int = 0) -> SyncthingAPI.PullerProgress {
        let done = reused + copied + pulled
        return .init(total: total, reused: reused, copiedFromOrigin: copied,
                     copiedFromElsewhere: 0, pulled: pulled, pulling: total - done,
                     bytesDone: Int64(done) * Self.blockSize,
                     bytesTotal: Int64(total) * Self.blockSize)
    }

    private func item(_ path: String, in folder: String = "f1") -> FolderItem {
        FolderItem(folder: folder, path: path)
    }

    // MARK: Downloads

    /// Each report lists every active pull, so it REPLACES the set: absent
    /// means ended, a survivor keeps its first-seen time, and the list is in
    /// order of appearance.
    @Test func downloadReportReplacesTheSet() {
        var board = TransferBoard()
        board.applyDownloadReport(["f1": ["a": pull(), "b": pull()]], at: at(0))
        board.applyDownloadReport(["f1": ["b": pull(pulled: 40)], "f2": ["c": pull()]], at: at(5))

        #expect(board.downloads.map(\.item) == [item("b"), item("c", in: "f2")])
        #expect(board.downloads[0].firstSeen == at(0))
        #expect(board.downloads[0].progress.pulled == 40)
        #expect(board.downloads[0].fraction == 0.4)
        #expect(board.downloads[1].firstSeen == at(5))
    }

    /// ItemFinished takes a download off at once, not at the next report.
    @Test func finishedDownloadLeavesAtOnce() {
        var board = TransferBoard()
        board.applyDownloadReport(["f1": ["a": pull(), "b": pull()]], at: at(0))
        board.finishDownload(item("a"))
        #expect(board.downloads.map(\.item) == [item("b")])
    }

    /// The rate counts PULLED blocks only: 10 blocks pulled while 70 more
    /// were copied locally is 10 blocks' worth of network, not 80.
    @Test func networkRateCountsPulledBlocksOnly() {
        var board = TransferBoard()
        board.setDownloadReporting(.every(5))
        board.applyDownloadReport(["f1": ["a": pull(copied: 10)]], at: at(0))
        #expect(board.networkRate(of: board.downloads[0], asOf: at(0)) == nil)   // one report

        board.applyDownloadReport(["f1": ["a": pull(pulled: 10, copied: 80)]], at: at(5))
        let rate = board.networkRate(of: board.downloads[0], asOf: at(5))
        #expect(rate == Double(10 * Self.blockSize) / 5)
    }

    /// No rate once the latest report is older than two intervals (plus a
    /// second's slack), none while reporting is unknown or off, and none
    /// across a restarted pull.
    @Test func rateIsWithheldWhenItIsNotACurrentMeasurement() {
        var board = TransferBoard()
        board.setDownloadReporting(.every(5))
        board.applyDownloadReport(["f1": ["a": pull(pulled: 0)]], at: at(0))
        board.applyDownloadReport(["f1": ["a": pull(pulled: 20)]], at: at(5))
        let download = board.downloads[0]
        #expect(board.networkRate(of: download, asOf: at(16)) != nil)    // 11s old
        #expect(board.networkRate(of: download, asOf: at(16.5)) == nil)  // stale

        board.setDownloadReporting(.off)
        #expect(board.networkRate(of: download, asOf: at(5)) == nil)
        board.setDownloadReporting(.unknown)
        #expect(board.networkRate(of: download, asOf: at(5)) == nil)

        board.setDownloadReporting(.every(5))
        board.applyDownloadReport(["f1": ["a": pull(pulled: 3)]], at: at(10))   // restarted
        #expect(board.networkRate(of: board.downloads[0], asOf: at(10)) == nil)
    }

    /// A report of the same pull with nothing new pulled is a measured zero.
    @Test func reportedStallIsAMeasuredZero() {
        var board = TransferBoard()
        board.setDownloadReporting(.every(5))
        board.applyDownloadReport(["f1": ["a": pull(pulled: 20)]], at: at(0))
        board.applyDownloadReport(["f1": ["a": pull(pulled: 20)]], at: at(5))
        #expect(board.networkRate(of: board.downloads[0], asOf: at(5)) == 0)
    }

    @Test func reportingFollowsTheDaemonInterval() {
        #expect(TransferBoard.DownloadReporting(progressUpdateIntervalS: 5) == .every(5))
        #expect(TransferBoard.DownloadReporting(progressUpdateIntervalS: 0) == .off)
        #expect(TransferBoard.DownloadReporting(progressUpdateIntervalS: -1) == .off)
    }

    // MARK: Uploads

    /// A peer report replaces only its own (device, folder) set.
    @Test func peerReportReplacesOnlyItsOwnSet() {
        var board = TransferBoard()
        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 3], at: at(0))
        board.applyPeerReport(device: "B", folder: "f1", blocksHeld: ["x": 5], at: at(1))
        board.applyPeerReport(device: "A", folder: "f2", blocksHeld: ["y": 1], at: at(2))

        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: [:], at: at(5))
        #expect(board.uploads.map(\.id) == [.init(device: "B", item: item("x")),
                                            .init(device: "A", item: item("y", in: "f2"))])
        #expect(board.uploads[0].blocksHeld == 5)
    }

    /// One read per item, shared by every peer pulling it; a request in
    /// flight isn't handed out again; the answer gives each peer its own
    /// fraction.
    @Test func blockCountIsReadOncePerItemAndShared() {
        var board = TransferBoard()
        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 5], at: at(0))
        board.applyPeerReport(device: "B", folder: "f1", blocksHeld: ["x": 10], at: at(0))
        #expect(board.uploads.allSatisfy { $0.fraction == nil })   // indeterminate, not guessed

        let requests = board.takeBlockCountRequests(limit: 20)
        #expect(requests.map(\.item) == [item("x")])
        #expect(board.takeBlockCountRequests(limit: 20).isEmpty)

        board.recordBlockCount(20, for: requests[0])
        #expect(board.uploads.map(\.fraction) == [0.25, 0.5])
        #expect(board.uploads.allSatisfy { $0.totalBlocks == 20 })
    }

    @Test func blockCountRequestsRespectTheLimit() {
        var board = TransferBoard()
        board.applyPeerReport(device: "A", folder: "f1",
                              blocksHeld: ["a": 1, "b": 1, "c": 1], at: at(0))
        #expect(board.takeBlockCountRequests(limit: 2).count == 2)
        #expect(board.takeBlockCountRequests(limit: 2).map(\.item) == [item("c")])
    }

    /// A failed read (or one without a count) frees the item to be read again.
    @Test func failedBlockCountReadIsRetried() {
        var board = TransferBoard()
        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 5], at: at(0))
        let first = board.takeBlockCountRequests(limit: 20)
        board.recordBlockCount(nil, for: first[0])
        #expect(board.takeBlockCountRequests(limit: 20) == first)
    }

    /// A peer's count DROPPING means it restarted the file: the known total
    /// is withdrawn and re-read, and an answer to a request taken before the
    /// drop is ignored.
    @Test func droppingCountWithdrawsTheTotal() {
        var board = TransferBoard()
        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 5], at: at(0))
        let original = board.takeBlockCountRequests(limit: 20)[0]
        board.recordBlockCount(20, for: original)

        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 12], at: at(5))
        #expect(board.uploads[0].fraction == 0.6)
        let beforeDrop = board.uploads[0]

        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 2], at: at(10))
        #expect(board.uploads[0].fraction == nil)
        #expect(board.uploads[0].firstSeen == beforeDrop.firstSeen)   // same upload

        let reread = board.takeBlockCountRequests(limit: 20)
        #expect(reread.count == 1 && reread[0].generation != original.generation)
        board.recordBlockCount(20, for: original)                     // stale answer
        #expect(board.uploads[0].fraction == nil)
        board.recordBlockCount(40, for: reread[0])
        #expect(board.uploads[0].fraction == 0.05)
    }

    /// A count read in flight when the item's last upload ended is ignored,
    /// and a later appearance reads afresh.
    @Test func blockCountIsForgottenWithTheLastUpload() {
        var board = TransferBoard()
        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 5], at: at(0))
        let request = board.takeBlockCountRequests(limit: 20)[0]
        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: [:], at: at(5))
        board.recordBlockCount(20, for: request)
        #expect(board.isEmpty)

        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 1], at: at(10))
        #expect(board.uploads[0].fraction == nil)
        #expect(board.takeBlockCountRequests(limit: 20).count == 1)
    }

    /// Held beyond the total (a total from before a change the peer's
    /// counts already reflect) reads as complete, never over 100%.
    @Test func fractionIsCappedAtOne() {
        var board = TransferBoard()
        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 25], at: at(0))
        board.recordBlockCount(20, for: board.takeBlockCountRequests(limit: 20)[0])
        #expect(board.uploads[0].fraction == 1)
    }

    /// A disconnect ends that device's uploads; a folder pause ends that
    /// folder's uploads from every device — and leaves downloads to our own
    /// emitter's reports.
    @Test func disconnectAndFolderPauseEndUploads() {
        var board = TransferBoard()
        board.applyDownloadReport(["f1": ["d": pull()]], at: at(0))
        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 1], at: at(0))
        board.applyPeerReport(device: "A", folder: "f2", blocksHeld: ["y": 1], at: at(0))
        board.applyPeerReport(device: "B", folder: "f2", blocksHeld: ["y": 1], at: at(0))

        board.dropDevice("B")
        #expect(board.uploads.map(\.device) == ["A", "A"])
        board.dropFolder("f1")
        #expect(board.uploads.map(\.item) == [item("y", in: "f2")])
        #expect(board.downloads.map(\.item) == [item("d")])
    }

    /// A reseed empties every transfer but keeps the reporting setting.
    @Test func removingTransfersKeepsTheReportingSetting() {
        var board = TransferBoard()
        board.setDownloadReporting(.every(5))
        board.applyDownloadReport(["f1": ["d": pull()]], at: at(0))
        board.applyPeerReport(device: "A", folder: "f1", blocksHeld: ["x": 1], at: at(0))
        board.removeTransfers()
        #expect(board.isEmpty)
        #expect(board.takeBlockCountRequests(limit: 20).isEmpty)
        #expect(board.downloadReporting == .every(5))
    }
}
