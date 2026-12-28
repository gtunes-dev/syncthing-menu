import Foundation

/// The live transfer picture: which files are moving right now, in either
/// direction, and how far along each is. A pure value — no I/O, no clock —
/// fed by `TransferMonitor` from the transfer stream, so every rule below is
/// unit-tested without a daemon.
///
/// ## State, not history
///
/// Unlike the activity log (a record of conclusions), the board holds only
/// what is true NOW. It is rebuilt from the daemon's own snapshots, keeps no
/// record of how a transfer ended (that is the log's job), and is emptied
/// when its source goes quiet — a stream (re)seed, a stop, a disconnect.
/// Nothing on it is inferred: an entry exists because the daemon's latest
/// report lists it.
///
/// ## Downloads (this device pulling)
///
/// DownloadProgress lists EVERY file being pulled, every time it is emitted
/// — each `progressUpdateIntervalS` (default 5s) in which anything changed,
/// plus one final report after the last pull ends (upstream
/// `progressemitter.go`, read 2026-09-25). So each report REPLACES the
/// download set: absent means ended. ItemFinished removes an entry at once
/// (the daemon deregisters a pull before emitting it, so no later report
/// can resurrect it). A pull that starts and ends between two reports never
/// appears — upstream's boundary, and why the board shows exactly the
/// transfers long enough to watch.
///
/// The rate is NETWORK throughput: pulled blocks only, between consecutive
/// reports, on the daemon's clock. The daemon's `bytesDone` also counts
/// blocks reused or copied locally — for a large file with a small edit,
/// nearly all of it — so a rate taken from it reports disk copying as
/// download speed. The rate is withheld (nil) until a second report, after
/// the pull restarts, and once the latest report is older than two
/// intervals: silence means nothing changed anywhere, but silence is not a
/// measurement.
///
/// ## Uploads (peers pulling from us)
///
/// There is no per-file upload event. RemoteDownloadProgress relays a peer's
/// report of ITS pull: for one (device, folder), the full map of path →
/// blocks the peer holds in its temp file, so each report replaces that
/// pair's set. Upstream boundary: a peer reports only files of MORE than
/// `tempIndexMinBlocks` blocks (its setting, default 10 — about 1.25 MiB at
/// the minimum 128 KiB block size); smaller files never appear. The count
/// is the PEER's progress, not our bytes sent — it includes blocks the peer
/// copied locally or pulled from other devices — so a presentation says
/// "Laptop has 45%", never "sent 45%".
///
/// The fraction's denominator is the global version's block count, read
/// once per item (`/rest/db/file`, via `takeBlockCountRequests`) and shared
/// by every peer pulling that item; until it is known the fraction is nil
/// (indeterminate), never guessed. A peer's count DROPPING means it
/// restarted the file — a new version, or a discarded temp file — so the
/// count is invalidated and re-read; each read carries the generation it
/// answers, so a read issued before the drop can't land after it. An
/// item's count is forgotten with its last upload.
///
/// Peers send no closing report when the connection ends or when WE pause
/// the folder (upstream drops that state silently — the commented-out
/// forget in `progressemitter.go`), so those events drop the entries here.
/// Downloads need no such help: our own emitter's final report covers
/// every way a pull ends.
struct TransferBoard: Equatable {

    /// Whether, and how often, the daemon reports downloads.
    enum DownloadReporting: Equatable {
        /// Not read yet.
        case unknown
        /// The emitter's interval, seconds.
        case every(TimeInterval)
        /// `progressUpdateIntervalS` ≤ 0: the emitter is disabled and no
        /// download will ever appear — distinct from "nothing downloading".
        case off

        init(progressUpdateIntervalS seconds: Int) {
            self = seconds > 0 ? .every(TimeInterval(seconds)) : .off
        }
    }

    struct Download: Identifiable, Equatable {
        var id: FolderItem { item }
        let item: FolderItem
        /// Event time of the first report that listed it.
        let firstSeen: Date
        fileprivate(set) var progress: SyncthingAPI.PullerProgress
        /// Event time of the latest report.
        fileprivate(set) var reportedAt: Date
        /// Network bytes per second between the latest two reports. Read it
        /// through `TransferBoard.networkRate(of:asOf:)`, which withholds a
        /// stale one.
        fileprivate(set) var measuredRate: Double?

