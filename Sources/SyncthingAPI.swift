import Foundation

/// A thin async client for the managed Syncthing daemon's REST API. Every request
/// authenticates with the daemon's API key via the `X-API-Key` header.
///
/// Endpoints and response shapes here are verified against a live v2.1.1 daemon.
/// Equatable by endpoint identity (base URL + key) — the session layer uses this
/// to tell a real endpoint change from a republish of the same one.
struct SyncthingAPI: Equatable {
    let baseURL: URL    // e.g. http://127.0.0.1:60533
    let apiKey: String

    enum APIError: Error, Equatable {
        case badURL
        case http(Int)
    }

    // MARK: System

    /// The running build, from `GET /rest/system/version`: version tag ("v2.1.1")
    /// and architecture (Go's `runtime.GOARCH`, e.g. "arm64" — which slice of the
    /// universal binary is running, needed to pick the right release asset).
    struct SystemVersion: Decodable, Equatable {
        let version: String
        let arch: String
    }

    func systemVersionInfo() async throws -> SystemVersion {
        let data = try await send("/rest/system/version", method: "GET")
        return try JSONDecoder().decode(SystemVersion.self, from: data)
    }

    /// The running version tag alone, e.g. "v2.1.1".
    func systemVersion() async throws -> String {
        try await systemVersionInfo().version
    }

    /// The daemon options the client-side upgrade check mirrors: which releases
    /// feed the daemon would install from, and whether prereleases count. Reading
    /// them from the daemon keeps our check resolving releases from the same
    /// inputs the daemon's own upgrader would. (The daemon's
    /// `GET /rest/system/upgrade` is disabled by `STNOUPGRADE` — see
    /// `SyncthingReleases`.)
    struct UpgradeCheckOptions: Decodable, Equatable {
        let releasesURL: String
        let upgradeToPreReleases: Bool
    }

    func upgradeCheckOptions() async throws -> UpgradeCheckOptions {
        let data = try await send("/rest/config/options", method: "GET")
        return try JSONDecoder().decode(UpgradeCheckOptions.self, from: data)
    }

    /// `progressUpdateIntervalS` from `/rest/config/options`: how often the
    /// daemon emits DownloadProgress while it pulls (default 5). A value
    /// ≤ 0 DISABLES the emitter — no download progress is ever reported —
    /// so the transfer board must know it to tell "nothing downloading"
    /// from "downloads are not reported".
    func progressUpdateIntervalS() async throws -> Int {
        struct Response: Decodable { let progressUpdateIntervalS: Int }
        let data = try await send("/rest/config/options", method: "GET")
        return try JSONDecoder().decode(Response.self, from: data).progressUpdateIntervalS
    }

    /// `GET /rest/system/status` → this device's own ID (for filtering the local
    /// device out of the configured-devices list).
    func myID() async throws -> String {
        struct Response: Decodable { let myID: String }
        let data = try await send("/rest/system/status", method: "GET")
        return try JSONDecoder().decode(Response.self, from: data).myID
    }

    /// `POST /rest/system/pause|resume[?device=]` → pause or resume one device,
    /// or every remote device when `device` is nil (the daemon loops over
    /// them; there is no stored "all paused" state, just each device's
    /// flag). Unlike folders, devices have a real pause endpoint. The daemon
    /// answers with ConfigSaved + DevicePaused/DeviceResumed per device, so
    /// the new state reaches the monitor and the activity feed by event —
    /// callers never flip local state themselves.
    func setPaused(_ paused: Bool, device: String? = nil) async throws {
        var path = "/rest/system/\(paused ? "pause" : "resume")"
        if let device { path += "?device=\(try Self.encodeURLComponent(device))" }
        _ = try await send(path, method: "POST")
    }

    /// `POST /rest/system/shutdown` → ask the daemon to exit cleanly and not restart.
    /// Served by the worker (which owns the API); its clean exit takes the monitor down
    /// too. Our primary graceful stop; the process supervisor falls back to a signal if
    /// the daemon doesn't exit in time.
    func shutdown() async throws {
        _ = try await send("/rest/system/shutdown", method: "POST")
    }

    // MARK: Config

