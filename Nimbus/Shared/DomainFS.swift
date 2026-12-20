import FileProvider
import Foundation
import RcloneKit

/// The `RcloneClient` calls `DomainFS` wraps; tests supply a fake.
protocol DomainRclone: Sendable {
    func listFiles(fs: String, remote: String, recurse: Bool, filesOnly: Bool, hashTypes: [String], timeout: TimeInterval?) async throws -> [FileItem]
    func item(fs: String, remote: String, hashTypes: [String]) async throws -> FileItem?
    func search(fs: String, query: String, hashTypes: [String]) async throws -> [FileItem]
    func combineUpstreams(fs: String) async throws -> [CombineUpstream]?
    func publicLinkLocation(fs: String, remote: String) async throws -> (fs: String, remote: String)
}

extension RcloneClient: DomainRclone {
    func search(fs: String, query: String, hashTypes: [String]) async throws -> [FileItem] {
        try await search(fs: fs, query: query, maxDepth: nil, hashTypes: hashTypes, pollInterval: .milliseconds(300))
    }
}

/// Refusal raised when a write or listing targets a protected or unknown
/// path on a routed combine, or when the one location's members can't be read.
enum DomainFSRefusal: Error, Equatable, Sendable {
    case fixedTopLevel
    case unknownFolder
    /// The one location has no members to serve (they couldn't be read). Raised
    /// before any call to rclone, so an unreadable store never shows as an empty folder.
    case membersUnavailable
}

