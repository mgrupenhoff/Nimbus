import Foundation
import RcloneKit

/// An rclone filesystem and relative path that a domain path routes to.
struct MemberLocation: Equatable, Sendable {
    /// rclone fs string (`"gdrive:Work"`, `"gdrive:"`, `"/Volumes/x/p"`, `":s3,provider=AWS:bucket"`,
    /// or `"<remoteName>:"` when not routed).
    let fs: String
    /// Path inside `fs`, or `""` for its root.
    let remote: String
    /// Domain path of `fs`'s root (`"docs"`, `"outer/inner"`, or `""` when not routed).
    let prefix: String

    /// `fs` and `remote` joined as a single fs string embedding the path (for `sync/move`).
    var qualified: String {
        Self.joinFs(fs, remote)
    }

    /// Maps a path returned by rclone relative to `fs` back to the domain's path namespace.
    func domainPath(_ pathInFs: String) -> String {
        guard !prefix.isEmpty else { return pathInFs }
        guard !pathInFs.isEmpty else { return prefix }
        return "\(prefix)/\(pathInFs)"
    }

    static func joinFs(_ fs: String, _ remote: String) -> String {
        guard !remote.isEmpty else { return fs }
        if fs.hasSuffix(":") || fs.hasSuffix("/") {
            return fs + remote
        }
        return "\(fs)/\(remote)"
    }
}

/// Where a domain path lands when routed through a combine's published members.
enum MemberRoute: Equatable, Sendable {
    /// Not routed (not a combine, or no published `memberTargets`).
    case whole(MemberLocation)
    /// The root (`""`) of a routed combine.
    case root
    /// A known top-level folder of a routed combine (or of a nested combine).
    case topLevel(folder: String)
    /// A path inside a routed combine's member.
    case member(MemberLocation)
    /// A path whose folder isn't a member of the combine.
    case unknownFolder
}

/// How to list the contents of a directory path on a domain.
enum MemberListingTarget: Equatable, Sendable {
    /// A combine root (top-level or nested): synthesize these child folders under `prefix`
    /// without calling rclone.
    case virtualFolders(prefix: String, folders: [String])
    /// List this rclone fs and remote, mapping results back via `location.domainPath(_:)`.
    case location(MemberLocation)
    /// The path does not exist in the combine's member table.
    case unknownFolder
}

/// The backend a domain path's data finally lives on, past every combine,
/// `#clouds` and alias hop.
struct MemberLeaf: Equatable, Sendable {
    /// The leaf's backend type (`"drive"`, `"s3"`, `"local"`, `"crypt"`,
    /// `"combine"`, ...); nil when unresolved: a missing remote, a chain past
    /// `MemberRouter.maxHops`, a cycle, or a capabilities file without types.
    let backendType: String?
    /// The leaf target's `RcloneConnectionString.canonicalConfigIdentity`:
    /// equal for two folders of the same config. Nil when `backendType` is
    /// nil or `"combine"`.
    let identity: String?
    /// Hashes to ask rclone for here (`listFiles`' `hashTypes`): MD5 on Drive,
    /// which returns it with every listing anyway. Elsewhere (SFTP, local)
    /// hashing reads the files, so nothing is asked. A combine rclone resolves
    /// itself hashes through its members: MD5 only when every member is Drive.
    let hashTypes: [String]

    /// `hashTypes` defaults to MD5 for Drive and none otherwise.
    init(backendType: String?, identity: String?, hashTypes: [String]? = nil) {
        self.backendType = backendType
        self.identity = identity
        self.hashTypes = hashTypes ?? (backendType == "drive" ? Self.md5 : [])
    }

    /// Whether listings/stats/searches on this leaf ask rclone for MD5 hashes.
    var requestsMD5: Bool { hashTypes.contains("md5") }

    static let md5 = ["md5"]
    static let unresolved = MemberLeaf(backendType: nil, identity: nil)
    static let combine = MemberLeaf(backendType: "combine", identity: nil)
}

/// One fs a fan-out search asks rclone about.
struct SearchUpstream: Equatable, Sendable {
    /// Domain folder of `fs`'s root; compound below a nested combine (`"Work/docs"`).
    let folder: String
    /// What rclone searches: the leaf's fs as Finder lists it, or a raw target rclone resolves itself.
    let fs: String
    /// The backend `fs` lands on (its `hashTypes` are what to ask for).
    let leaf: MemberLeaf
}

