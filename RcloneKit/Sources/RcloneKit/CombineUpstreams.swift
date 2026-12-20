import Foundation

/// One upstream of an rclone `combine` remote: the top-level folder it
/// shows as and the fs it points to.
public struct CombineUpstream: Equatable, Sendable {
    public let folder: String
    public let target: String

    public init(folder: String, target: String) {
        self.folder = folder
        self.target = target
    }
}

/// Pure parsing and path-mapping helpers for rclone `combine` remotes.
public enum CombineUpstreams {
    /// Parses a combine `upstreams` value (rclone `fs.SpaceSepList`).
    /// Tokens without `=`, with an empty folder or target, or a folder
    /// containing `/` are skipped (rclone refuses them). Duplicate folder
    /// names keep the first upstream and drop later entries.
    public static func parse(_ raw: String) -> [CombineUpstream] {
        var result: [CombineUpstream] = []
        var seenFolders: Set<String> = []
        for token in splitSpaceSepList(raw) {
            guard let eq = token.firstIndex(of: "=") else { continue }
            let folder = String(token[..<eq])
            let target = String(token[token.index(after: eq)...])
            guard !folder.isEmpty, !target.isEmpty, !folder.contains("/") else { continue }
            guard seenFolders.insert(folder).inserted else { continue }
            result.append(CombineUpstream(folder: folder, target: target))
        }
        return result
    }

    /// Formats `upstreams` into an rclone `combine` `upstreams` string
    /// (`fs.SpaceSepList`, the inverse of `parse`). Tokens are `folder=target`
    /// joined by a single space; a token is quoted as a whole (with `"`
    /// doubled inside) when it contains a space, `"`, backtick, `\r` or `\n`,
    /// or starts or ends with whitespace — Go `encoding/csv`'s rule plus
    /// backtick and trailing whitespace so rclone.conf's quoting keeps it
    /// intact when reloaded from disk.
    public static func format(_ upstreams: [CombineUpstream]) -> String {
        upstreams.map { upstream in
            let token = "\(upstream.folder)=\(upstream.target)"
            guard tokenNeedsQuotes(token) else { return token }
            let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }.joined(separator: " ")
    }

    private static func tokenNeedsQuotes(_ token: String) -> Bool {
        if token.first?.isWhitespace == true || token.last?.isWhitespace == true {
            return true
        }
        return token.unicodeScalars.contains { scalar in
            scalar == " " || scalar == "\"" || scalar == "`" || scalar == "\r" || scalar == "\n"
        }
    }

    /// The member a path inside the combine belongs to, and the path inside
    /// that member: `"gdrive/a/b.txt"` -> `(gdrive upstream, "a/b.txt")`.
    /// Nil for the root, a top-level folder itself (`"gdrive"`), or an
    /// unknown folder.
    public static func locate(
        _ path: String,
        in upstreams: [CombineUpstream]
    ) -> (upstream: CombineUpstream, remote: String)? {
        guard let slash = path.firstIndex(of: "/") else { return nil }
        let folder = String(path[..<slash])
        let rest = String(path[path.index(after: slash)...])
        guard !folder.isEmpty, !rest.isEmpty,
              let upstream = upstreams.first(where: { $0.folder == folder }) else {
            return nil
        }
        return (upstream, rest)
    }

    /// The configured remote a target points into (`"gdrive:Docs"` -> `"gdrive"`,
    /// `"gdrive,opt=x:"` -> `"gdrive"`, `"s3,profile=a/b:bucket"` -> `"s3"`).
    /// Nil for a local path, an on-the-fly `:backend:` target, and anything
    /// rclone wouldn't parse (`~/x`). A one-letter remote (`a:`, `a:sub`)
    /// stays a remote, but, as this function always did, not one followed by
    /// `/` or `\` (`C:/Users`, `C:\Users`): its callers read that as a drive.
    /// rclone itself (and every other parse here) reads it as a remote.
    public static func remoteName(ofTarget target: String) -> String? {
        guard let parsed = try? RcloneConnectionString(parsing: target), let name = parsed.remoteName else {
            return nil
        }
        let isDriveLetter = name.count == 1 && name.first?.isASCII == true && name.first?.isLetter == true
        if parsed.params.isEmpty, isDriveLetter, parsed.path.hasPrefix("/") || parsed.path.hasPrefix("\\") { return nil }
        return name
    }

    /// How many `config/get` hops a walk to a combine's root takes at most.
    public static let maxRootHops = 5

    /// One hop of the walk from an fs to the combine at its root.
    public enum RootStep: Equatable, Sendable {
        /// The hop is a combine: these are its upstreams.
        case upstreams([CombineUpstream])
        /// An alias: continue at its target.
        case follow(String)
        /// Anything else: not a combine's root.
        case stop
    }

    /// The remote a walk asks about at `fs`: a configured remote given at
    /// its root, without connection-string parameters. Nil stops the walk.
    public static func rootHopRemote(of fs: String) -> String? {
        let split = RcloneClient.splitFs(fs)
        guard let name = split.name, split.root.isEmpty else { return nil }
        return name
    }