        /// Done over total, in blocks (every route to done counts).
        var fraction: Double {
            progress.total > 0 ? min(1, Double(progress.doneBlocks) / Double(progress.total)) : 0
        }

        /// Fold in a newer report of the same pull.
        fileprivate mutating func record(_ newer: SyncthingAPI.PullerProgress, at time: Date) {
            let elapsed = time.timeIntervalSince(reportedAt)
            if newer.total != progress.total || newer.pulled < progress.pulled {
                measuredRate = nil   // the pull restarted: no continuous measurement
            } else if elapsed > 0 {
                measuredRate = Double(newer.pulled - progress.pulled) * newer.bytesPerBlock / elapsed
            }
            progress = newer
            reportedAt = time
        }
    }

    struct Upload: Identifiable, Equatable {
        struct ID: Hashable {
            /// The peer's full device id.
            let device: String
            let item: FolderItem
        }

        let id: ID
        /// Event time of the first report that listed it.
        let firstSeen: Date
        /// Blocks of the file the peer holds so far.
        let blocksHeld: Int
        /// The global version's block count; nil until read.
        let totalBlocks: Int?

        var device: String { id.device }
        var item: FolderItem { id.item }

        /// The peer's share of the file; nil while the total is unknown.
        var fraction: Double? {
            guard let totalBlocks, totalBlocks > 0 else { return nil }
            return min(1, Double(blocksHeld) / Double(totalBlocks))
        }
    }

    /// One block-count read to perform, stamped with the generation it
    /// answers (see the class doc).
    struct BlockCountRequest: Equatable {
        let item: FolderItem
        let generation: Int
    }

    private(set) var downloadReporting: DownloadReporting = .unknown

    private var downloadsByItem: [FolderItem: Download] = [:]

    private struct PeerFolder: Hashable {
        let device: String
        let folder: String
    }
    private struct PeerFile: Equatable {
        let firstSeen: Date
        var blocksHeld: Int
    }
    /// Uploads as the reports arrive: per (device, folder), path → file.
    private var uploadsByPeer: [PeerFolder: [String: PeerFile]] = [:]

    private struct BlockCount: Equatable {
        let generation: Int
        var value: Int?
        var requested = false
    }
    /// One entry per item with at least one upload.
    private var blockCounts: [FolderItem: BlockCount] = [:]
    /// Never reused within a board, so a stale answer can't match a newer
    /// entry for the same item.
    private var nextGeneration = 0

    // MARK: - Reading

    var isEmpty: Bool { downloadsByItem.isEmpty && uploadsByPeer.isEmpty }

    /// In the order they appeared (then by folder and path), so rows keep
    /// their places as reports arrive.
    var downloads: [Download] {
        downloadsByItem.values.sorted {
            ($0.firstSeen, $0.item.folder, $0.item.path) < ($1.firstSeen, $1.item.folder, $1.item.path)
        }
    }

    /// In the order they appeared (then by folder, path, and device).
    var uploads: [Upload] {
        uploadsByPeer.flatMap { peer, files in
            files.map { path, file in
                let item = FolderItem(folder: peer.folder, path: path)
                return Upload(id: .init(device: peer.device, item: item),
                              firstSeen: file.firstSeen, blocksHeld: file.blocksHeld,
                              totalBlocks: blockCounts[item]?.value)
            }
        }.sorted {
            ($0.firstSeen, $0.item.folder, $0.item.path, $0.device)
                < ($1.firstSeen, $1.item.folder, $1.item.path, $1.device)
        }
    }

    /// The download's network rate as of `now`, or nil when there is no
    /// current measurement (see the class doc).
    func networkRate(of download: Download, asOf now: Date) -> Double? {
        guard case let .every(interval) = downloadReporting,
              let rate = download.measuredRate,
              now.timeIntervalSince(download.reportedAt) <= 2 * interval + 1 else { return nil }
        return rate
    }

    // MARK: - Reports

    mutating func setDownloadReporting(_ reporting: DownloadReporting) {
        downloadReporting = reporting
    }