    /// `PATCH /rest/config/options` → set the daemon's auto-upgrade interval. We set
    /// it to 0 to disable the daemon's own self-upgrader (we own updates).
    func setAutoUpgradeIntervalH(_ hours: Int) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["autoUpgradeIntervalH": hours])
        _ = try await send("/rest/config/options", method: "PATCH", body: body)
    }

    // MARK: Folders

    /// One configured sync folder. Decoded from `/rest/config/folders`; the many
    /// other fields in the response are ignored. `paused` matters beyond
    /// display: a paused folder is not running, and the per-folder endpoints
    /// (`/rest/folder/errors`) return 404 "folder is paused" for it —
    /// verified live 2026-08-03. `type` and `devices` feed the activity
    /// feed's delivery expectation: a receive-only folder never sends local
    /// changes, and the share list bounds who could receive them.
    struct Folder: Decodable, Equatable {
        struct SharedDevice: Decodable, Equatable {
            let deviceID: String
        }

        let id: String
        let label: String
        let path: String
        let paused: Bool
        /// "sendreceive" / "sendonly" / "receiveonly" (nil on responses that
        /// omit it — treated as the sendreceive default).
        let type: String?
        /// The devices this folder is shared with, INCLUDING this device.
        let devices: [SharedDevice]?

        /// The name every surface shows: the label, else the id. Labels are
        /// free text (duplicates allowed), so this is for reading, never
        /// for keying — key on `id`.
        var displayName: String { label.isEmpty ? id : label }
    }

    /// `GET /rest/config/folders` → the configured folders (id, label, filesystem path).
    func folders() async throws -> [Folder] {
        let data = try await send("/rest/config/folders", method: "GET")
        return try JSONDecoder().decode([Folder].self, from: data)
    }

    /// `POST /rest/db/scan[?folder=]` → rescan one folder, or every folder
    /// when `folder` is nil.
    func rescan(folder id: String? = nil) async throws {
        var path = "/rest/db/scan"
        if let id { path += "?folder=\(try Self.encodeURLComponent(id))" }
        _ = try await send(path, method: "POST")
    }

    /// `PATCH /rest/config/folders/{id}` with `{"paused": …}` → pause or resume
    /// one folder. Folder pause is a CONFIG flag, not a pause endpoint (those
    /// are device-only); the partial patch has been accepted since 1.12. The
    /// daemon answers with ConfigSaved + FolderPaused/FolderResumed, so the
    /// new state reaches the monitor and the activity feed by event — callers
    /// never flip local state themselves. KNOWN EDGE: the id rides in the
    /// PATH, and the daemon's router matches the decoded path, so an id
    /// containing "/" (legal, never generated) can't be addressed here and
    /// 404s; the query-string verbs are unaffected.
    func setFolderPaused(id: String, paused: Bool) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["paused": paused])
        _ = try await send("/rest/config/folders/\(try Self.encodeURLComponent(id))",
                           method: "PATCH", body: body)
    }

    /// `GET /rest/db/status?folder=` → the folder's current state ("idle",
    /// "scanning", "syncing", "scan-waiting", …). Seeds the monitor's activity
    /// snapshot at connect: the event subscription only reports changes from its
    /// creation onward, so current state must be read directly.
    func folderState(id: String) async throws -> String {
        struct Response: Decodable { let state: String }
        let data = try await send("/rest/db/status?folder=\(try Self.encodeURLComponent(id))",
                                  method: "GET")
        return try JSONDecoder().decode(Response.self, from: data).state
    }

    /// `GET /rest/db/status?folder=` → the folder's error text (nil when
    /// healthy). The activity feed reads it once when StateChanged reports a
    /// folder entering `error` — that event carries only the word.
    func folderStatusError(id: String) async throws -> String? {
        struct Response: Decodable { let error: String? }
        let data = try await send("/rest/db/status?folder=\(try Self.encodeURLComponent(id))",
                                  method: "GET")
        let error = try JSONDecoder().decode(Response.self, from: data).error ?? ""
        return error.isEmpty ? nil : error
    }

    /// One path Syncthing couldn't process in a folder, with its error text.
    struct FolderError: Decodable, Equatable {
        let path: String
        let error: String
    }

    /// `GET /rest/folder/errors?folder=` → the folder's current scan/pull errors
    /// (empty when healthy). Seeds the monitor's folder-health view; the
    /// FolderErrors *event* carries the same shape but only fires when errors
    /// occur, so recovery must be observed by re-reading this.
    func folderErrors(id: String) async throws -> [FolderError] {
        struct Response: Decodable { let errors: [FolderError]? }
        let data = try await send("/rest/folder/errors?folder=\(try Self.encodeURLComponent(id))",
                                  method: "GET")
        return try JSONDecoder().decode(Response.self, from: data).errors ?? []
    }

    /// One page of a remote device's need list for a folder.
    struct RemoteNeed {
        /// Folder-relative paths the device still needs.
        let needed: Set<String>
        /// Whether `needed` is the complete list (the page wasn't full).
        /// Absence-based delivery inference is only sound when complete.
        let complete: Bool
    }

    /// Items fetched per `remoteNeed` page. One page bounds the query cost;
    /// a full page (a peer with a massive backlog) just defers per-file
    /// confirmation to the folder-level catch-up path.
    static let remoteNeedPageSize = 1000

    /// `GET /rest/db/remoteneed?folder=&device=` → what `device` still needs
    /// to be in sync with `folder`, computed from OUR index — our number
    /// space, so comparing our rows against it is sound (unlike
    /// FolderCompletion.sequence, which lives in the remote's own space).
    /// Drives the activity feed's per-file delivery confirmation.
    func remoteNeed(folder: String, device: String) async throws -> RemoteNeed {
        struct File: Decodable { let name: String }
        struct Response: Decodable {
            let files: [File]?
            let perpage: Int?
        }
        let query = "folder=\(try Self.encodeURLComponent(folder))"
            + "&device=\(try Self.encodeURLComponent(device))"
            + "&page=1&perpage=\(Self.remoteNeedPageSize)"
        let data = try await send("/rest/db/remoteneed?\(query)", method: "GET")
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        let files = decoded.files ?? []
        return RemoteNeed(needed: Set(files.map(\.name)),
                          complete: files.count < (decoded.perpage ?? Self.remoteNeedPageSize))
    }

    /// One file's index entry, as its consumers need it: authorship, current
    /// availability, and the size of the current version in blocks.
    struct FileStatus: Equatable {
        /// The short device id from the global entry's version, nil if absent.
        let modifiedBy: String?
        /// Full ids of the devices the file is currently available from —
        /// for an outbound file, the remotes that already HAVE it. Computed
        /// from our own index, so a per-file delivery check against it is
        /// sound regardless of how large the folder's need list is.
        let availableOn: [String]
        /// How many blocks the GLOBAL version has (`numBlocks`, which the
        /// API adds to every file entry) — the denominator of a peer's
        /// download progress, whose reports count blocks. nil if absent.
        let blockCount: Int?
    }

    /// `GET /rest/db/file` → authorship, availability, and block count for
    /// one path. The activity feed uses it to resolve rows whose triggering
    /// signal names only the path and to settle transfers that ended
    /// without a witnessed confirmation; the transfer board uses the block
    /// count to turn a peer's reported block count into a fraction.
    func fileStatus(folder: String, file: String) async throws -> FileStatus {
        struct Info: Decodable {
            let modifiedBy: String?
            let numBlocks: Int?
        }
        struct Availability: Decodable { let id: String }
        struct Response: Decodable {
            let global: Info?
            let availability: [Availability]?
        }
        let query = "folder=\(try Self.encodeURLComponent(folder))"
            + "&file=\(try Self.encodeURLComponent(file))"
        let data = try await send("/rest/db/file?\(query)", method: "GET")
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        return FileStatus(modifiedBy: decoded.global?.modifiedBy,
                          availableOn: (decoded.availability ?? []).map(\.id),
                          blockCount: decoded.global?.numBlocks)
    }

    private static func encodeURLComponent(_ value: String) throws -> String {
        let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let encoded = value.addingPercentEncoding(withAllowedCharacters: unreserved) else {
            throw APIError.badURL
        }
        return encoded
    }

    // MARK: Devices

    /// One configured device. Decoded from `/rest/config/devices`; the local device
    /// appears in the list too — filter it out via `myID()` where it matters.
    /// `name` is the user-assigned display name (may be empty).
    struct Device: Decodable, Equatable {
        let deviceID: String
        let paused: Bool
        var name: String? = nil

        /// The name every surface shows: the user's name, else the short id.
        var displayName: String {
            name.flatMap { $0.isEmpty ? nil : $0 } ?? shortID
        }

        /// Syncthing's own short form of a device id: its first seven
        /// characters. ONE definition — the activity feed keys its name table
        /// by it, and any two spellings that drift would silently un-name
        /// every remote party.
        var shortID: String { Self.shortID(deviceID) }
        static func shortID(_ deviceID: String) -> String { String(deviceID.prefix(7)) }
    }

    /// `GET /rest/config/devices` → the configured devices (including this one).
    func devices() async throws -> [Device] {
        let data = try await send("/rest/config/devices", method: "GET")
        return try JSONDecoder().decode([Device].self, from: data)
    }

    /// `GET /rest/system/connections` → the ids of the remote devices currently
    /// connected. Seeds the monitor's outbound-transfer view at connect; live
    /// changes arrive as DeviceConnected/DeviceDisconnected events.
    func connectedDevices() async throws -> Set<String> {
        struct Connection: Decodable { let connected: Bool }
        struct Response: Decodable { let connections: [String: Connection] }
        let data = try await send("/rest/system/connections", method: "GET")
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        return Set(decoded.connections.filter(\.value.connected).map(\.key))
    }

    // MARK: Events

    /// One event from `/rest/events`. The type-specific `data` payload is
    /// flattened to the fields we consume: StateChanged carries folder/to,
    /// DevicePaused/DeviceResumed/DeviceConnected/DeviceDisconnected carry
    /// device, FolderErrors carries folder/errors, FolderCompletion carries
    /// device/folder/completion/needItems/needDeletes; anything else decodes
    /// with all fields nil (ConfigSaved's payload — the whole new config — is
    /// ignored).
    struct Event: Decodable {
        let id: Int
        let type: String
        let folder: String?
        let to: String?
        let device: String?
        let errors: [FolderError]?
        let completion: Double?
        let needItems: Int?
        let needDeletes: Int?

        private enum CodingKeys: String, CodingKey { case id, type, data }
        private enum DataKeys: String, CodingKey {
            case folder, to, device, errors, completion, needItems, needDeletes
            /// DeviceConnected/DeviceDisconnected name the device `id` where
            /// DevicePaused/DeviceResumed/FolderCompletion say `device`, and
            /// FolderPaused/FolderResumed name the FOLDER `id` where every
            /// other folder event says `folder` — upstream inconsistencies.
            /// A bare `id` is read as whichever the event family names.
            case bareID = "id"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(Int.self, forKey: .id)
            type = try container.decode(String.self, forKey: .type)
            if let data = try? container.nestedContainer(keyedBy: DataKeys.self, forKey: .data) {
                let bareID = try? data.decodeIfPresent(String.self, forKey: .bareID)
                folder = (try? data.decodeIfPresent(String.self, forKey: .folder))
                    ?? (type.hasPrefix("Folder") ? bareID : nil)
                to = try? data.decodeIfPresent(String.self, forKey: .to)
                device = (try? data.decodeIfPresent(String.self, forKey: .device))
                    ?? (type.hasPrefix("Device") ? bareID : nil)
                errors = try? data.decodeIfPresent([FolderError].self, forKey: .errors)
                completion = try? data.decodeIfPresent(Double.self, forKey: .completion)
                needItems = try? data.decodeIfPresent(Int.self, forKey: .needItems)
                needDeletes = try? data.decodeIfPresent(Int.self, forKey: .needDeletes)
            } else {
                folder = nil; to = nil; device = nil; errors = nil
                completion = nil; needItems = nil; needDeletes = nil
            }
        }
    }

    /// `GET /rest/events` — long-poll. Blocks server-side until a matching event
    /// occurs or `timeout` seconds pass (then returns an empty batch). The
    /// URLRequest's own timeout is padded past the server's so the server side
    /// always wins.
    ///
    /// VERIFIED against a live v2 daemon: a filtered call creates its
    /// subscription on FIRST use and buffers only events from that moment on
    /// (`since=0` replays that subscription's buffer, not the daemon's whole
    /// history), and event `id`s are per-subscription (the daemon-wide sequence
    /// is `globalID`, which we don't use). `limit=N` returns the newest N.
    func events(since: Int, types: [String], timeout: Int, limit: Int? = nil) async throws -> [Event] {
        try await fetchEvents(Event.self, types: types, since: since, timeout: timeout, limit: limit)
    }

    /// The one long-poll request behind every stream: the filter (`types`)
    /// defines the server-side subscription; `E` is the stream's decoded
    /// shape.
    private func fetchEvents<E: Decodable>(_ shape: E.Type, types: [String], since: Int,
                                           timeout: Int, limit: Int?) async throws -> [E] {
        var query = "since=\(since)&timeout=\(timeout)&events=\(types.joined(separator: ","))"
        if let limit { query += "&limit=\(limit)" }
        let data = try await send("/rest/events?\(query)", method: "GET",
                                  timeoutInterval: TimeInterval(timeout + 10))
        return try JSONDecoder().decode([E].self, from: data)
    }

    private static let isoWithFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let isoPlain = ISO8601DateFormatter()

    /// An event's `time`. The daemon emits RFC 3339 with nanosecond
    /// fractions; `ISO8601DateFormatter` only accepts millisecond fractions,
    /// so trim the excess digits before parsing. Falls back to the receive
    /// time if absent or unparseable.
    private static func eventTime(_ raw: String?) -> Date {
        guard let raw else { return Date() }
        let trimmed = raw.replacingOccurrences(of: #"(\.\d{1,3})\d*"#, with: "$1",
                                               options: .regularExpression)
        return isoWithFraction.date(from: trimmed)
            ?? isoPlain.date(from: raw)
            ?? Date()
    }

    /// One event from the activity stream (`ActivityFeed`), decoded to a
    /// common flattened shape. Field naming differs per type —
    /// ItemStarted/ItemFinished carry the path as `item` with `action`
    /// update/metadata/delete; the disk-change events carry it as `path` with
    /// `action` modified/deleted plus `label` and `modifiedBy` (the short id
    /// of the device that originated the change). FolderCompletion carries
    /// `device`, `completion`, `needItems` (per remote device).
    struct ActivityEvent: Decodable {
        let id: Int
        let type: String
        /// The daemon's per-event wall-clock timestamp; falls back to the
        /// receive time if it fails to parse.
        let time: Date
        let folder: String?
        let label: String?
        let path: String?
        let action: String?
        let itemKind: String?    // "file" / "dir" / "symlink"
        let modifiedBy: String?
        let error: String?
        let device: String?
        let completion: Double?
        let needItems: Int?
        let needDeletes: Int?
        /// LocalIndexUpdated: how many index items the batched event covers —
        /// the activity feed's index backstop (batched events survive the
        /// ring overflow that eats per-file change events).
        let items: Int?
        /// LocalIndexUpdated: the batch's file names. Complete when its
        /// count equals `items` — then the backstop recovers missed changes
        /// BY NAME, per item; a count alone is only a diagnostic.
        let filenames: [String]?
        /// RemoteDownloadProgress: the paths the remote device is actively
        /// downloading (the keys of its `state` block-count map).
        let downloadingPaths: [String]?
        /// StateChanged: the folder's previous and new state, and the
        /// seconds spent in `from`. FolderWatchStateChanged: the previous
        /// and new watcher error text (each absent when there was none).
        let from: String?
        let to: String?
        let duration: Double?
        /// The raw `data.id`, whatever it names: a device for
        /// DeviceConnected/Disconnected (also folded into `device`), a
        /// FOLDER for FolderPaused/FolderResumed (which say `id` + `label`,
        /// not `folder`).
        let dataID: String?

        private enum CodingKeys: String, CodingKey { case id, type, time, data }
        private enum DataKeys: String, CodingKey {
            case folder, label, path, item, action, type, modifiedBy, error
            case device, completion, needItems, needDeletes, items, filenames, state
            case from, to, duration
            // DeviceConnected/DeviceDisconnected carry the device id as `id`
            // while every other device-bearing event says `device` (upstream
            // inconsistency, docs-verified 2026-08-02) — decode both.
            case deviceID = "id"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(Int.self, forKey: .id)
            type = try container.decode(String.self, forKey: .type)
            time = SyncthingAPI.eventTime(try? container.decode(String.self, forKey: .time))
            if let data = try? container.nestedContainer(keyedBy: DataKeys.self, forKey: .data) {
                folder = try? data.decodeIfPresent(String.self, forKey: .folder)
                label = try? data.decodeIfPresent(String.self, forKey: .label)
                path = (try? data.decodeIfPresent(String.self, forKey: .path))
                    ?? (try? data.decodeIfPresent(String.self, forKey: .item))
                action = try? data.decodeIfPresent(String.self, forKey: .action)
                itemKind = try? data.decodeIfPresent(String.self, forKey: .type)
                modifiedBy = try? data.decodeIfPresent(String.self, forKey: .modifiedBy)
                error = try? data.decodeIfPresent(String.self, forKey: .error)
                device = (try? data.decodeIfPresent(String.self, forKey: .device))
                    ?? (try? data.decodeIfPresent(String.self, forKey: .deviceID))
                completion = try? data.decodeIfPresent(Double.self, forKey: .completion)
                needItems = try? data.decodeIfPresent(Int.self, forKey: .needItems)
                needDeletes = try? data.decodeIfPresent(Int.self, forKey: .needDeletes)
                items = try? data.decodeIfPresent(Int.self, forKey: .items)
                filenames = try? data.decodeIfPresent([String].self, forKey: .filenames)
                downloadingPaths = (try? data.decodeIfPresent([String: Int].self, forKey: .state))
                    .map { Array($0.keys) }
                from = try? data.decodeIfPresent(String.self, forKey: .from)
                to = try? data.decodeIfPresent(String.self, forKey: .to)
                duration = try? data.decodeIfPresent(Double.self, forKey: .duration)
                dataID = try? data.decodeIfPresent(String.self, forKey: .deviceID)
            } else {
                folder = nil; label = nil; path = nil; action = nil
                itemKind = nil; modifiedBy = nil; error = nil
                device = nil; completion = nil; needItems = nil
                needDeletes = nil; items = nil; filenames = nil
                downloadingPaths = nil; from = nil; to = nil; duration = nil
                dataID = nil
            }
        }
    }

    /// The activity stream — long-poll semantics identical to `events`, but a
    /// distinct filter (thus a distinct server-side subscription) decoding the
    /// richer change-lifecycle payloads. The disk-change events must be named
    /// explicitly: they are excluded from the default event mask. Every type
    /// has a consumer in `ActivityFeed`: the change/item events drive log
    /// entries, FolderCompletion drives delivery confirmation + Devices-panel
    /// counts, RemoteDownloadProgress is the per-item outbound signal,
    /// LocalIndexUpdated is the burst backstop, ConfigSaved cues an identity
    /// refresh, the connectivity pair maintains the connected set AND logs
    /// peer online/offline rows, and the daemon-event types (pause/resume,
    /// folder state, watcher state) log the folder & device event rows.
    static let activityEventTypes = ["LocalChangeDetected", "RemoteChangeDetected",
                                     "ItemStarted", "ItemFinished",
                                     "FolderCompletion", "RemoteDownloadProgress",
                                     "LocalIndexUpdated", "ConfigSaved",
                                     "DeviceConnected", "DeviceDisconnected",
                                     "DevicePaused", "DeviceResumed",
                                     "FolderPaused", "FolderResumed",
                                     "StateChanged", "FolderWatchStateChanged"]

    func activityEvents(since: Int, timeout: Int, limit: Int? = nil) async throws -> [ActivityEvent] {
        try await fetchEvents(ActivityEvent.self, types: Self.activityEventTypes,
                              since: since, timeout: timeout, limit: limit)
    }

    /// One file's pull progress as the daemon's DownloadProgress reports it
    /// (upstream `model.PullerProgress`), in BLOCKS except the two byte
    /// fields. `total` is fixed for the pull; every block reaches done by
    /// exactly one route — reused from an earlier temp file, copied from
    /// the version being replaced (`copiedFromOrigin`), copied from another
    /// file (`copiedFromElsewhere`), or pulled over the network (`pulled`).
    /// `pulling` is the blocks still to pull (upstream's `pullNeeded`, not
    /// requests in flight). The byte fields are the daemon's approximation
    /// from block counts.
    struct PullerProgress: Decodable, Equatable {
        let total: Int
        let reused: Int
        let copiedFromOrigin: Int
        let copiedFromElsewhere: Int
        let pulled: Int
        let pulling: Int
        let bytesDone: Int64
        let bytesTotal: Int64

        /// Blocks this device supplied itself — no network involved.
        var localBlocks: Int { reused + copiedFromOrigin + copiedFromElsewhere }
        var doneBlocks: Int { localBlocks + pulled }
        /// Average bytes per block, for turning block counts into bytes the
        /// way the daemon does. 0 for an empty pull.
        var bytesPerBlock: Double { total > 0 ? Double(bytesTotal) / Double(total) : 0 }
    }

    /// One event from the transfer stream (`TransferMonitor`). DownloadProgress
    /// is unlike every other event: its `data` IS the payload — a map of
    /// folder id → path → progress, covering EVERY file being pulled at
    /// that moment — so it decodes to `pulls` and nothing else. The rest
    /// flatten to the fields the board needs; FolderPaused and
    /// DeviceDisconnected name their subject as a bare `id`, read by the
    /// event-family prefix exactly as `Event` does.
    struct TransferEvent: Decodable {
        let id: Int
        let type: String
        /// The daemon's event time (the receive time if unparseable). Rates
        /// are measured on it: consecutive reports' daemon times, not when
        /// our poll happened to collect them.
        let time: Date
        let folder: String?
        /// ItemFinished's `item`.
        let path: String?
        let device: String?
        /// DownloadProgress: folder id → path → progress, every active pull.
        let pulls: [String: [String: PullerProgress]]?
        /// RemoteDownloadProgress: the device's full state map for `folder` —
        /// path → how many blocks of it the device holds in its temp file.
        let peerBlocks: [String: Int]?

        private enum CodingKeys: String, CodingKey { case id, type, time, data }
        private enum DataKeys: String, CodingKey {
            case folder, item, device, state
            case bareID = "id"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(Int.self, forKey: .id)
            type = try container.decode(String.self, forKey: .type)
            time = SyncthingAPI.eventTime(try? container.decode(String.self, forKey: .time))
            if type == "DownloadProgress" {
                pulls = try? container.decode([String: [String: PullerProgress]].self,
                                              forKey: .data)
                folder = nil; path = nil; device = nil; peerBlocks = nil
            } else if let data = try? container.nestedContainer(keyedBy: DataKeys.self,
                                                                 forKey: .data) {
                let bareID = try? data.decodeIfPresent(String.self, forKey: .bareID)
                folder = (try? data.decodeIfPresent(String.self, forKey: .folder))
                    ?? (type.hasPrefix("Folder") ? bareID : nil)
                path = try? data.decodeIfPresent(String.self, forKey: .item)
                device = (try? data.decodeIfPresent(String.self, forKey: .device))
                    ?? (type.hasPrefix("Device") ? bareID : nil)
                peerBlocks = try? data.decodeIfPresent([String: Int].self, forKey: .state)
                pulls = nil
            } else {
                folder = nil; path = nil; device = nil; pulls = nil; peerBlocks = nil
            }
        }
    }

    /// The transfer stream — its own filter, so its own subscription, owned
    /// by `TransferMonitor` and alive only while a transfer view is wanted.
    /// DownloadProgress (this device's pulls) and RemoteDownloadProgress
    /// (peers' pulls of our files) are the two snapshot sources;
    /// ItemFinished ends a download without waiting for the next snapshot;
    /// DeviceDisconnected and FolderPaused end uploads whose peer will never
    /// send a closing report; ConfigSaved refreshes names and the reporting
    /// interval.
    static let transferEventTypes = ["DownloadProgress", "RemoteDownloadProgress",
                                     "ItemFinished", "DeviceDisconnected",
                                     "FolderPaused", "ConfigSaved"]

    func transferEvents(since: Int, timeout: Int, limit: Int? = nil) async throws -> [TransferEvent] {
        try await fetchEvents(TransferEvent.self, types: Self.transferEventTypes,
                              since: since, timeout: timeout, limit: limit)
    }

    /// One device's sync position for one folder, computed from OUR index —
    /// the same numbers FolderCompletion events carry. Works for the local
    /// device too (pass `myID`): then it's this device's completion against
    /// the global state (the inbound backlog).
    struct Completion: Decodable, Equatable {
        let completion: Double
        let needItems: Int
        let needDeletes: Int
    }

    /// `GET /rest/db/completion?folder=&device=` → that device's position for
    /// the folder. Fails (404) for a device that doesn't share the folder —
    /// callers use that to discover sharing.
    func completion(folder: String, device: String) async throws -> Completion {
        let query = "folder=\(try Self.encodeURLComponent(folder))"
            + "&device=\(try Self.encodeURLComponent(device))"
        let data = try await send("/rest/db/completion?\(query)", method: "GET")
        return try JSONDecoder().decode(Completion.self, from: data)
    }

    // MARK: - Request plumbing

    private func send(_ path: String, method: String, body: Data? = nil,
                      timeoutInterval: TimeInterval? = nil) async throws -> Data {
        guard let url = URL(string: path, relativeTo: baseURL) else { throw APIError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeoutInterval { request.timeoutInterval = timeoutInterval }
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.http(http.statusCode)
        }
        return data
    }
}
