import Foundation

/// Drives the `TransferBoard` from the daemon: its own event subscription
/// (`SyncthingAPI.transferEventTypes`), the names the board's ids display
/// as, and the bounded block-count reads that turn a peer's report into a
/// fraction. The board holds the semantics; this class only feeds it.
///
/// ## Lifecycle
///
/// Runs iff WANTED (a transfer view is showing — its owner says so) AND
/// POSSIBLE (a live endpoint). The activity feed's shape without its
/// recording policy, because nothing here needs history: every report is a
/// full snapshot, so a board started cold is complete within one reporting
/// interval. Not wanted, it costs nothing; stopped for any reason, the board
/// is emptied at once (a stale board is a claim about now that is no longer
/// true).
///
/// The stream reseeds after a ring-overflow gap as well as after an error:
/// a lost ItemFinished heals at the next download report, but a lost final
/// peer report would strand an upload with nothing to clear it. A (re)seed
/// empties the board and re-reads the names and the reporting interval; the
/// next reports repopulate it.
///
/// Main-actor isolated. Every write is guarded by `loopEpoch`: a seed or a
/// block-count read that resolves after its loop stopped never touches the
/// board of the next.
@MainActor
final class TransferMonitor: ObservableObject {

    @Published private(set) var board = TransferBoard()
    /// Folder id → display name, and full device id → display name — kept
    /// apart from the board so a view resolves names as it renders and a
    /// rename shows at once.
    @Published private(set) var folderNames: [String: String] = [:]
    @Published private(set) var deviceNames: [String: String] = [:]

    /// Block-count reads started per wake. A burst of new uploads must not
    /// fan out into a burst of reads against the worker doing the sync; the
    /// rest start on later wakes (~5s apart while peers report).
    private static let blockCountReadBudget = 20

    /// Nonisolated so the owner (a nonisolated app delegate) can create it
    /// at construction time.
    nonisolated init() {}

    /// Injectable seam: tests run the stream's retry path without real time.
    var retrySleep: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }

    private var api: SyncthingAPI?
    private var wanted = false
    private var stream: EventStream<SyncthingAPI.TransferEvent>?
    /// Bumped at every loop start and stop (see the class doc).
    private var loopEpoch = 0

    /// Whether the stream is running (wanted and connected) — lets a view
    /// tell "no daemon" from "nothing moving".
    @Published private(set) var isRunning = false

    // MARK: - Lifecycle inputs

    /// Session fan-out: safe to call on every publish (restarts the loop
    /// against the fresh endpoint if running).
    func connect(api: SyncthingAPI) {
        self.api = api
        syncLoop(restarting: true)
    }

    /// The daemon is gone, and every transfer with it.
    func disconnect() {
        api = nil
        syncLoop()
    }

    /// Whether a transfer view is showing.
    func setWanted(_ wanted: Bool) {
        self.wanted = wanted
        syncLoop()
    }

    private func syncLoop(restarting: Bool = false) {
        if wanted, api != nil {
            if stream == nil || restarting { startLoop() }
        } else {
            stopLoop()
        }
    }

    private func startLoop() {
        guard let api else { return }
        stopLoop()
        loopEpoch += 1
        let epoch = loopEpoch
        let stream = EventStream<SyncthingAPI.TransferEvent>(
            label: "transfers",
            fetch: { try await api.transferEvents(since: $0, timeout: $1, limit: $2) },
            seed: { [weak self] in
                guard let self, self.loopEpoch == epoch else { return }
                self.board.removeTransfers()
                try await self.refreshSettings(api: api, epoch: epoch)
            },
            handle: { [weak self] events in
                await self?.handle(events, api: api, epoch: epoch)
            })
        stream.reseedAfterGap = true
        stream.retrySleep = retrySleep
        self.stream = stream
        isRunning = true
        stream.start()
    }

    private func stopLoop() {
        guard let stream else { return }
        stream.stop()
        self.stream = nil
        isRunning = false
        loopEpoch += 1
        board = TransferBoard()
    }

    // MARK: - The stream

    /// The display names and the reporting interval — at every seed, and
    /// again when ConfigSaved says the configuration changed.
    private func refreshSettings(api: SyncthingAPI, epoch: Int) async throws {
        let folders = try await api.folders()
        let devices = try await api.devices()
        let interval = try await api.progressUpdateIntervalS()
        guard loopEpoch == epoch else { return }
        folderNames = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.displayName) })
        deviceNames = Dictionary(uniqueKeysWithValues: devices.map { ($0.deviceID, $0.displayName) })
        board.setDownloadReporting(.init(progressUpdateIntervalS: interval))
    }

    /// One wake: fold the batch into a copy of the board, publish it once,
    /// then start this wake's share of block-count reads.
    private func handle(_ events: [SyncthingAPI.TransferEvent], api: SyncthingAPI,
                        epoch: Int) async {
        guard loopEpoch == epoch else { return }
        var updated = board
        var configChanged = false
        for event in events {
            switch event.type {
            case "DownloadProgress":
                if let pulls = event.pulls { updated.applyDownloadReport(pulls, at: event.time) }
            case "ItemFinished":
                if let folder = event.folder, let path = event.path {
                    updated.finishDownload(FolderItem(folder: folder, path: path))
                }
            case "RemoteDownloadProgress":
                // A null state map means the daemon holds no progress state
                // for that device at all: nothing in flight.
                if let device = event.device, let folder = event.folder {
                    updated.applyPeerReport(device: device, folder: folder,
                                            blocksHeld: event.peerBlocks ?? [:], at: event.time)
                }
            case "DeviceDisconnected":
                if let device = event.device { updated.dropDevice(device) }
            case "FolderPaused":
                if let folder = event.folder { updated.dropFolder(folder) }
            case "ConfigSaved":
                configChanged = true
            default:
                break
            }
        }
        let requests = updated.takeBlockCountRequests(limit: Self.blockCountReadBudget)
        if updated != board { board = updated }
        readBlockCounts(requests, api: api, epoch: epoch)
        if configChanged {
            try? await refreshSettings(api: api, epoch: epoch)
        }
    }

    /// Fire-and-forget: the stream moves on while the reads resolve, and
    /// each answer lands on its own.
    private func readBlockCounts(_ requests: [TransferBoard.BlockCountRequest],
                                 api: SyncthingAPI, epoch: Int) {
        for request in requests {
            Task { @MainActor in
                let count = try? await api.fileStatus(folder: request.item.folder,
                                                      file: request.item.path).blockCount
                guard self.loopEpoch == epoch else { return }
                self.board.recordBlockCount(count, for: request)
            }
        }
    }
}
