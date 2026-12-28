import SwiftUI

/// The Transfers panel's content: live downloads and uploads from the
/// `TransferMonitor`'s board. ROUGH PROTOTYPE (2026-09-25) — plain rows to
/// see real data; wording, layout, and glyphs are all provisional.
///
/// What each row may claim follows the board's rules (`TransferBoard`):
/// a download's rate is network-only and absent when not a current
/// measurement; an upload's percentage is the PEER's progress ("Laptop has
/// 45%") and indeterminate until its block count is read. The empty state
/// names the upstream boundaries, so a quiet panel during a burst of small
/// files isn't read as "nothing is syncing".
struct TransfersView: View {
    @ObservedObject var monitor: TransferMonitor

    var body: some View {
        // One 1s clock for the whole panel, only while it is open: a rate
        // expires even when no report arrives, so the view must re-ask.
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let board = monitor.board
            Group {
                if board.isEmpty {
                    emptyState(board)
                } else {
                    List {
                        if !board.downloads.isEmpty {
                            Section("Downloading") {
                                ForEach(board.downloads) { download in
                                    DownloadRow(download: download,
                                                rate: board.networkRate(of: download,
                                                                        asOf: context.date),
                                                folderName: folderName(download.item.folder))
                                }
                            }
                        }
                        if !board.uploads.isEmpty {
                            Section("Uploading") {
                                ForEach(board.uploads) { upload in
                                    UploadRow(upload: upload,
                                              folderName: folderName(upload.item.folder),
                                              deviceName: deviceName(upload.device))
                                }
                            }
                        }
                    }
                }
            }
        }
        .frame(minWidth: 300, minHeight: 160)
    }

    @ViewBuilder
    private func emptyState(_ board: TransferBoard) -> some View {
        VStack(spacing: 6) {
            if !monitor.isRunning {
                Text("Waiting for Syncthing…")
                    .foregroundStyle(.secondary)
            } else {
                Text("Nothing transferring")
                    .foregroundStyle(.secondary)
                Group {
                    if board.downloadReporting == .off {
                        Text("Syncthing's download progress reporting is turned off, so downloads can't appear here.")
                    } else {
                        Text("Only transfers lasting more than a few seconds appear here, and uploads only for files over about 1.25 MB.")
                    }
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func folderName(_ id: String) -> String {
        monitor.folderNames[id] ?? id
    }

    private func deviceName(_ id: String) -> String {
        monitor.deviceNames[id] ?? SyncthingAPI.Device.shortID(id)
    }
}

// MARK: - Rows

private struct DownloadRow: View {
    let download: TransferBoard.Download
    let rate: Double?
    let folderName: String

    var body: some View {
        let progress = download.progress
        let local = Int64(Double(progress.localBlocks) * progress.bytesPerBlock)
        TransferRowLayout(
            path: download.item.path,
            trailing: percent(download.fraction),
            fraction: download.fraction,
            details: [location(folderName, download.item.path),
                      "\(bytes(progress.bytesDone)) of \(bytes(progress.bytesTotal))",
                      rate.map { "\(bytes(Int64($0)))/s" },
                      local > 0 ? "\(bytes(local)) from this Mac" : nil])
    }
}

private struct UploadRow: View {
    let upload: TransferBoard.Upload
    let folderName: String
    let deviceName: String

    var body: some View {
        TransferRowLayout(
            path: upload.item.path,
            trailing: upload.fraction.map(percent) ?? "—",
            fraction: upload.fraction,
            details: [location(folderName, upload.item.path),
                      upload.fraction.map { "\(deviceName) has \(percent($0))" }
                          ?? "\(deviceName) is downloading"])
    }
}

/// Name and percentage, a bar (indeterminate without a fraction), and one
/// caption line of whichever details are known.
private struct TransferRowLayout: View {
    let path: String
    let trailing: String
    let fraction: Double?
    let details: [String?]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text((path as NSString).lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(trailing)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
            Text(details.compactMap { $0 }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Formatting

/// The folder, plus the item's parent directory when it isn't at the root.
private func location(_ folderName: String, _ path: String) -> String {
    let parent = (path as NSString).deletingLastPathComponent
    return parent.isEmpty ? folderName : "\(folderName) › \(parent)"
}

private func bytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
}

private func percent(_ fraction: Double) -> String {
    "\(Int((fraction * 100).rounded(.down)))%"
}