/// Domain-relative wrapper over rclone for the File Provider extension (the
/// app uses it too, to resolve share links the same way).
/// Routes combine member paths straight to each member's target and maps
/// result paths back into the domain's namespace.
struct DomainFS: Sendable {
    /// Process-stable, whole-second timestamp used for synthesized combine
    /// folders so Finder never sees a nil date ("Dec 31, 1969") and repeated
    /// scans within one process keep identical item versions.
    static let defaultSynthesizedModTime = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))

    /// How long a folder listing may take, in Finder and the browser alike.
    /// Longer than the client's 30s default: rclone backs off for longer than
    /// that when a service rate-limits it, then answers, and a very large folder
    /// on a slow provider takes longer than 30s to list.
    static let listTimeout: TimeInterval = 120

    let client: any DomainRclone
    let remoteName: String
    let router: MemberRouter
    let synthesizedModTime: Date
    private let capabilitiesReady: Bool

    var isRouted: Bool { router.isRouted }

    /// Whether Finder's fs strings carry `DriveFinderFS`'s overrides.
    static let finderAppliesOverrides = true

    init(
        client: any DomainRclone,
        remoteName: String,
        entries: [String: CloudCapabilities.Entry],
        applyingOverrides: Bool = false,
        documentModes: GoogleDocumentModes = .unrecorded,
        synthesizedModTime: Date = DomainFS.defaultSynthesizedModTime
    ) {
        self.client = client
        self.remoteName = remoteName
        self.router = MemberRouter(
            remoteName: remoteName,
            entries: entries,
            appliesOverrides: applyingOverrides,
            documentModes: documentModes
        )
        self.synthesizedModTime = Date(timeIntervalSince1970: floor(synthesizedModTime.timeIntervalSince1970))
        self.capabilitiesReady = CapabilitiesMarker.isReady(entries: entries, remoteName: remoteName)
    }

    /// Finder's view from the current capabilities snapshot (`[:]` when
    /// unreadable) and each location's Google document mode (`.unrecorded` when
    /// the mode store is absent or unreadable). Built per operation so
    /// capability and mode updates take effect on the next call.
    ///
    /// With the overrides applied, throws `NSFileProviderError(.serverUnreachable)`
    /// while the capabilities aren't ready (`CapabilitiesMarker`): an fs string
    /// built without backend types could be wrong. It never wakes the app
    /// itself; the extension's callers do.
    static func resolvedFinder(
        client: any DomainRclone,
        remoteName: String,
        capabilities: CloudCapabilities? = CloudCapabilities.shared,
        applyingOverrides: Bool = DomainFS.finderAppliesOverrides,
        documentModes: GoogleDocumentModeStore? = .shared
    ) throws -> DomainFS {
        let entries = capabilities?.entries() ?? [:]
        let domainFS = DomainFS(
            client: client,
            remoteName: remoteName,
            entries: entries,
            applyingOverrides: applyingOverrides,
            documentModes: documentModes?.modes() ?? .unrecorded
        )
        try domainFS.requireReadiness()
        return domainFS
    }

    /// The app's own view (the browser, the inspector): never any overrides.
    static func plain(
        client: any DomainRclone,
        remoteName: String,
        capabilities: CloudCapabilities? = CloudCapabilities.shared
    ) -> DomainFS {
        DomainFS(client: client, remoteName: remoteName, entries: capabilities?.entries() ?? [:])
    }

    /// Every entry point calls this first: the one location is routed only when
    /// its members were read, and without them nothing may reach rclone.
    private func requireMembers() throws {
        if remoteName == OneLocation.domain, !isRouted {
            throw DomainFSRefusal.membersUnavailable
        }
    }

    /// Throws `NSFileProviderError(.serverUnreachable)` when this call needs
    /// backend types or alias targets (Finder overrides or `trashing`) and the
    /// capabilities snapshot isn't ready (`CapabilitiesMarker`).
    private func requireReadiness(trashing: Bool = false) throws {
        if router.appliesOverrides || trashing, !capabilitiesReady {
            throw NSFileProviderError(.serverUnreachable)
        }
    }

    /// Where a write or transfer at `path` goes; `trashing` for a delete
    /// that should land in the service's trash. Throws `DomainFSRefusal` for
    /// root, top-level, or unknown folders on a routed combine, and
    /// `NSFileProviderError(.serverUnreachable)` when `trashing` (or overrides)
    /// requires a ready capabilities snapshot.
    func location(_ path: String, trashing: Bool = false) throws -> MemberLocation {
        try routedLocation(path, trashing: trashing).location
    }

    /// Where a download of `path` reads from, and whether link exports listed
    /// there may not exist under that name on the user's own fs (an appended
    /// link format in `.copies`; always in `.links`; `DownloadFallback` needs
    /// it). Throws like `location(_:)`.
    func downloadLocation(_ path: String) throws -> (location: MemberLocation, appendedLinkFormat: Bool) {
        try routedLocation(path, trashing: false)
    }

    private func routedLocation(
        _ path: String, trashing: Bool
    ) throws -> (location: MemberLocation, appendedLinkFormat: Bool) {
        try requireMembers()
        try requireReadiness(trashing: trashing)
        let (route, _, appendedLinkFormat) = router.routingWithLinkFormat(path, forcesTrash: trashing)
        switch route {
        case .whole(let loc), .member(let loc):
            return (loc, appendedLinkFormat)
        case .root, .topLevel:
            throw DomainFSRefusal.fixedTopLevel
        case .unknownFolder:
            throw DomainFSRefusal.unknownFolder
        }
    }

    /// Where the share link for `path` comes from: the routed location, then the one
    /// hop through an unrouted combine that `publicLinkLocation` follows. The rule
    /// `CloudCapabilities.canShare` mirrors, shared by every caller that makes links.
    /// Throws `DomainFSRefusal` like `location(_:)`.
    func shareLinkLocation(_ path: String) async throws -> (fs: String, remote: String) {
        let location = try location(path)
        let hopped = try await client.publicLinkLocation(fs: location.fs, remote: location.remote)
        guard hopped.fs != location.fs else { return hopped }
        return (router.resolveLeafTarget(hopped.fs, location: router.location(ofDomainPath: path)).fs, hopped.remote)
    }

    /// `nil` when not routed (callers keep the `rclone.hasFixedTopLevel` check);
    /// `true` for root or top-level folders on a routed combine, `false` otherwise.
    /// Throws `DomainFSRefusal.membersUnavailable` for the one location without members.
    func refusesWrite(at path: String) throws -> Bool? {
        try requireMembers()
        guard isRouted else { return nil }
        switch router.routing(path).route {
        case .root, .topLevel:
            return true
        case .whole, .member, .unknownFolder:
            return false
        }
    }

    /// `nil` when not routed; `true` when `parentPath` is a combine root
    /// (top-level or nested) where direct children cannot be created or moved in.
    /// Throws `DomainFSRefusal.membersUnavailable` for the one location without members.
    func refusesCreate(in parentPath: String) throws -> Bool? {
        try requireMembers()
        guard isRouted else { return nil }
        switch router.listing(parentPath).target {
        case .virtualFolders:
            return true
        case .location, .unknownFolder:
            return false
        }
    }

    /// `nil` when not routed; otherwise whether renaming or moving `sourcePath` to
    /// `destinationPath`, inside `destinationParent`, touches a protected folder: the
    /// source, the destination or its parent. Throws like `refusesWrite(at:)`.
    func refusesMove(from sourcePath: String, to destinationPath: String, inParent destinationParent: String) throws -> Bool? {
        guard let refusesSource = try refusesWrite(at: sourcePath) else { return nil }
        return try refusesSource
            || refusesCreate(in: destinationParent) == true
            || refusesWrite(at: destinationPath) == true
    }

    /// One search result together with whether the rclone search call that
    /// produced it requested MD5 hashes (`hashTypes` included `"md5"`).
    /// A hit from a mixed nested combine where MD5 was not requested carries
    /// `md5Requested == false` so missing hashes cannot misclassify a plain
    /// `.webloc` as a Google-native link export.
    struct SearchHit: Sendable {
        let file: FileItem
        let md5Requested: Bool
    }

    /// Lists directory `path` and returns the resolved leaf alongside the
    /// entries, so enumerators resolve the container once.
    func listWithLeaf(_ path: String) async throws -> (files: [FileItem], leaf: MemberLeaf) {
        try requireMembers()
        let (target, leaf) = router.listing(path)
        switch target {
        case .virtualFolders(let prefix, let folders):
            let items = folders.map { folder in
                let fullPath = prefix.isEmpty ? folder : "\(prefix)/\(folder)"
                return synthesizedFolder(path: fullPath, name: folder)
            }
            return (items, leaf)
        case .location(let loc):
            let files = try await client.listFiles(
                fs: loc.fs, remote: loc.remote, recurse: false, filesOnly: false,
                hashTypes: leaf.hashTypes, timeout: Self.listTimeout)
            return (files.map { mapItem($0, location: loc) }, leaf)
        case .unknownFolder:
            throw DomainFSRefusal.unknownFolder
        }
    }

    /// Every file under directory `path`, at any depth (folders left out), and
    /// the leaf they live on. One recursive `operations/list`.
    func listTree(_ path: String) async throws -> (files: [FileItem], leaf: MemberLeaf) {
        try requireMembers()
        let (target, leaf) = router.listing(path)
        guard case .location(let loc) = target else { throw DomainFSRefusal.unknownFolder }
        let files = try await client.listFiles(
            fs: loc.fs, remote: loc.remote, recurse: true, filesOnly: true,
            hashTypes: leaf.hashTypes, timeout: Self.listTimeout)
        return (files.map { mapItem($0, location: loc) }, leaf)
    }

    /// Whether a failed listing means there is no such folder (any more).
    static func isMissingFolder(_ error: any Error) -> Bool {
        error as? DomainFSRefusal == .unknownFolder
            || ErrorSignals.isDirectoryNotFound(error) || ErrorSignals.isFile(error)
    }

    func list(_ path: String) async throws -> [FileItem] {
        try await listWithLeaf(path).files
    }

    func item(_ path: String) async throws -> FileItem? {
        try requireMembers()
        let (route, leaf) = router.routing(path)
        switch route {
        case .whole(let loc), .member(let loc):
            return try await client.item(fs: loc.fs, remote: loc.remote, hashTypes: leaf.hashTypes)
                .map { mapItem($0, location: loc) }
        case .root:
            return synthesizedFolder(path: "", name: "")
        case .topLevel(let folder):
            let name = (folder as NSString).lastPathComponent
            return synthesizedFolder(path: folder, name: name)
        case .unknownFolder:
            return nil
        }
    }

    func searchHits(
        _ query: String,
        onMemberFailure: @escaping @Sendable (String, any Error) -> Void
    ) async throws -> [SearchHit] {
        try requireMembers()
        let upstreams: [SearchUpstream]
        if isRouted {
            upstreams = router.searchUpstreams
        } else {
            let reported: [CombineUpstream]?
            do {
                reported = try await client.combineUpstreams(fs: "\(remoteName):")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                reported = nil
            }
            try Task.checkCancellation()
            upstreams = router.searchUpstreams(reportedBy: reported ?? [])
        }

        guard !upstreams.isEmpty else {
            // A routed combine without members has nothing to search, and no remote to ask.
            if isRouted { return [] }
            let whole = router.resolveLeafTarget("\(remoteName):", location: remoteName)
            let md5Requested = whole.leaf.requestsMD5
            let files = try await client.search(fs: whole.fs, query: query, hashTypes: whole.leaf.hashTypes)
            return files.map { SearchHit(file: $0, md5Requested: md5Requested) }
        }

        // Two upstreams can share one fs yet need different hashes (one walk stopped
        // at `maxHops`, another not); that fs is then asked for none.
        let hashTypesByFs = Dictionary(
            upstreams.map { ($0.fs, $0.leaf.hashTypes) },
            uniquingKeysWith: { $0 == $1 ? $0 : [] }
        )
        let resolvedUpstreams = upstreams.map { CombineUpstream(folder: $0.folder, target: $0.fs) }
        let client = self.client
        let files = try await CombineUpstreams.search(
            upstreams: resolvedUpstreams,
            query: query,
            remoteName: remoteName,
            search: { [hashTypesByFs] fs, q in try await client.search(fs: fs, query: q, hashTypes: hashTypesByFs[fs] ?? []) },
            onMemberFailure: { upstream, error in onMemberFailure(upstream.folder, error) }
        )
        let matchers = upstreams
            .sorted { $0.folder.count > $1.folder.count }
            .map { upstream in
                (prefix: "\(upstream.folder)/", md5Requested: hashTypesByFs[upstream.fs]?.contains("md5") ?? false)
            }
        return files.map { file in
            let md5Requested = matchers.first { file.path.hasPrefix($0.prefix) }?.md5Requested ?? false
            return SearchHit(file: file, md5Requested: md5Requested)
        }
    }

    /// True on a move retry when an earlier attempt already finished moving
    /// `sourcePath` to `destinationPath` (including across combine members).
    func alreadyMoved(
        from sourcePath: String,
        to destinationPath: String,
        isDirectory: Bool
    ) async throws -> Bool {
        guard try await item(sourcePath) == nil,
              let destination = try await item(destinationPath) else {
            return false
        }
        return destination.isDir == isDirectory
    }

    private func synthesizedFolder(path: String, name: String) -> FileItem {
        FileItem(
            path: path,
            name: name,
            size: -1,
            mimeType: "inode/directory",
            modTime: synthesizedModTime,
            isDir: true,
            fileID: nil,
            qualifiedRemotePath: "\(remoteName):\(path)"
        )
    }

    /// `file`, listed relative to `location.fs`, in the domain's namespace.
    /// Unchanged where the fs's root is the domain's.
    private func mapItem(_ file: FileItem, location: MemberLocation) -> FileItem {
        guard !location.prefix.isEmpty else { return file }
        let mappedPath = location.domainPath(file.path)
        return file.relocated(path: mappedPath, qualifiedRemotePath: "\(remoteName):\(mappedPath)")
    }
}