/// Pure router mapping domain-relative paths of a combine remote to each member's own target.
///
/// One walk (`resolveTarget`) follows a path through routed combines
/// (`memberTargets`, the one location's members) and aliases (`aliasTarget`)
/// to the leaf backend. The location it returns is the one rclone has always
/// been given (alias names kept), except where `DriveFinderFS` applies to a
/// Drive leaf (using the `GoogleDocumentModes` mode of the location the path
/// belongs to — the domain itself, or the member folder in the one Finder
/// location): then it is the leaf's own target, every alias replaced.
struct MemberRouter: Sendable {
    /// One bound for the whole walk, alias hops included.
    static let maxHops = 8

    let remoteName: String
    private let entries: [String: CloudCapabilities.Entry]
    let appliesOverrides: Bool
    /// The one export format a Drive leaf is given (`DriveFinderFS.Options.exportOnly`).
    let exportOnly: String?
    /// Each Finder location's Google document mode (`copies` or `links`).
    let documentModes: GoogleDocumentModes

    init(
        remoteName: String,
        entries: [String: CloudCapabilities.Entry],
        appliesOverrides: Bool = false,
        exportOnly: String? = nil,
        documentModes: GoogleDocumentModes = .unrecorded
    ) {
        self.remoteName = remoteName
        self.entries = entries
        self.appliesOverrides = appliesOverrides
        self.exportOnly = exportOnly
        self.documentModes = documentModes
    }

    /// This router with a Drive leaf given only the export format `ext`
    /// (`exportOnly`); the same entries, overrides, and document modes.
    func exporting(only ext: String) -> MemberRouter {
        MemberRouter(
            remoteName: remoteName,
            entries: entries,
            appliesOverrides: appliesOverrides,
            exportOnly: ext,
            documentModes: documentModes
        )
    }

    /// The Finder location that `path` belongs to: the first path component in
    /// the one Finder location (`#clouds`, where each member's folder is named
    /// after its cloud), otherwise `remoteName`.
    func location(ofDomainPath path: String) -> String {
        remoteName == OneLocation.domain ? Self.splitFirstComponent(path).folder : remoteName
    }

    /// The export formats the user configured for the Drive leaf `path`
    /// resolves to; empty when the leaf isn't Drive.
    func configuredExportFormats(_ path: String) -> [String] {
        guard let drive = resolveDomainPath(path, stopAtTopLevel: true, forcesTrash: false).driveLeaf else { return [] }
        return DriveFinderFS.configuredExportFormats(for: drive.target, entry: drive.entry)
    }

    /// The single bypass point deciding whether `remoteName`'s members are routed directly.
    /// The one location is routed even with no members: its root is then an empty folder, not a remote.
    static func routesMembers(of remoteName: String, entries: [String: CloudCapabilities.Entry]) -> Bool {
        guard let targets = entries[remoteName]?.memberTargets else { return false }
        return !targets.isEmpty || remoteName == OneLocation.domain
    }

    var isRouted: Bool {
        Self.routesMembers(of: remoteName, entries: entries)
    }

    /// Sorted top-level folder names when routed; empty otherwise.
    var topLevelFolders: [String] {
        guard isRouted, let targets = entries[remoteName]?.memberTargets else { return [] }
        return targets.keys.sorted()
    }

    /// Member upstreams sorted by folder name, for fan-out search.
    var memberUpstreams: [CombineUpstream] {
        guard isRouted, let targets = entries[remoteName]?.memberTargets else { return [] }
        return targets.keys.sorted().compactMap { folder in
            targets[folder].map { CombineUpstream(folder: folder, target: $0) }
        }
    }

    /// Where an item at `path` (a file, a lookup, a move, a delete) goes, and
    /// the leaf it lands on. `forcesTrash` for a delete that should land in
    /// the service's trash.
    func routing(_ path: String, forcesTrash: Bool = false) -> (route: MemberRoute, leaf: MemberLeaf) {
        let (route, leaf, _) = routingWithLinkFormat(path, forcesTrash: forcesTrash)
        return (route, leaf)
    }

    /// `routing`, and whether link exports listed on the Drive leaf may not
    /// exist under that name on the user's own fs (an appended link format in
    /// `.copies`; always in `.links`).
    func routingWithLinkFormat(
        _ path: String, forcesTrash: Bool = false
    ) -> (route: MemberRoute, leaf: MemberLeaf, appendedLinkFormat: Bool) {
        let resolution = resolveDomainPath(path, stopAtTopLevel: true, forcesTrash: forcesTrash)
        let route: MemberRoute
        switch resolution.outcome {
        case .location(let location):
            route = isRouted ? .member(location) : .whole(location)
        case .virtualFolders(let prefix, _):
            route = prefix.isEmpty ? .root : .topLevel(folder: prefix)
        case .topLevel(let folder):
            route = .topLevel(folder: folder)
        case .unknownFolder:
            route = .unknownFolder
        }
        return (route, resolution.leaf, resolution.appendedLinkFormat)
    }