    /// The step for `rootHopRemote(of:)`'s remote, from its saved config
    /// (`type`, an alias's `remote`, a combine's `upstreams`).
    public static func rootStep(type: String?, remote: String?, upstreams: String?) -> RootStep {
        switch type {
        case "combine":
            return .upstreams(parse(upstreams ?? ""))
        case "alias":
            guard let remote, !remote.isEmpty else { return .stop }
            return .follow(remote)
        default:
            return .stop
        }
    }

    /// Rewrites a member search hit's path into the combine's namespace:
    /// `"sub/a.pdf"` under folder `"gdrive"` on remote `"clouds"` becomes
    /// path `"gdrive/sub/a.pdf"` with qualified path `"clouds:gdrive/sub/a.pdf"`.
    public static func qualified(_ file: FileItem, folder: String, remoteName: String) -> FileItem {
        let newPath = file.path.isEmpty ? folder : "\(folder)/\(file.path)"
        return file.relocated(path: newPath, qualifiedRemotePath: "\(remoteName):\(newPath)")
    }

    /// Splits rclone's `fs.SpaceSepList` format on ASCII space (`' '`) only.
    /// A `"` at the start of a token opens a quoted token where `""` is a
    /// literal `"` and a lone `"` closes it; any trailing characters before the
    /// next space are appended leniently without throwing.
    public static func splitSpaceSepList(_ text: String) -> [String] {
        var tokens: [String] = []
        var index = text.startIndex
        let end = text.endIndex

        while index < end {
            while index < end, text[index] == " " {
                index = text.index(after: index)
            }
            guard index < end else { break }

            var token = ""
            if text[index] == "\"" {
                index = text.index(after: index)
                while index < end {
                    let ch = text[index]
                    index = text.index(after: index)
                    if ch == "\"" {
                        if index < end, text[index] == "\"" {
                            token.append("\"")
                            index = text.index(after: index)
                        } else {
                            break
                        }
                    } else {
                        token.append(ch)
                    }
                }
                while index < end, text[index] != " " {
                    token.append(text[index])
                    index = text.index(after: index)
                }
            } else {
                while index < end, text[index] != " " {
                    token.append(text[index])
                    index = text.index(after: index)
                }
            }

            if !token.isEmpty {
                tokens.append(token)
            }
        }
        return tokens
    }
}

extension CombineUpstreams {
    private enum MemberSearchOutcome: Sendable {
        case matched([FileItem])
        case failed(any Error)
        case cancelled
    }

    /// Searches every upstream with `search` in parallel and merges the hits
    /// into the combine's namespace (`folder/path`), plus every folder of the
    /// combine's namespace, top-level or nested, whose own name matches. A
    /// member that fails is reported to `onMemberFailure` and skipped; if every
    /// member fails, the first error is thrown. Cancellation always ends in
    /// `CancellationError`, with no failure callbacks for it and no partial
    /// results. Sorted by name (`localizedStandardCompare`) so a cap doesn't
    /// favour one member.
    public static func search(
        upstreams: [CombineUpstream],
        query: String,
        remoteName: String,
        search: @escaping @Sendable (_ fs: String, _ query: String) async throws -> [FileItem],
        onMemberFailure: @escaping @Sendable (CombineUpstream, any Error) -> Void
    ) async throws -> [FileItem] {
        guard !upstreams.isEmpty else { return [] }
        let outcomes = await withTaskGroup(of: MemberSearchOutcome.self, returning: [MemberSearchOutcome].self) { group in
            for upstream in upstreams {
                group.addTask {
                    do {
                        let matches = try await search(upstream.target, query)
                        let qualified = matches.map {
                            Self.qualified($0, folder: upstream.folder, remoteName: remoteName)
                        }
                        return .matched(qualified)
                    } catch is CancellationError {
                        return .cancelled
                    } catch {
                        if Task.isCancelled { return .cancelled }
                        onMemberFailure(upstream, error)
                        return .failed(error)
                    }
                }
            }
            var collected: [MemberSearchOutcome] = []
            for await outcome in group {
                collected.append(outcome)
            }
            return collected
        }

        try Task.checkCancellation()

        var merged: [FileItem] = []
        var anySucceeded = false
        var firstFailure: (any Error)?
        for outcome in outcomes {
            switch outcome {
            case .matched(let items):
                anySucceeded = true
                merged.append(contentsOf: items)
            case .failed(let error):
                if firstFailure == nil { firstFailure = error }
            case .cancelled:
                throw CancellationError()
            }
        }

        if !anySucceeded, let firstFailure {
            throw firstFailure
        }

        var seenFolders: Set<String> = []
        for upstream in upstreams {
            var prefix = ""
            for component in upstream.folder.split(separator: "/") {
                let name = String(component)
                prefix = prefix.isEmpty ? name : "\(prefix)/\(name)"
                guard seenFolders.insert(prefix).inserted,
                      RemoteSearch.matches(name: name, query: query) else {
                    continue
                }
                merged.append(FileItem(
                    path: prefix,
                    name: name,
                    size: 0,
                    mimeType: "inode/directory",
                    modTime: nil,
                    isDir: true,
                    fileID: nil,
                    qualifiedRemotePath: "\(remoteName):\(prefix)"
                ))
            }
        }

        merged.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return merged
    }
}
