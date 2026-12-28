import Foundation

/// One item's identity: its folder's id plus its folder-relative path — the
/// key every per-item structure uses (the activity log's per-item index and
/// the feed's per-batch sets, the transfer board's live downloads and
/// uploads). ONE definition, so two keyings of the same item can't drift.
struct FolderItem: Hashable {
    let folder: String
    let path: String
}