    /// Whether `path` is a folder of a combine's own top level: the routed root's, or a
    /// nested combine's reached through a member. Those folders come from configuration.
    func isTopLevelFolder(_ path: String) -> Bool {
        if case .topLevel = routing(path).route { return true }
        return false
    }

    /// Where to list directory `path`, and the leaf its entries live on (a
    /// combine's top-level folder `"gdrive"` gives its member's backend).
    func listing(_ path: String) -> (target: MemberListingTarget, leaf: MemberLeaf) {
        let resolution = resolveDomainPath(path, stopAtTopLevel: false, forcesTrash: false)
        let target: MemberListingTarget
        switch resolution.outcome {
        case .virtualFolders(let prefix, let folders):
            target = .virtualFolders(prefix: prefix, folders: folders)
        case .location(let location):
            target = .location(location)
        case .unknownFolder, .topLevel:
            target = .unknownFolder
        }
        return (target, resolution.leaf)
    }

    /// The fs to give rclone for a raw target outside a routed domain's own paths
    /// (an unrouted domain's whole-domain search and the upstreams rclone reports
    /// for it, and share-link hops), and its leaf; combine fan-out of routed
    /// domains goes through `searchUpstreams`.
    /// `location` names the Finder location the raw target is reached from so
    /// Drive leaves use that location's `GoogleDocumentMode`.
    /// The same walk as the domain's paths, so a combine subpath into one
    /// member reaches that member's leaf. The fs is the raw target, which
    /// rclone resolves itself (a nested combine's root stays rclone's), unless
    /// `DriveFinderFS` applies to a Drive leaf.
    func resolveLeafTarget(_ rawTarget: String, location: String) -> (fs: String, leaf: MemberLeaf) {
        let resolution = resolveTarget(
            target: rawTarget, rest: "", prefix: "", location: location, stopAtTopLevel: false, forcesTrash: false
        )
        guard resolution.driveLeaf != nil, driveOptions(location: location, forcesTrash: false) != nil,
              case .location(let memberLocation) = resolution.outcome else {
            return (rawTarget, resolution.leaf)
        }
        return (memberLocation.qualified, resolution.leaf)
    }

    // MARK: Resolution

    private struct Resolution {
        enum Outcome {
            case topLevel(folder: String)
            case virtualFolders(prefix: String, folders: [String])
            case location(MemberLocation)
            case unknownFolder
        }

        struct DriveLeaf {
            let target: RcloneConnectionString
            let entry: CloudCapabilities.Entry?
        }

        let outcome: Outcome
        let leaf: MemberLeaf
        /// Link exports listed here may not exist under that name on the
        /// user's own fs (an appended link format in `.copies`; always in `.links`).
        var appendedLinkFormat = false
        /// The Drive leaf's parsed target and its capabilities entry, whether
        /// or not `DriveFinderFS` applies; nil when the leaf isn't Drive.
        var driveLeaf: DriveLeaf?
    }

    /// One hop of the walk from a configured remote.
    private enum Hop {
        /// Into a routed combine's member. `entersFolder` when the member is
        /// one of the domain path's folders (not the target's own subpath).
        case member(target: String, rest: String, prefix: String, entersFolder: Bool)
        /// A routed combine's own root, with nothing below it to descend into.
        case combineRoot(folders: [String])
        /// A folder the routed combine doesn't have.
        case unknownFolder
        /// An alias's target, subpaths joined, the hop's own parameters dropped
        /// as rclone's alias backend drops them.
        case alias(target: String)
    }

    private var rootTarget: String { "\(remoteName):" }

    private func resolveDomainPath(_ path: String, stopAtTopLevel: Bool, forcesTrash: Bool) -> Resolution {
        resolveTarget(
            target: rootTarget,
            rest: path,
            prefix: "",
            location: location(ofDomainPath: path),
            stopAtTopLevel: stopAtTopLevel,
            forcesTrash: forcesTrash
        )
    }