    /// A DownloadProgress report — every active pull — replaces the set.
    mutating func applyDownloadReport(_ pulls: [String: [String: SyncthingAPI.PullerProgress]],
                                      at time: Date) {
        var next: [FolderItem: Download] = [:]
        for (folder, files) in pulls {
            for (path, progress) in files {
                let item = FolderItem(folder: folder, path: path)
                if var download = downloadsByItem[item] {
                    download.record(progress, at: time)
                    next[item] = download
                } else {
                    next[item] = Download(item: item, firstSeen: time, progress: progress,
                                          reportedAt: time, measuredRate: nil)
                }
            }
        }
        downloadsByItem = next
    }

    /// ItemFinished: the pull ended (either way) — off the board now rather
    /// than at the next report.
    mutating func finishDownload(_ item: FolderItem) {
        downloadsByItem[item] = nil
    }

    /// A RemoteDownloadProgress report — the peer's full set for one folder —
    /// replaces that (device, folder)'s uploads.
    mutating func applyPeerReport(device: String, folder: String,
                                  blocksHeld: [String: Int], at time: Date) {
        let peer = PeerFolder(device: device, folder: folder)
        let previous = uploadsByPeer[peer] ?? [:]
        var next: [String: PeerFile] = [:]
        for (path, held) in blocksHeld {
            let item = FolderItem(folder: folder, path: path)
            if var file = previous[path] {
                if held < file.blocksHeld { resetBlockCount(item) }   // the peer restarted it
                file.blocksHeld = held
                next[path] = file
            } else {
                next[path] = PeerFile(firstSeen: time, blocksHeld: held)
            }
            if blockCounts[item] == nil { resetBlockCount(item) }
        }
        uploadsByPeer[peer] = next.isEmpty ? nil : next
        forgetUnreferencedBlockCounts()
    }

    /// The peer's connection ended: it will send no closing report.
    mutating func dropDevice(_ device: String) {
        uploadsByPeer = uploadsByPeer.filter { $0.key.device != device }
        forgetUnreferencedBlockCounts()
    }

    /// We paused the folder: peers drop its progress state without a
    /// closing report. Downloads are left to our own emitter's reports.
    mutating func dropFolder(_ folder: String) {
        uploadsByPeer = uploadsByPeer.filter { $0.key.folder != folder }
        forgetUnreferencedBlockCounts()
    }

    /// Empty the board (a stream reseed: nothing carries across the gap).
    /// The reporting setting stays — it is configuration, not a transfer.
    mutating func removeTransfers() {
        downloadsByItem = [:]
        uploadsByPeer = [:]
        blockCounts = [:]
    }

    // MARK: - Block counts

    /// Up to `limit` counts to read, marked in flight so no later call hands
    /// them out again until they are answered.
    mutating func takeBlockCountRequests(limit: Int) -> [BlockCountRequest] {
        let wanted = blockCounts
            .filter { $0.value.value == nil && !$0.value.requested }
            .sorted { ($0.key.folder, $0.key.path) < ($1.key.folder, $1.key.path) }
            .prefix(limit)
        return wanted.map { item, count in
            blockCounts[item]?.requested = true
            return BlockCountRequest(item: item, generation: count.generation)
        }
    }

    /// A read's answer; nil (the read failed, or carried no count) frees the
    /// request to be taken again. Ignored when the item's count was reset or
    /// forgotten since the request was taken.
    mutating func recordBlockCount(_ count: Int?, for request: BlockCountRequest) {
        guard var entry = blockCounts[request.item],
              entry.generation == request.generation else { return }
        entry.value = count
        entry.requested = false
        blockCounts[request.item] = entry
    }

    private mutating func resetBlockCount(_ item: FolderItem) {
        blockCounts[item] = BlockCount(generation: nextGeneration)
        nextGeneration += 1
    }

    private mutating func forgetUnreferencedBlockCounts() {
        let referenced = Set(uploadsByPeer.flatMap { peer, files in
            files.keys.map { FolderItem(folder: peer.folder, path: $0) }
        })
        blockCounts = blockCounts.filter { referenced.contains($0.key) }
    }
}