    /// The walk. `target` is the fs whose root is domain path `prefix`, and
    /// `rest` the path inside it; `location` is the Finder location whose
    /// `GoogleDocumentMode` applies to a Drive leaf; `budget` bounds the hops.
    ///
    /// Until the first alias hop the walk is the one rclone has always been
    /// given: a combine's root and top-level folders are virtual, unknown
    /// folders are refused. From the first alias hop on it only looks for the
    /// leaf, and the location stays where that hop started (`aliasStart`)
    /// unless `DriveFinderFS` applies.
    private func resolveTarget(
        target: String,
        rest: String,
        prefix: String,
        location: String,
        stopAtTopLevel: Bool,
        forcesTrash: Bool,
        visited: Set<String> = [],
        budget: Int = MemberRouter.maxHops
    ) -> Resolution {
        var target = target
        var rest = rest
        var prefix = prefix
        var aliasStart: MemberLocation?
        var visited = visited
        var hops = 0
        var stopLeaf: MemberLeaf?
        var parsed = parse(target)

        walk: while let current = parsed, let name = current.remoteName,
                    let next = hop(from: current, rest: rest, prefix: prefix) {
            guard !visited.contains(name), hops < budget else {
                stopLeaf = .unresolved
                break walk
            }
            visited.insert(name)
            hops += 1

            switch next {
            case .combineRoot(let folders):
                let leaf = combineLeaf(name, location: location, visited: visited, budget: budget - hops)
                guard aliasStart == nil else {
                    stopLeaf = leaf
                    break walk
                }
                return Resolution(outcome: .virtualFolders(prefix: prefix, folders: folders), leaf: leaf)
            case .unknownFolder:
                guard aliasStart == nil else {
                    stopLeaf = .unresolved
                    break walk
                }
                return Resolution(outcome: .unknownFolder, leaf: .unresolved)
            case .member(let memberTarget, let memberRest, let memberPrefix, let entersFolder):
                (target, rest, prefix) = (memberTarget, memberRest, memberPrefix)
                if entersFolder, stopAtTopLevel, rest.isEmpty {
                    // A combine's own folder: the combine's, whoever asks.
                    guard aliasStart == nil else {
                        stopLeaf = .combine
                        break walk
                    }
                    return Resolution(outcome: .topLevel(folder: prefix), leaf: .combine)
                }
            case .alias(let aliasTarget):
                if aliasStart == nil {
                    aliasStart = MemberLocation(fs: target, remote: rest, prefix: prefix)
                }
                target = aliasTarget
            }
            parsed = parse(target)
        }

        let leaf = stopLeaf ?? leaf(of: parsed)
        var driveLeaf: Resolution.DriveLeaf?
        if let parsed, leaf.backendType == "drive" {
            driveLeaf = .init(target: parsed, entry: parsed.remoteName.flatMap { entries[$0] })
        }
        if let driveLeaf, let options = driveOptions(location: location, forcesTrash: forcesTrash) {
            let (fs, appendedLinkFormat) = DriveFinderFS.applying(options, to: driveLeaf.target, entry: driveLeaf.entry)
            return Resolution(
                outcome: .location(MemberLocation(fs: fs, remote: rest, prefix: prefix)),
                leaf: leaf,
                appendedLinkFormat: appendedLinkFormat,
                driveLeaf: driveLeaf
            )
        }
        return Resolution(
            outcome: .location(aliasStart ?? MemberLocation(fs: target, remote: rest, prefix: prefix)),
            leaf: leaf,
            driveLeaf: driveLeaf
        )
    }

    private func hop(from target: RcloneConnectionString, rest: String, prefix: String) -> Hop? {
        guard let name = target.remoteName else { return nil }
        let entry = entries[name]
        if Self.routesMembers(of: name, entries: entries), let members = entry?.memberTargets {
            let subpath = target.subpath
            if subpath.isEmpty, rest.isEmpty {
                return .combineRoot(folders: members.keys.sorted())
            }
            let (folder, inner) = Self.splitFirstComponent(subpath.isEmpty ? rest : subpath)
            guard let member = members[folder] else { return .unknownFolder }
            guard subpath.isEmpty else {
                let memberTarget = inner.isEmpty ? member : MemberLocation.joinFs(member, inner)
                return .member(target: memberTarget, rest: rest, prefix: prefix, entersFolder: false)
            }
            let memberPrefix = prefix.isEmpty ? folder : "\(prefix)/\(folder)"
            return .member(target: member, rest: inner, prefix: memberPrefix, entersFolder: true)
        }
        if entry?.backendType == "alias", let aliasTarget = entry?.aliasTarget, !aliasTarget.isEmpty {
            let subpath = target.subpath
            return .alias(target: subpath.isEmpty ? aliasTarget : MemberLocation.joinFs(aliasTarget, subpath))
        }
        return nil
    }

    /// The `DriveFinderFS` options for a Drive leaf reached from `location`,
    /// nil when nothing applies.
    private func driveOptions(location: String, forcesTrash: Bool) -> DriveFinderFS.Options? {
        let options = DriveFinderFS.Options(
            documents: appliesOverrides ? documentModes.mode(for: location) : nil,
            forcesTrash: forcesTrash,
            exportOnly: exportOnly
        )
        return options.isEmpty ? nil : options
    }

    /// The leaf of a routed combine's root that rclone lists itself: MD5 only
    /// when every member's leaf asks for it. `visited` stops ancestor cycles on
    /// the first revisit without affecting sibling branches; `budget` bounds depth.
    private func combineLeaf(_ name: String, location: String, visited: Set<String>, budget: Int) -> MemberLeaf {
        guard budget > 0, let members = entries[name]?.memberTargets, !members.isEmpty else { return .combine }
        let allDrive = members.values.allSatisfy { member in
            resolveTarget(
                target: member,
                rest: "",
                prefix: "",
                location: location,
                stopAtTopLevel: false,
                forcesTrash: false,
                visited: visited,
                budget: budget
            )
                .leaf.hashTypes == MemberLeaf.md5
        }
        return allDrive ? MemberLeaf(backendType: "combine", identity: nil, hashTypes: MemberLeaf.md5) : .combine
    }

    /// The domain's own root is its name, which needn't be a name rclone
    /// accepts (`#clouds`); any other target is parsed as rclone parses it.
    private func parse(_ target: String) -> RcloneConnectionString? {
        target == rootTarget
            ? RcloneConnectionString(name: remoteName, path: "")
            : try? RcloneConnectionString(parsing: target)
    }

    /// The leaf a walk stopped at on its own: a local path, an on-the-fly
    /// backend, or a configured remote that is neither a routed combine nor an alias.
    private func leaf(of target: RcloneConnectionString?) -> MemberLeaf {
        guard let target else { return .unresolved }
        if target.isLocalPath {
            return MemberLeaf(backendType: "local", identity: target.canonicalConfigIdentity)
        }
        if let backend = target.onTheFlyBackend {
            return MemberLeaf(backendType: backend, identity: target.canonicalConfigIdentity)
        }
        switch target.remoteName.flatMap({ entries[$0]?.backendType }) {
        case nil, "alias":
            return .unresolved
        case "combine":
            // An unrouted combine: its members aren't recorded, so no MD5.
            return .combine
        case let type?:
            return MemberLeaf(backendType: type, identity: target.canonicalConfigIdentity)
        }
    }

    private static func splitFirstComponent(_ path: String) -> (folder: String, rest: String) {
        guard let slash = path.firstIndex(of: "/") else {
            return (path, "")
        }
        return (String(path[..<slash]), String(path[path.index(after: slash)...]))
    }
}

extension MemberRouter {
    /// The fs strings a fan-out search of this routed domain asks rclone about: every
    /// member folder, through nested routed combines, resolved as `listing(_:)` resolves it.
    /// Empty when not routed.
    var searchUpstreams: [SearchUpstream] {
        guard isRouted else { return [] }
        return collectSearchUpstreams(at: "")
    }

    /// The fs strings a fan-out search of an unrouted domain asks rclone about,
    /// from the upstreams rclone reported for it: resolved one level via
    /// `resolveLeafTarget`, without expanding nested combines.
    func searchUpstreams(reportedBy upstreams: [CombineUpstream]) -> [SearchUpstream] {
        upstreams.map { upstream in
            let resolved = resolveLeafTarget(upstream.target, location: location(ofDomainPath: upstream.folder))
            return SearchUpstream(folder: upstream.folder, fs: resolved.fs, leaf: resolved.leaf)
        }
    }

    private func collectSearchUpstreams(at path: String) -> [SearchUpstream] {
        let (target, leaf) = listing(path)
        switch target {
        case .virtualFolders(let prefix, let folders):
            return folders.flatMap { child in
                let childPath = prefix.isEmpty ? child : "\(prefix)/\(child)"
                return collectSearchUpstreams(at: childPath)
            }
        case .location(let location):
            return [SearchUpstream(folder: path, fs: location.qualified, leaf: leaf)]
        case .unknownFolder:
            return []
        }
    }
}
